#![cfg(unix)]

use pairfinder_core::recovery::{Recovery, RecoveryStatus};
use std::fs;
use std::os::unix::fs::PermissionsExt;

#[test]
fn moved_file_can_be_restored_after_reopening_recovery() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let source = fixture.path().join("report.txt");
    fs::write(&source, b"original").unwrap();
    let id = Recovery::open(&root).unwrap().move_file(&source).unwrap();
    assert!(!source.exists());
    let recovery = Recovery::open(&root).unwrap();
    assert!(
        matches!(&recovery.items().unwrap()[0].status, RecoveryStatus::Ready { original_path } if original_path == &source)
    );
    recovery.restore(&id, &source).unwrap();
    assert_eq!(fs::read(&source).unwrap(), b"original");
}

#[test]
fn unrelated_files_and_damaged_records_do_not_hide_healthy_items() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let recovery = Recovery::open(&root).unwrap();
    let first = fixture.path().join("first");
    let second = fixture.path().join("second");
    fs::write(&first, b"first").unwrap();
    fs::write(&second, b"second").unwrap();
    let healthy = recovery.move_file(&first).unwrap();
    let damaged = recovery.move_file(&second).unwrap();
    fs::write(root.join(&damaged).join("record.json"), b"bad").unwrap();
    fs::write(root.join(".DS_Store"), b"unrelated").unwrap();
    let items = recovery.items().unwrap();
    assert!(items.iter().any(|i| i.id == healthy && matches!(&i.status, RecoveryStatus::Ready { original_path } if original_path == &first)));
    assert!(items
        .iter()
        .any(|i| i.id == damaged && matches!(&i.status, RecoveryStatus::Damaged { .. })));
    assert_eq!(items.len(), 2);
    recovery.restore(&healthy, &first).unwrap();
    assert_eq!(fs::read(root.join(".DS_Store")).unwrap(), b"unrelated");
}

#[test]
fn relocation_is_reported_before_moving_or_restoring() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let recovery = Recovery::open(&root).unwrap();
    let first = fixture.path().join("first");
    let second = fixture.path().join("second");
    fs::write(&first, b"first").unwrap();
    fs::write(&second, b"second").unwrap();
    let id = recovery.move_file(&first).unwrap();
    fs::rename(&root, fixture.path().join("relocated")).unwrap();
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(recovery.items().is_err());
    assert!(recovery.move_file(&second).is_err());
    assert!(recovery.restore(&id, &first).is_err());
    assert_eq!(fs::read(second).unwrap(), b"second");
    assert_eq!(
        fs::read(fixture.path().join("relocated").join(id).join("item")).unwrap(),
        b"first"
    );
}

#[test]
fn permissions_are_checked_again_after_opening_recovery() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let recovery = Recovery::open(&root).unwrap();
    let first = fixture.path().join("first");
    let second = fixture.path().join("second");
    fs::write(&first, b"first").unwrap();
    fs::write(&second, b"second").unwrap();
    let id = recovery.move_file(&first).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o755)).unwrap();
    let denied = std::io::ErrorKind::PermissionDenied;
    assert_eq!(recovery.items().unwrap_err().kind(), denied);
    assert_eq!(recovery.move_file(&second).unwrap_err().kind(), denied);
    assert_eq!(recovery.restore(&id, &first).unwrap_err().kind(), denied);
    assert_eq!(fs::read(second).unwrap(), b"second");
    assert_eq!(fs::read(root.join(id).join("item")).unwrap(), b"first");
}

#[cfg(target_os = "macos")]
#[test]
fn rejects_extended_acl_on_owner_only_recovery() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let recovery = Recovery::open(&root).unwrap();
    let first = fixture.path().join("first");
    let second = fixture.path().join("second");
    fs::write(&first, b"first").unwrap();
    fs::write(&second, b"second").unwrap();
    let id = recovery.move_file(&first).unwrap();

    let status = std::process::Command::new("/bin/chmod")
        .args([
            "+a",
            "everyone allow list,search,read,file_inherit,directory_inherit",
        ])
        .arg(&root)
        .status()
        .unwrap();
    assert!(status.success());
    assert_eq!(
        fs::metadata(&root).unwrap().permissions().mode() & 0o777,
        0o700
    );

    let denied = std::io::ErrorKind::PermissionDenied;
    assert_eq!(Recovery::open(&root).err().unwrap().kind(), denied);
    assert_eq!(recovery.items().unwrap_err().kind(), denied);
    assert_eq!(recovery.move_file(&second).unwrap_err().kind(), denied);
    assert_eq!(recovery.restore(&id, &first).unwrap_err().kind(), denied);
    assert_eq!(fs::read(&second).unwrap(), b"second");
    assert_eq!(fs::read(root.join(id).join("item")).unwrap(), b"first");
    assert!(!first.exists());
}

#[test]
fn file_operands_with_directory_only_suffixes_are_rejected() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let recovery = Recovery::open(&root).unwrap();
    let source = fixture.path().join("report");
    fs::write(&source, b"contents").unwrap();
    let invalid = std::io::ErrorKind::InvalidInput;
    for path in ["report/", "report/."] {
        assert_eq!(
            recovery
                .move_file(fixture.path().join(path))
                .unwrap_err()
                .kind(),
            invalid
        );
    }
    let id = recovery.move_file(&source).unwrap();
    for path in ["report/", "report/."] {
        assert_eq!(
            recovery
                .restore(&id, fixture.path().join(path))
                .unwrap_err()
                .kind(),
            invalid
        );
    }
    recovery.restore(&id, &source).unwrap();
    assert_eq!(fs::read(source).unwrap(), b"contents");
}

#[test]
fn conflict_preserves_both_versions_and_allows_an_alternate_restore() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let source = fixture.path().join("report.txt");
    fs::write(&source, b"original").unwrap();
    let recovery = Recovery::open(&root).unwrap();
    let id = recovery.move_file(&source).unwrap();
    fs::write(&source, b"newer edit").unwrap();
    assert_eq!(
        recovery.restore(&id, &source).unwrap_err().kind(),
        std::io::ErrorKind::AlreadyExists
    );
    assert_eq!(fs::read(&source).unwrap(), b"newer edit");
    let alternate = fixture.path().join("report restored.txt");
    recovery.restore(&id, &alternate).unwrap();
    assert_eq!(fs::read(&alternate).unwrap(), b"original");
    assert!(recovery.items().unwrap().is_empty());
}

#[test]
fn rejects_symlinks_and_non_private_recovery_without_moving_source() {
    use std::os::unix::fs::symlink;
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(Recovery::open(&root).is_err());
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let source = fixture.path().join("report");
    let link = fixture.path().join("link");
    fs::write(&source, b"contents").unwrap();
    symlink(&source, &link).unwrap();
    assert!(Recovery::open(&root).unwrap().move_file(&link).is_err());
    assert_eq!(fs::read(&source).unwrap(), b"contents");
    assert!(fs::symlink_metadata(link).unwrap().file_type().is_symlink());
}

#[test]
fn missing_recovery_and_missing_restore_parent_preserve_contents() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("report");
    fs::write(&source, b"contents").unwrap();
    assert!(Recovery::open(fixture.path().join("missing")).is_err());
    assert_eq!(fs::read(&source).unwrap(), b"contents");
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let recovery = Recovery::open(&root).unwrap();
    let id = recovery.move_file(&source).unwrap();
    assert!(recovery
        .restore(&id, fixture.path().join("missing/report"))
        .is_err());
    recovery.restore(&id, &source).unwrap();
    assert_eq!(fs::read(&source).unwrap(), b"contents");
}
