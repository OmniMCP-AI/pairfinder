#![cfg(unix)]

use pairfinder_core::exact_duplicates::find_exact_duplicates;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;

#[test]
fn reports_only_byte_identical_files_even_when_samples_match() {
    let tree = tempfile::tempdir().unwrap();
    let root = tree.path().canonicalize().unwrap();
    let bytes = vec![0; 4096];
    fs::write(root.join("original"), &bytes).unwrap();
    fs::create_dir(root.join("subfolder")).unwrap();
    fs::write(root.join("subfolder/copy"), &bytes).unwrap();
    let mut differs = bytes;
    differs[777] = 255;
    fs::write(root.join("same-sample"), differs).unwrap();

    let report = find_exact_duplicates(&root, &AtomicBool::new(false));
    assert!(report.complete);
    assert_eq!(report.potential_bytes, 8192);
    assert_eq!(report.verified_bytes, 4096);
    assert_eq!(report.groups.len(), 1);
    assert_eq!(
        report.groups[0].paths,
        [PathBuf::from("original"), PathBuf::from("subfolder/copy")]
    );
    assert_eq!(fs::read(root.join("same-sample")).unwrap()[777], 255);
}

#[test]
fn excludes_hard_links_symlinks_and_macos_aliases() {
    let tree = tempfile::tempdir().unwrap();
    let root = tree.path().canonicalize().unwrap();
    fs::write(root.join("hard-a"), b"same").unwrap();
    fs::hard_link(root.join("hard-a"), root.join("hard-b")).unwrap();
    fs::write(root.join("plain"), b"same").unwrap();
    symlink(root.join("plain"), root.join("symbolic")).unwrap();
    symlink(&root, root.join("symbolic-directory")).unwrap();
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let path = root.join("alias");
        fs::write(&path, b"same").unwrap();
        let mut finder_info = [0u8; 32];
        finder_info[8] = 0x80;
        let c_path = CString::new(path.as_os_str().as_bytes()).unwrap();
        assert_eq!(
            unsafe {
                libc::setxattr(
                    c_path.as_ptr(),
                    c"com.apple.FinderInfo".as_ptr(),
                    finder_info.as_ptr().cast(),
                    finder_info.len(),
                    0,
                    0,
                )
            },
            0
        );
    }

    let report = find_exact_duplicates(&root, &AtomicBool::new(false));
    assert!(report.complete);
    assert!(report.groups.is_empty());
    assert_eq!(report.skipped.hard_links, 2);
    assert_eq!(report.skipped.symlinks, 2);
    #[cfg(target_os = "macos")]
    assert_eq!(report.skipped.aliases, 1);
}

#[test]
fn reports_inaccessible_entries_as_partial() {
    use std::os::unix::fs::PermissionsExt;
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    let tree = tempfile::tempdir().unwrap();
    let root = tree.path().canonicalize().unwrap();
    fs::write(root.join("unreadable"), b"private").unwrap();
    fs::set_permissions(root.join("unreadable"), fs::Permissions::from_mode(0)).unwrap();

    let report = find_exact_duplicates(&root, &AtomicBool::new(false));
    assert!(!report.complete);
    assert_eq!(report.skipped.unavailable, 1);
    assert_eq!(report.errors[0].path, PathBuf::from("unreadable"));
}

#[test]
fn cancellation_and_symbolic_roots_do_not_scan() {
    let tree = tempfile::tempdir().unwrap();
    let root = tree.path().canonicalize().unwrap();
    fs::create_dir(root.join("directory")).unwrap();
    symlink(root.join("directory"), root.join("link")).unwrap();

    let cancelled = find_exact_duplicates(&root, &AtomicBool::new(true));
    assert!(cancelled.cancelled);
    assert!(!cancelled.complete);
    assert_eq!(cancelled.entries_scanned, 0);

    let symbolic_root = find_exact_duplicates(root.join("link/"), &AtomicBool::new(false));
    assert!(!symbolic_root.complete);
    assert_eq!(symbolic_root.skipped.unavailable, 1);
    assert_eq!(symbolic_root.entries_scanned, 0);
}

#[test]
fn continues_to_report_verified_groups_when_a_deep_subtree_is_skipped() {
    let tree = tempfile::tempdir().unwrap();
    let root = tree.path().canonicalize().unwrap();
    fs::write(root.join("copy-a"), b"same").unwrap();
    fs::write(root.join("copy-b"), b"same").unwrap();
    let deep = (0..65).fold(root.clone(), |path, _| path.join("d"));
    fs::create_dir_all(&deep).unwrap();
    fs::write(deep.join("deep-copy"), b"same").unwrap();

    let report = find_exact_duplicates(&root, &AtomicBool::new(false));
    assert!(!report.complete);
    assert_eq!(report.skipped.depth_limit, 1);
    assert_eq!(report.groups.len(), 1);
    assert_eq!(report.verified_bytes, 4);
    assert_eq!(report.groups[0].paths.len(), 2);
}

#[test]
fn scoped_review_verifies_only_included_files_in_the_reviewed_folder() {
    use pairfinder_core::exact_duplicates::find_review_duplicates;
    use std::os::unix::fs::MetadataExt;

    let tree = tempfile::tempdir().unwrap();
    let root = tree.path().canonicalize().unwrap();
    fs::create_dir(root.join("nested")).unwrap();
    fs::write(root.join("original"), b"same").unwrap();
    fs::write(root.join("nested/copy"), b"same").unwrap();
    fs::write(root.join("excluded"), b"same").unwrap();
    let metadata = fs::metadata(&root).unwrap();
    let identity = (metadata.dev(), metadata.ino());
    let selected = [PathBuf::from("original"), PathBuf::from("nested/copy")];
    let cancel = AtomicBool::new(false);

    let report = find_review_duplicates(&root, &cancel, identity, &selected);
    assert!(report.complete);
    assert_eq!(report.verified_bytes, 4);
    let mut verified_paths = report.groups[0].paths.clone();
    verified_paths.sort();
    assert_eq!(
        verified_paths,
        [PathBuf::from("nested/copy"), PathBuf::from("original")]
    );
    assert_eq!(fs::read(root.join("excluded")).unwrap(), b"same");

    let replaced = find_review_duplicates(&root, &cancel, (identity.0, 0), &selected);
    assert!(!replaced.complete);
    assert!(replaced.groups.is_empty());

    fs::remove_file(root.join("nested/copy")).unwrap();
    let incomplete = find_review_duplicates(&root, &cancel, identity, &selected);
    assert!(!incomplete.complete);
    assert!(incomplete.groups.is_empty());
}
