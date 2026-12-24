#![cfg(feature = "experimental-mcp")]

use pairfinder_core::mcp::Access;
use std::fs;

#[test]
fn content_preview_is_unavailable_even_with_a_content_grant() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let file = tree.path().join("note");
    fs::write(&file, "secret")?;
    let access = Access::default();
    access.grant(tree.path(), true)?;
    assert_eq!(
        access.preview(&file, 10).unwrap_err().kind(),
        std::io::ErrorKind::Unsupported
    );
    Ok(())
}

#[test]
fn access_requires_an_explicit_grant_and_can_be_revoked() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    fs::write(tree.path().join("note.txt"), "hello")?;
    let access = Access::default();
    assert!(access.list(tree.path(), 10).is_err());
    access.grant(tree.path(), false)?;
    assert_eq!(access.list(tree.path(), 10)?.len(), 1);
    access.revoke(tree.path())?;
    assert!(access.list(tree.path(), 10).is_err());
    Ok(())
}

#[test]
fn grant_can_be_revoked_after_root_is_removed() -> std::io::Result<()> {
    let parent = tempfile::tempdir()?;
    let root = parent.path().join("root");
    fs::create_dir(&root)?;
    let access = Access::default();
    access.grant(&root, true)?;
    fs::remove_dir(&root)?;
    access.revoke(&root)?;
    fs::create_dir(&root)?;
    assert!(access.list(&root, 1).is_err());
    Ok(())
}

#[cfg(unix)]
#[test]
fn replacing_a_granted_root_denies_access_until_regranted() -> std::io::Result<()> {
    let parent = tempfile::tempdir()?;
    let root = parent.path().join("root");
    fs::create_dir(&root)?;
    fs::write(root.join("old"), "old")?;
    let access = Access::default();
    access.grant(&root, true)?;
    fs::rename(&root, parent.path().join("old-root"))?;
    fs::create_dir(&root)?;
    fs::write(root.join("new"), "new")?;
    assert!(access.list(&root, 10).is_err());
    access.grant(&root, true)?;
    assert_eq!(
        access.list(&root, 10)?,
        vec![fs::canonicalize(root.join("new"))?]
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn regranting_a_retargeted_root_revokes_the_previous_grant() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;
    let parent = tempfile::tempdir()?;
    let first = parent.path().join("first");
    let second = first.join("second");
    let alias = parent.path().join("alias");
    fs::create_dir(&first)?;
    fs::create_dir(&second)?;
    fs::write(first.join("secret"), "secret")?;
    symlink(&first, &alias)?;
    let access = Access::default();
    access.grant(&alias, true)?;
    fs::remove_file(&alias)?;
    symlink(&second, &alias)?;
    access.grant(&alias, false)?;
    assert!(access.list(&first, 10).is_err());
    access.revoke(&alias)?;
    assert!(access.list(&second, 10).is_err());
    Ok(())
}

#[cfg(unix)]
#[test]
fn regranting_a_retargeted_alias_preserves_a_separate_grant() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;
    let parent = tempfile::tempdir()?;
    let first = parent.path().join("first");
    let second = parent.path().join("second");
    let alias = parent.path().join("alias");
    fs::create_dir(&first)?;
    fs::create_dir(&second)?;
    fs::write(second.join("note"), "hello")?;
    symlink(&first, &alias)?;
    let access = Access::default();
    access.grant(&alias, false)?;
    access.grant(&second, false)?;
    fs::remove_file(&alias)?;
    symlink(&second, &alias)?;
    assert_eq!(
        access.grant(&alias, false).unwrap_err().kind(),
        std::io::ErrorKind::InvalidInput
    );
    assert!(access.list(&alias, 10).is_err());
    access.revoke(&alias)?;
    assert_eq!(access.list(&second, 10)?.len(), 1);
    Ok(())
}

#[test]
fn conflicting_overlapping_grants_are_rejected() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let child = tree.path().join("child");
    fs::create_dir(&child)?;
    let access = Access::default();
    access.grant(tree.path(), true)?;
    assert_eq!(
        access.grant(&child, false).unwrap_err().kind(),
        std::io::ErrorKind::InvalidInput
    );
    access.revoke(tree.path())?;
    access.grant(&child, false)?;
    assert_eq!(
        access.grant(tree.path(), true).unwrap_err().kind(),
        std::io::ErrorKind::InvalidInput
    );
    Ok(())
}

#[test]
fn a_paused_search_cannot_switch_to_a_reissued_grant() -> std::io::Result<()> {
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc,
    };
    use std::time::Duration;
    let tree = tempfile::tempdir()?;
    let access = Arc::new(Access::default());
    access.grant(tree.path(), false)?;
    let (entered_tx, entered_rx) = mpsc::channel();
    let (resume_tx, resume_rx) = mpsc::channel();
    let search_access = access.clone();
    let root = tree.path().to_path_buf();
    let search = std::thread::spawn(move || {
        let first = AtomicBool::new(true);
        search_access.search_with(root, "", 10, || {
            if first.swap(false, Ordering::SeqCst) {
                entered_tx.send(()).unwrap();
                resume_rx.recv().unwrap();
            }
            false
        })
    });
    entered_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    let (revoked_tx, revoked_rx) = mpsc::channel();
    let revoke_access = access.clone();
    let root = tree.path().to_path_buf();
    let revoke = std::thread::spawn(move || {
        let reissued = revoke_access
            .revoke(&root)
            .and_then(|()| revoke_access.grant(&root, false));
        revoked_tx.send(reissued).unwrap();
    });
    let completed = revoked_rx.recv_timeout(Duration::from_millis(500));
    resume_tx.send(()).unwrap();
    let result = search.join().unwrap();
    revoke.join().unwrap();
    assert!(completed.unwrap().is_ok());
    assert_eq!(
        result.unwrap_err().kind(),
        std::io::ErrorKind::PermissionDenied
    );
    assert!(access.list(tree.path(), 10).is_ok());
    Ok(())
}

