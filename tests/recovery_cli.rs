#![cfg(any(target_os = "macos", target_os = "linux"))]

use serde_json::Value;
use std::ffi::CString;
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

fn recovery_command(root: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_pairfinder-recovery"));
    command.arg(root);
    command
}

fn json_output(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn safe_delete_and_restore_across_cli_invocations() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let source = fixture.path().join("my report.txt");
    fs::write(&source, b"old contents").unwrap();

    let moved = json_output(
        recovery_command(&root)
            .arg("move")
            .arg(&source)
            .output()
            .unwrap(),
    );
    let id = moved["id"].as_str().unwrap();
    assert!(!source.exists());
    let items = json_output(recovery_command(&root).arg("list").output().unwrap());
    assert_eq!(items.as_array().unwrap().len(), 1);
    assert_eq!(items[0]["id"], id);
    assert_eq!(items[0]["status"], "ready");
    assert_eq!(items[0]["original_path"], source.to_str().unwrap());

    fs::write(&source, b"new contents").unwrap();
    let conflict = recovery_command(&root)
        .args(["restore", id])
        .arg(&source)
        .output()
        .unwrap();
    assert_eq!(conflict.status.code(), Some(1));
    assert_eq!(fs::read(&source).unwrap(), b"new contents");

    let restored = fixture.path().join("restored report.txt");
    let result = json_output(
        recovery_command(&root)
            .args(["restore", id])
            .arg(&restored)
            .output()
            .unwrap(),
    );
    assert_eq!(result["id"], id);
    assert_eq!(fs::read(restored).unwrap(), b"old contents");
    let items = json_output(recovery_command(&root).arg("list").output().unwrap());
    assert!(items.as_array().unwrap().is_empty());
}

#[test]
fn fifo_journal_does_not_block_listing() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let record = root.join("1-2-3");
    fs::create_dir(&record).unwrap();
    let journal = CString::new(record.join("record.json").as_os_str().as_bytes()).unwrap();
    assert_eq!(unsafe { libc::mkfifo(journal.as_ptr(), 0o600) }, 0);

    let mut child = recovery_command(&root)
        .arg("list")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let pid = child.id();
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if started.elapsed() < Duration::from_secs(5) => {
                std::thread::sleep(Duration::from_millis(10));
            }
            result => {
                let _ = child.kill();
                child.wait().unwrap();
                panic!("listing process {pid} did not finish successfully: {result:?}");
            }
        }
    }
    let items = json_output(child.wait_with_output().unwrap());
    assert_eq!(items[0]["status"], "damaged");
    assert!(items[0]["error"].as_str().unwrap().contains("regular file"));
}
