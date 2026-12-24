use pairfinder_core::{create_empty_file, CollisionPolicy, CreateOutcome};
use std::fs;

#[test]
fn creates_an_empty_file() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let path = tree.path().join("notes.txt");

    assert_eq!(
        create_empty_file(&path, CollisionPolicy::Skip)?,
        CreateOutcome::Created(path.clone())
    );
    assert_eq!(fs::read(path)?, b"");
    Ok(())
}

#[test]
fn skip_preserves_existing_contents() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let path = tree.path().join("notes.txt");
    fs::write(&path, b"original")?;

    assert_eq!(
        create_empty_file(&path, CollisionPolicy::Skip)?,
        CreateOutcome::Skipped(path.clone())
    );
    assert_eq!(fs::read(path)?, b"original");
    Ok(())
}

#[test]
fn keep_both_uses_the_next_available_name() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let path = tree.path().join("notes.txt");
    let second = tree.path().join("notes (2).txt");
    let third = tree.path().join("notes (3).txt");
    fs::write(&path, b"original")?;
    fs::write(&second, b"also original")?;

    assert_eq!(
        create_empty_file(&path, CollisionPolicy::KeepBoth)?,
        CreateOutcome::Created(third.clone())
    );
    assert_eq!(fs::read(&path)?, b"original");
    assert_eq!(fs::read(second)?, b"also original");
    assert_eq!(fs::read(third)?, b"");
    Ok(())
}

#[cfg(unix)]
#[test]
fn dangling_symlink_is_a_collision() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;

    let tree = tempfile::tempdir()?;
    let path = tree.path().join("notes.txt");
    symlink("missing", &path)?;

    assert_eq!(
        create_empty_file(&path, CollisionPolicy::Skip)?,
        CreateOutcome::Skipped(path.clone())
    );
    assert_eq!(fs::read_link(path)?, std::path::PathBuf::from("missing"));
    Ok(())
}

#[test]
fn reports_missing_parent() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let error =
        create_empty_file(tree.path().join("missing/file"), CollisionPolicy::KeepBoth).unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
    Ok(())
}