#[test]
fn content_preview_stays_unavailable_after_regrant() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let file = tree.path().join("note.txt");
    fs::write(&file, "hello world")?;
    let access = Access::default();
    access.grant(tree.path(), false)?;
    assert!(access.preview(&file, 5).is_err());
    access.grant(tree.path(), true)?;
    assert_eq!(
        access.preview(&file, 5).unwrap_err().kind(),
        std::io::ErrorKind::Unsupported
    );
    assert_eq!(
        access
            .preview_cancellable(&file, 5, &std::sync::atomic::AtomicBool::new(true))
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::Unsupported
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn preview_is_unavailable_for_a_fifo() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let fifo = tree.path().join("pipe");
    assert!(std::process::Command::new("mkfifo")
        .arg(&fifo)
        .status()?
        .success());
    let access = Access::default();
    access.grant(tree.path(), true)?;
    assert_eq!(
        access.preview(&fifo, 10).unwrap_err().kind(),
        std::io::ErrorKind::Unsupported
    );
    assert_eq!(
        access.preview_metadata(&fifo, || false).unwrap_err().kind(),
        std::io::ErrorKind::PermissionDenied
    );
    Ok(())
}

#[test]
fn search_is_bounded_and_cancellable() -> std::io::Result<()> {
    use std::sync::atomic::AtomicBool;
    let tree = tempfile::tempdir()?;
    fs::write(tree.path().join("one.txt"), "1")?;
    fs::write(tree.path().join("two.txt"), "2")?;
    let access = Access::default();
    access.grant(tree.path(), false)?;
    assert_eq!(
        access
            .search(tree.path(), ".txt", 1, &AtomicBool::new(false))?
            .entries
            .len(),
        1
    );
    assert_eq!(
        access
            .search(tree.path(), ".txt", 10, &AtomicBool::new(true))
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::Interrupted
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn search_rejects_a_directory_replaced_by_a_symlink() -> std::io::Result<()> {
    use std::{cell::Cell, os::unix::fs::symlink};
    let parent = tempfile::tempdir()?;
    let root = parent.path().join("root");
    let child = root.join("child");
    fs::create_dir(&root)?;
    fs::create_dir(&child)?;
    let access = Access::default();
    access.grant(&root, false)?;
    let checks = Cell::new(0);
    let result = access.search_with(&root, "", 10, || {
        checks.set(checks.get() + 1);
        if checks.get() == 3 {
            fs::rename(&child, parent.path().join("moved")).unwrap();
            symlink(".", &child).unwrap();
        }
        false
    });
    assert!(result.is_err());
    Ok(())
}

#[cfg(unix)]
#[test]
fn search_discards_results_from_a_directory_moved_during_the_request() -> std::io::Result<()> {
    use std::cell::Cell;
    let parent = tempfile::tempdir()?;
    let root = parent.path().join("root");
    let notes = root.join("notes");
    fs::create_dir_all(&notes)?;
    fs::write(notes.join("note.txt"), "hello")?;
    let access = Access::default();
    access.grant(&root, false)?;
    let checks = Cell::new(0);
    let result = access.search_with(&notes, "note", 10, || {
        checks.set(checks.get() + 1);
        if checks.get() == 2 {
            fs::rename(&notes, parent.path().join("moved-notes")).unwrap();
            fs::create_dir(&notes).unwrap();
        }
        false
    });
    assert_eq!(
        result.unwrap_err().kind(),
        std::io::ErrorKind::PermissionDenied
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn outside_paths_and_symlink_escapes_are_denied() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;
    let root = tempfile::tempdir()?;
    let outside = tempfile::tempdir()?;
    fs::write(outside.path().join("secret"), "secret")?;
    symlink(outside.path(), root.path().join("escape"))?;
    let access = Access::default();
    access.grant(root.path(), true)?;
    assert!(access.list(outside.path(), 10).is_err());
    assert_eq!(
        access
            .list(outside.path().join("missing"), 10)
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::PermissionDenied
    );
    assert!(access.list(root.path().join("escape"), 10).is_err());
    assert!(access
        .preview(root.path().join("escape/secret"), 10)
        .is_err());
    let search = access.search(
        root.path(),
        "secret",
        10,
        &std::sync::atomic::AtomicBool::new(false),
    )?;
    assert!(search.entries.is_empty());
    Ok(())
}

#[cfg(unix)]
#[test]
fn metadata_requests_do_not_follow_links_inside_a_grant() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;
    let root = tempfile::tempdir()?;
    let notes = root.path().join("notes");
    fs::create_dir(&notes)?;
    fs::write(notes.join("file"), "hello")?;
    symlink("notes", root.path().join("shortcut"))?;
    symlink("notes/file", root.path().join("shortcut-file"))?;
    let access = Access::default();
    access.grant(root.path(), false)?;
    assert!(access.list(root.path().join("shortcut"), 10).is_err());
    assert!(access
        .preview_metadata(root.path().join("shortcut/file"), || false)
        .is_err());
    assert!(access
        .preview_metadata(root.path().join("shortcut-file"), || false)
        .is_err());
    assert_eq!(
        access
            .preview_metadata(notes.join("file"), || false)?
            .size_bytes,
        5
    );
    Ok(())
}
