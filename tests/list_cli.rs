#![cfg(unix)]

use std::os::unix::ffi::OsStrExt;
use std::process::Command;

#[test]
fn adapter_preserves_non_utf8_path_bytes() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let name = std::ffi::OsStr::from_bytes(b"bad-\xff");
    let path = tree.path().join(name);
    if let Err(error) = std::fs::write(&path, b"") {
        if error.raw_os_error() == Some(libc::EILSEQ) {
            return Ok(());
        }
        return Err(error);
    }
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-list"))
        .arg(tree.path())
        .output()?;
    assert!(output.status.success());
    let mut expected = b"f".to_vec();
    expected.extend_from_slice(path.as_os_str().as_bytes());
    expected.push(0);
    assert_eq!(output.stdout, expected);
    Ok(())
}

#[test]
fn adapter_reports_unavailable_link_target() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    std::os::unix::fs::symlink("missing", tree.path().join("dangling"))?;
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-list"))
        .arg(tree.path())
        .output()?;
    assert!(!output.status.success());
    assert!(!output.stderr.is_empty());
    Ok(())
}
