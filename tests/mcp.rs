use pairfinder_core::mcp::Access;
use std::fs;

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
fn content_requires_a_separate_grant_and_is_bounded() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let file = tree.path().join("note.txt");
    fs::write(&file, "hello world")?;
    let access = Access::default();
    access.grant(tree.path(), false)?;
    assert!(access.preview(&file, 5).is_err());
    access.grant(tree.path(), true)?;
    assert_eq!(access.preview(&file, 5)?, b"hello");
    Ok(())
}
