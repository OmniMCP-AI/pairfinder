use pairfinder_core::{copy_file, CollisionPolicy, CopyOutcome};
use std::fs;

#[test]
fn copies_a_file_without_changing_the_source() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source.txt");
    let destination = tree.path().join("copy.txt");
    fs::write(&source, b"contents")?;
    assert_eq!(
        copy_file(&source, &destination, CollisionPolicy::Skip)?,
        CopyOutcome::Copied(destination.clone())
    );
    assert_eq!(fs::read(&source)?, b"contents");
    assert_eq!(fs::read(destination)?, b"contents");
    Ok(())
}

#[test]
fn collisions_skip_or_keep_both_without_changing_existing_files() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source");
    let destination = tree.path().join("report.txt");
    let second = tree.path().join("report (2).txt");
    fs::write(&source, b"new")?;
    fs::write(&destination, b"old")?;
    fs::write(&second, b"older")?;
    assert_eq!(
        copy_file(&source, &destination, CollisionPolicy::Skip)?,
        CopyOutcome::Skipped(destination.clone())
    );
    let third = tree.path().join("report (3).txt");
    assert_eq!(
        copy_file(&source, &destination, CollisionPolicy::KeepBoth)?,
        CopyOutcome::Copied(third.clone())
    );
    assert_eq!(fs::read(destination)?, b"old");
    assert_eq!(fs::read(second)?, b"older");
    assert_eq!(fs::read(third)?, b"new");
    assert_eq!(fs::read_dir(tree.path())?.count(), 4);
    Ok(())
}

#[cfg(unix)]
#[test]
fn rejects_symlink_sources_and_preserves_dangling_destination_links() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source");
    let link = tree.path().join("link");
    let destination = tree.path().join("destination");
    fs::write(&source, b"source")?;
    symlink(&source, &link)?;
    symlink("missing", &destination)?;
    assert!(copy_file(&link, &destination, CollisionPolicy::KeepBoth).is_err());
    assert_eq!(
        copy_file(&source, &destination, CollisionPolicy::Skip)?,
        CopyOutcome::Skipped(destination.clone())
    );
    assert_eq!(
        fs::read_link(destination)?,
        std::path::PathBuf::from("missing")
    );
    Ok(())
}
