#![cfg(unix)]

use pairfinder_core::recovery::Recovery;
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
    assert_eq!(recovery.items().unwrap()[0].original_path, source);
    recovery.restore(&id, &source).unwrap();
    assert_eq!(fs::read(&source).unwrap(), b"original");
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
