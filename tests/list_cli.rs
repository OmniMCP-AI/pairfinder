#![cfg(unix)]

use std::ffi::CString;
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
fn adapter_distinguishes_files_and_folders_from_unsupported_entries() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let dangling = tree.path().join("dangling");
    let available = tree.path().join("available");
    let linked_directory = tree.path().join("linked-directory");
    let file = tree.path().join("regular-file");
    let linked_file = tree.path().join("linked-file");
    let pipe = tree.path().join("named-pipe");
    std::os::unix::fs::symlink("missing", &dangling)?;
    std::fs::create_dir(&available)?;
    std::os::unix::fs::symlink("available", &linked_directory)?;
    std::fs::write(&file, b"")?;
    std::os::unix::fs::symlink("regular-file", &linked_file)?;
    let pipe_path = CString::new(pipe.as_os_str().as_bytes())?;
    if unsafe { libc::mkfifo(pipe_path.as_ptr(), 0o600) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-list"))
        .arg(tree.path())
        .output()?;
    assert!(!output.status.success());
    let error = String::from_utf8_lossy(&output.stderr);
    assert!(error.contains("Unable to read metadata"));
    assert!(error.contains("dangling"));
    let mut records: Vec<_> = output.stdout.split_inclusive(|byte| *byte == 0).collect();
    let ordinary = [&available, &file, &pipe];
    assert!(
        records.iter().take(ordinary.len()).all(|record| ordinary
            .iter()
            .any(|path| &record[1..record.len() - 1] == path.as_os_str().as_bytes())),
        "ordinary entries must be reported before symlink targets: {records:?}"
    );
    records.sort();
    let expected = [
        (b'd', available),
        (b'd', linked_directory),
        (b'f', linked_file),
        (b'f', file),
        (b'u', dangling),
        (b'u', pipe),
    ]
    .map(|(kind, path)| {
        let mut record = vec![kind];
        record.extend_from_slice(path.as_os_str().as_bytes());
        record.push(0);
        record
    });
    assert_eq!(records, expected.each_ref().map(Vec::as_slice));
    Ok(())
}
