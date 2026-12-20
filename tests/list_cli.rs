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
fn adapter_reports_unavailable_link_target_and_keeps_listing_entries() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let dangling = tree.path().join("dangling");
    let available = tree.path().join("available");
    std::os::unix::fs::symlink("missing", &dangling)?;
    std::fs::create_dir(&available)?;
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-list"))
        .arg(tree.path())
        .output()?;
    assert!(!output.status.success());
    let error = String::from_utf8_lossy(&output.stderr);
    assert!(error.contains("Unable to read metadata"));
    assert!(error.contains("dangling"));
    let mut records: Vec<_> = output.stdout.split_inclusive(|byte| *byte == 0).collect();
    records.sort();
    let mut available_record = b"d".to_vec();
    available_record.extend_from_slice(available.as_os_str().as_bytes());
    available_record.push(0);
    let mut dangling_record = b"f".to_vec();
    dangling_record.extend_from_slice(dangling.as_os_str().as_bytes());
    dangling_record.push(0);
    assert_eq!(
        records,
        [available_record.as_slice(), dangling_record.as_slice()]
    );
    Ok(())
}
