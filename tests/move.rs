#![cfg(any(target_os = "macos", target_os = "linux"))]

use pairfinder_core::{move_item, CollisionPolicy, MoveOutcome};
use std::{fs, io};

#[test]
fn skip_preserves_both_existing_entries() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("draft.txt");
    let destination = tree.path().join("report.txt");
    fs::write(&source, b"draft")?;
    fs::write(&destination, b"report")?;

    assert_eq!(
        move_item(&source, &destination, CollisionPolicy::Skip)?,
        MoveOutcome::Skipped(destination.clone())
    );
    assert_eq!(fs::read(&source)?, b"draft");
    assert_eq!(fs::read(&destination)?, b"report");
    assert_eq!(fs::read_dir(tree.path())?.count(), 2);
    Ok(())
}

#[test]
fn rejects_destination_that_is_the_source_through_a_parent_alias() -> io::Result<()> {
    use std::os::unix::fs::symlink;

    let tree = tempfile::tempdir()?;
    let parent = tree.path().join("actual");
    let alias = tree.path().join("alias");
    fs::create_dir(&parent)?;
    symlink(&parent, &alias)?;
    let source = parent.join("report.txt");
    fs::write(&source, b"report")?;

    let error =
        move_item(&source, alias.join("report.txt"), CollisionPolicy::KeepBoth).unwrap_err();

    assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    assert_eq!(fs::read(&source)?, b"report");
    assert_eq!(fs::read_dir(&parent)?.count(), 1);
    Ok(())
}

#[test]
fn keep_both_moves_a_directory_past_occupied_names() -> io::Result<()> {
    use std::os::unix::fs::symlink;

    let tree = tempfile::tempdir()?;
    let source = tree.path().join("draft");
    let destination = tree.path().join("report");
    let second = tree.path().join("report (2)");
    let third = tree.path().join("report (3)");
    fs::create_dir(&source)?;
    fs::write(source.join("notes"), b"draft")?;
    fs::write(&destination, b"report")?;
    symlink("missing", &second)?;

    assert_eq!(
        move_item(&source, &destination, CollisionPolicy::KeepBoth)?,
        MoveOutcome::Moved(third.clone())
    );
    assert_eq!(fs::read(third.join("notes"))?, b"draft");
    assert_eq!(fs::read(&destination)?, b"report");
    assert_eq!(fs::read_link(&second)?, std::path::Path::new("missing"));
    assert_eq!(
        fs::symlink_metadata(&source).unwrap_err().kind(),
        io::ErrorKind::NotFound
    );
    assert_eq!(fs::read_dir(tree.path())?.count(), 3);
    Ok(())
}

#[test]
fn missing_destination_parent_preserves_source() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("draft");
    let destination = tree.path().join("missing/report");
    fs::write(&source, b"draft")?;

    let error = move_item(&source, &destination, CollisionPolicy::KeepBoth).unwrap_err();

    assert_eq!(error.kind(), io::ErrorKind::NotFound);
    assert_eq!(fs::read(&source)?, b"draft");
    assert_eq!(fs::read_dir(tree.path())?.count(), 1);
    Ok(())
}

#[test]
fn rejects_terminal_dot_without_moving_its_parent() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("draft");
    let destination = tree.path().join("report");
    fs::create_dir(&source)?;

    let error = move_item(source.join("."), &destination, CollisionPolicy::Skip).unwrap_err();

    assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    assert!(source.is_dir());
    assert!(!destination.exists());
    Ok(())
}
