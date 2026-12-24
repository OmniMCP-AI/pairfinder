#![cfg(any(target_os = "macos", target_os = "linux"))]

use serde_json::Value;
use std::ffi::CString;
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::{
    fs::{MetadataExt, PermissionsExt},
    process::CommandExt,
};
use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

fn recovery_command(root: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_pairfinder-recovery"));
    command.arg(root);
    command
}

fn review_identity(source: &Path) -> String {
    let metadata = fs::metadata(source).unwrap();
    #[cfg(target_os = "macos")]
    let birth = {
        let stat = rustix::fs::stat(source).unwrap();
        Some([stat.st_birthtime, stat.st_birthtime_nsec])
    };
    #[cfg(target_os = "linux")]
    let birth: Option<[i64; 2]> = None;
    serde_json::json!({
        "device": metadata.dev(), "inode": metadata.ino(),
        "kind": metadata.mode() & u32::from(libc::S_IFMT), "birth": birth
    })
    .to_string()
}

#[test]
fn recover_folder_after_restart_and_preserve_a_conflicting_folder() {
    let fixture = tempfile::tempdir().unwrap();
    let recovery = fixture.path().join("Recovery");
    fs::create_dir(&recovery).unwrap();
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700)).unwrap();
    let folder = fixture.path().join("Client Files");
    let nested = folder.join("Drafts");
    fs::create_dir_all(&nested).unwrap();
    fs::write(nested.join("draft.txt"), b"previous draft").unwrap();
    let outside = fixture.path().join("outside.txt");
    fs::write(&outside, b"outside").unwrap();
    std::os::unix::fs::symlink(&outside, folder.join("shortcut")).unwrap();

    let moved = json_output(
        recovery_command(&recovery)
            .arg("move-reviewed")
            .arg(&folder)
            .arg(review_identity(&folder))
            .output()
            .unwrap(),
    );
    assert!(!folder.exists());
    let id = moved["id"].as_str().unwrap();
    let records = json_output(recovery_command(&recovery).arg("list").output().unwrap());
    assert_eq!(records[0]["status"], "ready");
    assert_eq!(records[0]["id"], id);
    fs::create_dir(&folder).unwrap();
    fs::write(folder.join("new.txt"), b"new contents").unwrap();
    let collision = recovery_command(&recovery)
        .args(["restore", id])
        .arg(&folder)
        .output()
        .unwrap();
    assert!(!collision.status.success());
    let alternate = fixture.path().join("Restored Client Files");
    json_output(
        recovery_command(&recovery)
            .args(["restore", id])
            .arg(&alternate)
            .output()
            .unwrap(),
    );
    assert_eq!(fs::read(folder.join("new.txt")).unwrap(), b"new contents");
    assert_eq!(
        fs::read(alternate.join("Drafts/draft.txt")).unwrap(),
        b"previous draft"
    );
    assert_eq!(fs::read_link(alternate.join("shortcut")).unwrap(), outside);
    assert_eq!(fs::read(outside).unwrap(), b"outside");
}

#[test]
fn recovery_keeps_storage_ancestors_intact() {
    let fixture = tempfile::tempdir().unwrap();
    let containing_recovery = fixture.path().join("With Recovery");
    let recovery = containing_recovery.join("Recovery");
    fs::create_dir_all(&recovery).unwrap();
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700)).unwrap();
    let source = fixture.path().join("With History");
    let protected = source.join("history");
    fs::create_dir_all(&protected).unwrap();
    fs::write(protected.join("preserve.txt"), b"history").unwrap();

    let overlapping = recovery_command(&recovery)
        .arg("move")
        .arg(&containing_recovery)
        .output()
        .unwrap();
    assert!(!overlapping.status.success());
    let protected_overlap = Command::new(env!("CARGO_BIN_EXE_pairfinder-recovery"))
        .arg("--protect")
        .arg(&protected)
        .arg(&recovery)
        .arg("move")
        .arg(&source)
        .output()
        .unwrap();
    assert!(!protected_overlap.status.success());
    assert!(recovery.exists());
    assert_eq!(
        fs::read(protected.join("preserve.txt")).unwrap(),
        b"history"
    );
    assert_eq!(fs::read_dir(recovery).unwrap().count(), 0);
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
fn remembered_recovery_reopens_only_the_selected_folder() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("Recovery");
    let disconnected = fixture.path().join("Disconnected Recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let identity = review_identity(&root);
    let remembered = || {
        let mut command = Command::new(env!("CARGO_BIN_EXE_pairfinder-recovery"));
        command.args(["--root-identity", &identity]).arg(&root);
        command
    };
    let source = fixture.path().join("previous.txt");
    fs::write(&source, b"previous").unwrap();
    let receipt = json_output(remembered().arg("move").arg(&source).output().unwrap());
    let id = receipt["id"].as_str().unwrap();

    fs::rename(&root, &disconnected).unwrap();
    assert!(!remembered().arg("list").output().unwrap().status.success());
    assert!(!root.exists());
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let rejected = remembered().arg("list").output().unwrap();
    assert!(!rejected.status.success());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("Recovery folder has changed"));
    let new_source = fixture.path().join("new.txt");
    fs::write(&new_source, b"new").unwrap();
    assert!(!remembered()
        .arg("move")
        .arg(&new_source)
        .output()
        .unwrap()
        .status
        .success());
    assert_eq!(fs::read(&new_source).unwrap(), b"new");
    assert_eq!(fs::read_dir(&root).unwrap().count(), 0);

    fs::remove_dir(&root).unwrap();
    fs::rename(&disconnected, &root).unwrap();
    let recovered = json_output(remembered().arg("list").output().unwrap());
    assert_eq!(recovered[0]["id"], id);
    json_output(
        remembered()
            .args(["restore", id])
            .arg(&source)
            .output()
            .unwrap(),
    );
    assert_eq!(fs::read(source).unwrap(), b"previous");
}

#[test]
fn reviewed_safe_delete_skips_replacements_and_allows_edits_to_the_same_file() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let source = fixture.path().join("selected.txt");
    let original = fixture.path().join("original.txt");
    fs::write(&source, b"selected").unwrap();
    let identity = review_identity(&source);
    let move_reviewed = || {
        recovery_command(&root)
            .arg("move-reviewed")
            .arg(&source)
            .arg(&identity)
            .output()
            .unwrap()
    };

    fs::rename(&source, &original).unwrap();
    fs::write(&source, b"replacement").unwrap();
    let rejected = move_reviewed();
    assert!(!rejected.status.success());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("selection changed"));
    assert_eq!(fs::read(&source).unwrap(), b"replacement");
    assert_eq!(fs::read(&original).unwrap(), b"selected");
    assert_eq!(fs::read_dir(&root).unwrap().count(), 0);

    fs::rename(&original, &source).unwrap();
    fs::write(&source, b"edited in place").unwrap();
    let receipt = json_output(move_reviewed());
    assert!(!source.exists());
    let id = receipt["id"].as_str().unwrap();
    json_output(
        recovery_command(&root)
            .args(["restore", id])
            .arg(&source)
            .output()
            .unwrap(),
    );
    assert_eq!(fs::read(&source).unwrap(), b"edited in place");
}

#[test]
fn unavailable_recovery_leaves_sources_in_place_and_allows_a_protected_alternative() {
    let fixture = tempfile::tempdir().unwrap();
    let missing = fixture.path().join("missing");
    let open = fixture.path().join("unprotected");
    fs::create_dir(&open).unwrap();
    fs::set_permissions(&open, fs::Permissions::from_mode(0o755)).unwrap();
    let first = fixture.path().join("first");
    let second = fixture.path().join("second");
    fs::write(&first, b"first").unwrap();
    fs::write(&second, b"second").unwrap();
    for root in [missing, open] {
        assert!(!recovery_command(&root)
            .arg("move")
            .arg(&first)
            .output()
            .unwrap()
            .status
            .success());
        assert_eq!(fs::read(&first).unwrap(), b"first");
    }

    let protected = fixture.path().join("private");
    fs::create_dir(&protected).unwrap();
    fs::set_permissions(&protected, fs::Permissions::from_mode(0o700)).unwrap();
    let moved = [&first, &second].map(|path| {
        json_output(
            recovery_command(&protected)
                .arg("move")
                .arg(path)
                .output()
                .unwrap(),
        )
    });
    fs::write(&first, b"new first").unwrap();
    let conflict = recovery_command(&protected)
        .args(["restore", moved[0]["id"].as_str().unwrap()])
        .arg(&first)
        .output()
        .unwrap();
    assert!(!conflict.status.success());
    let _ = json_output(
        recovery_command(&protected)
            .args(["restore", moved[1]["id"].as_str().unwrap()])
            .arg(&second)
            .output()
            .unwrap(),
    );
    assert_eq!(fs::read(&first).unwrap(), b"new first");
    assert_eq!(fs::read(&second).unwrap(), b"second");
    let retained = json_output(recovery_command(&protected).arg("list").output().unwrap());
    assert_eq!(retained.as_array().unwrap().len(), 1);
    assert_eq!(retained[0]["id"], moved[0]["id"]);
}

#[test]
fn failed_journal_write_keeps_the_original() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("recovery");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let source = fixture.path().join("source");
    fs::write(&source, b"preserve me").unwrap();
    let mut command = recovery_command(&root);
    command.arg("move").arg(&source);
    unsafe {
        command.pre_exec(|| {
            let limit = libc::rlimit {
                rlim_cur: 1,
                rlim_max: 1,
            };
            if libc::signal(libc::SIGXFSZ, libc::SIG_IGN) == libc::SIG_ERR
                || libc::setrlimit(libc::RLIMIT_FSIZE, &limit) != 0
            {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let failed = command.output().unwrap();
    assert_eq!(failed.status.code(), Some(1));
    assert_eq!(fs::read(source).unwrap(), b"preserve me");
    let items = json_output(recovery_command(&root).arg("list").output().unwrap());
    assert!(items
        .as_array()
        .unwrap()
        .iter()
        .all(|item| item["status"] != "ready"));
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
