#![cfg(any(target_os = "macos", target_os = "linux"))]

use std::{
    fs,
    io::{self, Write},
    os::fd::OwnedFd,
    os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt},
    os::unix::net::UnixStream,
    path::Path,
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};

#[test]
fn reviewed_copy_rejects_a_replaced_source_or_destination_folder() -> io::Result<()> {
    for mode in ["--journal", "--protect-journal"] {
        for replaced in ["source", "output"] {
            let tree = tempfile::tempdir()?;
            let root = tree.path();
            fs::write(root.join("source"), b"reviewed source")?;
            fs::create_dir(root.join("output"))?;
            let run = |args: &[&str]| {
                Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
                    .current_dir(root)
                    .args([mode, "history"])
                    .args(args)
                    .output()
            };
            let captured = run(&["review-copy", "source", "output"])?;
            assert!(captured.status.success(), "{:?}", captured.stderr);
            let review: String = serde_json::from_slice(&captured.stdout)?;
            fs::rename(root.join(replaced), root.join("original"))?;
            if replaced == "source" {
                fs::write(root.join("source"), b"replacement")?;
            } else {
                fs::create_dir(root.join("output"))?;
            }

            let result = run(&[
                "copy",
                "--reviewed",
                &review,
                "--keep-both",
                "source",
                "output/copy",
            ])?;
            assert!(!result.status.success());
            let message = String::from_utf8_lossy(&result.stderr);
            assert!(message.contains("since the copy review"), "{message}");
            assert_eq!(fs::read_dir(root.join("output"))?.count(), 0);
            if replaced == "output" {
                assert_eq!(fs::read_dir(root.join("original"))?.count(), 0);
            }
            if mode == "--journal" {
                assert_eq!(run(&["history"])?.stdout, b"[]\n");
            }
        }
    }
    Ok(())
}

#[test]
fn regular_copy_reports_staged_bytes_before_its_outcome() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let contents = vec![42; 8 * 1024 * 1024];
    fs::write(root.join("source"), &contents)?;

    for (mode, destination) in [
        ("--journal", "recorded"),
        ("--protect-journal", "unrecorded"),
    ] {
        let result = Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
            .current_dir(root)
            .args([
                mode,
                "history",
                "copy",
                "--progress",
                "--skip",
                "source",
                destination,
            ])
            .output()?;
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let mut records = serde_json::Deserializer::from_slice(&result.stdout)
            .into_iter::<serde_json::Value>()
            .collect::<Result<Vec<_>, _>>()?;
        assert_eq!(records.pop().unwrap()["status"], "copied");
        let bytes = contents.len() as u64;
        assert_eq!(records.first().unwrap()["bytesCopied"], 0);
        assert_eq!(records.last().unwrap()["bytesCopied"], bytes);
        assert!(records.iter().all(|record| record["totalBytes"] == bytes));
        assert!(records.iter().any(|record| {
            record["bytesCopied"]
                .as_u64()
                .is_some_and(|count| (1..bytes).contains(&count))
        }));
        assert!(records
            .windows(2)
            .all(|pair| { pair[0]["bytesCopied"].as_u64() < pair[1]["bytesCopied"].as_u64() }));
        assert_eq!(fs::read(root.join(destination))?, contents);
    }
    Ok(())
}

#[test]
fn cancelling_at_the_copy_entry_point_preserves_the_original_and_allows_a_retry() -> io::Result<()>
{
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    fs::write(root.join("draft"), b"source data")?;
    fs::create_dir(root.join("output"))?;
    fs::write(root.join("output/report"), b"existing data")?;

    for (mode, journal, write_byte) in [
        ("--journal", "history", true),
        ("--protect-journal", "unused", false),
    ] {
        let (reader, mut writer) = UnixStream::pair()?;
        let _writer = if write_byte {
            writer.write_all(&[1])?;
            Some(writer)
        } else {
            drop(writer);
            None
        };
        let result = Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
            .current_dir(root)
            .args([
                mode,
                journal,
                "copy",
                "--progress",
                "--cancel-stdin",
                "--keep-both",
                "draft",
                "output/report",
            ])
            .stdin(OwnedFd::from(reader))
            .output()?;
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let outcome: serde_json::Value = serde_json::from_slice(&result.stdout)?;
        assert_eq!(outcome["status"], "cancelled");
        assert_eq!(fs::read(root.join("draft"))?, b"source data");
        assert_eq!(fs::read(root.join("output/report"))?, b"existing data");
        assert_eq!(fs::read_dir(root.join("output"))?.count(), 1);
    }
    let history = journal_command(root, &["history"])?;
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&history.stdout)?,
        serde_json::json!([])
    );

    let mut retried = Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
        .current_dir(root)
        .args([
            "--journal",
            "history",
            "copy",
            "--cancel-stdin",
            "--keep-both",
            "draft",
            "output/report",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    // wait_with_output closes Child::stdin, so hold the writer while waiting.
    let _cancel_pipe = retried.stdin.take();
    let result = retried.wait_with_output()?;
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let outcome: serde_json::Value = serde_json::from_slice(&result.stdout)?;
    assert_eq!(outcome["status"], "copied");
    assert_eq!(fs::read(root.join("output/report (2)"))?, b"source data");
    completed_operation_id(root)?;
    Ok(())
}

#[test]
fn cancelling_a_folder_copy_preserves_completed_batch_steps() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    fs::write(root.join("first"), b"completed data")?;
    fs::create_dir_all(root.join("folder/nested"))?;
    fs::write(root.join("folder/nested/file"), b"source data")?;
    fs::create_dir(root.join("output"))?;
    let batch = "3489aebb-f742-4c0d-9866-a3eba91eafc4";
    let completed = journal_command(
        root,
        &[
            "--batch",
            batch,
            "0",
            "copy",
            "--skip",
            "first",
            "output/first",
        ],
    )?;
    assert!(completed.status.success(), "{:?}", completed.stderr);

    let (reader, mut writer) = UnixStream::pair()?;
    writer.write_all(&[1])?;
    let cancelled = Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
        .current_dir(root)
        .args([
            "--journal",
            "history",
            "--batch",
            batch,
            "1",
            "copy",
            "--cancel-stdin",
            "--skip",
            "folder",
            "output/folder",
        ])
        .stdin(OwnedFd::from(reader))
        .output()?;
    assert!(
        cancelled.status.success(),
        "{}",
        String::from_utf8_lossy(&cancelled.stderr)
    );
    let outcome: serde_json::Value = serde_json::from_slice(&cancelled.stdout)?;
    assert_eq!(outcome["status"], "cancelled");
    assert_eq!(fs::read(root.join("folder/nested/file"))?, b"source data");
    assert_eq!(fs::read(root.join("output/first"))?, b"completed data");
    assert_eq!(fs::read_dir(root.join("output"))?.count(), 1);

    let history = journal_command(root, &["history"])?;
    let entries: Vec<serde_json::Value> = serde_json::from_slice(&history.stdout)?;
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["status"], "ready");
    assert_eq!(
        entries[0]["batch"],
        serde_json::json!({"id": batch, "step": 0})
    );
    Ok(())
}

#[test]
fn cancelling_a_batch_copy_does_not_wait_for_the_journal_lock() -> io::Result<()> {
    use pairfinder_core::operation_journal::OperationJournal;

    let tree = tempfile::tempdir()?;
    let root = tree.path().canonicalize()?;
    fs::write(root.join("source"), b"source data")?;
    let journal = OperationJournal::open(&root.join("history"))?;
    let (reader, mut writer) = UnixStream::pair()?;

    let outcome = thread::scope(|scope| {
        let (send, receive) = mpsc::channel();
        let directory = &root;
        scope.spawn(move || {
            let result = Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
                .current_dir(directory)
                .args([
                    "--journal",
                    "history",
                    "--batch",
                    "manual-copy",
                    "1",
                    "copy",
                    "--cancel-stdin",
                    "--skip",
                    "source",
                    "destination",
                ])
                .stdin(OwnedFd::from(reader))
                .output();
            let _ = send.send(result);
        });
        let before_cancel = receive.recv_timeout(Duration::from_millis(100));
        let signal = writer.write_all(&[1]);
        let outcome = receive.recv_timeout(Duration::from_secs(3));
        // Release the lock even when cancellation failed so the child can exit.
        drop(journal);
        assert!(matches!(
            before_cancel,
            Err(mpsc::RecvTimeoutError::Timeout)
        ));
        signal?;
        outcome.expect("copy still blocked after cancellation")
    })?;

    assert!(outcome.status.success(), "{:?}", outcome.stderr);
    let result: serde_json::Value = serde_json::from_slice(&outcome.stdout)?;
    assert_eq!(result["status"], "cancelled");
    assert_eq!(fs::read(root.join("source"))?, b"source data");
    assert!(!root.join("destination").exists());
    assert_eq!(journal_command(&root, &["history"])?.stdout, b"[]\n");
    Ok(())
}

#[test]
fn move_reports_keep_both_and_discloses_no_undo() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    fs::write(tree.path().join("draft"), b"draft")?;
    fs::write(tree.path().join("report"), b"original")?;

    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
        .current_dir(tree.path())
        .args(["move", "--keep-both", "draft", "report"])
        .output()?;

    assert!(output.status.success(), "{:?}", output.stderr);
    let outcome: serde_json::Value = serde_json::from_slice(&output.stdout)?;
    assert_eq!(outcome["status"], "moved");
    assert_eq!(
        outcome["path"].as_str(),
        tree.path().canonicalize()?.join("report (2)").to_str()
    );
    assert!(String::from_utf8_lossy(&output.stderr).contains("no undo"));
    assert_eq!(fs::read(tree.path().join("report"))?, b"original");
    assert_eq!(fs::read(tree.path().join("report (2)"))?, b"draft");
    assert!(!tree.path().join("draft").exists());
    Ok(())
}

#[test]
fn undo_uses_a_completed_keep_both_move_after_restart() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    fs::write(tree.path().join("draft"), b"draft")?;
    fs::write(tree.path().join("report"), b"original")?;
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
            .current_dir(tree.path())
            .args(["--journal", "history"])
            .args(args)
            .output()
    };

    let moved = run(&["move", "--keep-both", "draft", "report"])?;
    assert!(
        moved.status.success(),
        "{}",
        String::from_utf8_lossy(&moved.stderr)
    );
    let listed = run(&["history"])?;
    assert!(listed.status.success());
    let history: serde_json::Value = serde_json::from_slice(&listed.stdout)?;
    let entry = &history[0];
    assert_eq!(entry["status"], "ready");
    let id = entry["id"].as_str().unwrap();
    let undone = run(&["undo", id])?;
    assert!(
        undone.status.success(),
        "{}",
        String::from_utf8_lossy(&undone.stderr)
    );
    assert_eq!(fs::read(tree.path().join("draft"))?, b"draft");
    assert_eq!(fs::read(tree.path().join("report"))?, b"original");
    assert!(!tree.path().join("report (2)").exists());
    assert!(!run(&["undo", id])?.status.success());
    Ok(())
}

#[test]
fn a_reviewed_rename_requires_the_exact_destination_and_can_be_undone() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    fs::write(root.join("draft"), b"original")?;
    let snapshot = capture_rename_source(root)?;
    let review = review_rename(root, &snapshot)?;
    assert!(!root.join("history").exists());
    assert_eq!(fs::read(root.join("draft"))?, b"original");
    assert!(!root.join("report").exists());
    assert!(
        !journal_command(root, &["rename-reviewed", "draft", "other", &review])?
            .status
            .success()
    );
    assert!(!root.join("other").exists());

    let applied = journal_command(root, &["rename-reviewed", "draft", "report", &review])?;
    assert!(
        applied.status.success(),
        "{}",
        String::from_utf8_lossy(&applied.stderr)
    );
    assert_eq!(fs::read(root.join("report"))?, b"original");
    assert!(!root.join("draft").exists());
    let id = completed_operation_id(root)?;
    assert!(journal_command(root, &["undo", &id])?.status.success());
    assert_eq!(fs::read(root.join("draft"))?, b"original");
    assert!(!root.join("report").exists());
    assert!(
        !journal_command(root, &["rename-reviewed", "draft", "report", &review])?
            .status
            .success()
    );
    Ok(())
}

#[test]
fn a_harness_rename_refuses_later_edits_and_replacements() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    fs::write(root.join("draft"), b"original")?;
    let snapshot = capture_rename_source(root)?;
    fs::write(root.join("draft"), b"an edit during delegation")?;
    let changed = guarded_rename_command(root, &["review-rename", "draft", "report", &snapshot])?;
    assert!(!changed.status.success());
    assert!(String::from_utf8_lossy(&changed.stderr).contains("selected file changed"));
    assert!(!root.join("history").exists());

    let snapshot = capture_rename_source(root)?;
    let review = review_rename(root, &snapshot)?;
    fs::rename(root.join("draft"), root.join("original"))?;
    fs::write(root.join("draft"), b"a replacement after review")?;
    let stale = journal_command(root, &["rename-reviewed", "draft", "report", &review])?;
    assert!(!stale.status.success());
    assert!(String::from_utf8_lossy(&stale.stderr).contains("reviewed rename changed"));
    assert_eq!(fs::read(root.join("draft"))?, b"a replacement after review");
    assert_eq!(
        fs::read(root.join("original"))?,
        b"an edit during delegation"
    );
    assert!(!root.join("report").exists());
    let history: Vec<serde_json::Value> =
        serde_json::from_slice(&journal_command(root, &["history"])?.stdout)?;
    assert!(history.is_empty());
    Ok(())
}

#[test]
fn a_harness_rename_rejects_other_folders_and_preserves_collisions() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    fs::create_dir(root.join("other"))?;
    fs::write(root.join("draft"), b"original")?;
    let snapshot = capture_rename_source(root)?;
    let outside =
        guarded_rename_command(root, &["review-rename", "draft", "other/report", &snapshot])?;
    assert!(!outside.status.success());
    assert!(!root.join("other/report").exists());

    let review = review_rename(root, &snapshot)?;
    fs::write(root.join("report"), b"an occupied name")?;
    let occupied = guarded_rename_command(root, &["review-rename", "draft", "report", &snapshot])?;
    assert!(!occupied.status.success());
    assert!(!root.join("history").exists());
    let collision = journal_command(root, &["rename-reviewed", "draft", "report", &review])?;
    assert!(collision.status.success());
    let outcome: serde_json::Value = serde_json::from_slice(&collision.stdout)?;
    assert_eq!(outcome["status"], "skipped");
    assert_eq!(fs::read(root.join("draft"))?, b"original");
    assert_eq!(fs::read(root.join("report"))?, b"an occupied name");
    let history: Vec<serde_json::Value> =
        serde_json::from_slice(&journal_command(root, &["history"])?.stdout)?;
    assert!(history.is_empty());
    Ok(())
}

fn capture_rename_source(root: &Path) -> io::Result<String> {
    let captured = guarded_rename_command(root, &["capture-rename-sources", "draft"])?;
    assert!(
        captured.status.success(),
        "{}",
        String::from_utf8_lossy(&captured.stderr)
    );
    let states: Vec<String> = serde_json::from_slice(&captured.stdout)?;
    Ok(states.into_iter().next().unwrap())
}

fn review_rename(root: &Path, snapshot: &str) -> io::Result<String> {
    let reviewed = guarded_rename_command(root, &["review-rename", "draft", "report", snapshot])?;
    assert!(
        reviewed.status.success(),
        "{}",
        String::from_utf8_lossy(&reviewed.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&reviewed.stdout)?;
    Ok(result["review"].as_str().unwrap().to_owned())
}

fn guarded_rename_command(root: &Path, args: &[&str]) -> io::Result<std::process::Output> {
    Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
        .current_dir(root)
        .args(["--protect-journal", "history"])
        .args(args)
        .output()
}

#[test]
fn manual_batch_steps_survive_separate_commands_alongside_older_records() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    fs::write(root.join("draft"), b"draft")?;
    let run = |args: &[&str]| -> io::Result<serde_json::Value> {
        let output = journal_command(root, args)?;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        Ok(serde_json::from_slice(&output.stdout)?)
    };
    let before = run(&["create", "--skip", "unrelated"])?;
    let batch = "cb8f996e-49f2-454e-b678-3a40e826979c";
    let moved = run(&["--batch", batch, "0", "rename", "--skip", "draft", "report"])?;
    let skipped = run(&["--batch", batch, "1", "create", "--skip", "unrelated"])?;
    assert_eq!(skipped["status"], "skipped");
    let created = run(&[
        "--batch",
        batch,
        "2",
        "create-folder",
        "--skip",
        "new-folder",
    ])?;

    let history = run(&["history"])?;
    let history = history.as_array().unwrap();
    assert_eq!(history.len(), 3);
    let item = |outcome: &serde_json::Value| {
        history
            .iter()
            .find(|entry| entry["destination"] == outcome["path"])
            .unwrap()
    };
    assert!(item(&before)["batch"].is_null());
    assert_eq!(
        item(&moved)["batch"],
        serde_json::json!({"id": batch, "step": 0})
    );
    assert_eq!(
        item(&created)["batch"],
        serde_json::json!({"id": batch, "step": 2})
    );
    run(&["undo", item(&moved)["id"].as_str().unwrap()])?;
    assert_eq!(fs::read(root.join("draft"))?, b"draft");
    assert!(root.join("new-folder").is_dir());
    assert!(root.join("unrelated").is_file());
    Ok(())
}

#[test]
fn folder_rename_records_undo_without_overwriting_a_new_original_path() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    fs::create_dir_all(root.join("source/nested"))?;
    fs::write(root.join("source/nested/report"), b"draft")?;

    let renamed = journal_command(root, &["rename", "--skip", "source", "renamed"])?;
    assert!(
        renamed.status.success(),
        "{}",
        String::from_utf8_lossy(&renamed.stderr)
    );
    let id = completed_operation_id(root)?;
    fs::write(root.join("renamed/nested/report"), b"later edit")?;
    fs::create_dir(root.join("source"))?;
    fs::write(root.join("source/new-file"), b"new original path")?;

    assert!(!journal_command(root, &["undo", &id])?.status.success());
    assert_eq!(
        fs::read(root.join("source/new-file"))?,
        b"new original path"
    );
    assert_eq!(fs::read(root.join("renamed/nested/report"))?, b"later edit");
    fs::rename(root.join("source"), root.join("independent"))?;

    let restored = journal_command(root, &["undo", &id])?;
    assert!(
        restored.status.success(),
        "{}",
        String::from_utf8_lossy(&restored.stderr)
    );
    assert_eq!(fs::read(root.join("source/nested/report"))?, b"later edit");
    assert_eq!(
        fs::read(root.join("independent/new-file"))?,
        b"new original path"
    );
    assert!(!root.join("renamed").exists());
    Ok(())
}

#[test]
fn undo_recovers_only_the_new_keep_both_file_after_restart() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let recovery = create_recovery(tree.path())?;
    fs::write(tree.path().join("notes.txt"), b"original")?;
    let skipped = journal_command(tree.path(), &["create", "--skip", "notes.txt"])?;
    assert!(skipped.status.success());
    let history: serde_json::Value =
        serde_json::from_slice(&journal_command(tree.path(), &["history"])?.stdout)?;
    assert_eq!(history, serde_json::json!([]));

    let created = journal_command(tree.path(), &["create", "--keep-both", "notes.txt"])?;
    assert!(
        created.status.success(),
        "{}",
        String::from_utf8_lossy(&created.stderr)
    );
    assert_eq!(fs::read(tree.path().join("notes (2).txt"))?, b"");
    let history: serde_json::Value =
        serde_json::from_slice(&journal_command(tree.path(), &["history"])?.stdout)?;
    assert_eq!(history[0]["status"], "ready");
    assert_eq!(history[0]["source"], serde_json::Value::Null);
    let id = history[0]["id"].as_str().unwrap();

    assert!(!journal_command(tree.path(), &["undo", id])?
        .status
        .success());
    assert_eq!(fs::read(tree.path().join("notes (2).txt"))?, b"");
    let undone = journal_command(tree.path(), &["undo", id, "recovery"])?;
    assert!(
        undone.status.success(),
        "{}",
        String::from_utf8_lossy(&undone.stderr)
    );
    assert!(!tree.path().join("notes (2).txt").exists());
    assert_eq!(fs::read(tree.path().join("notes.txt"))?, b"original");
    assert!(!journal_command(tree.path(), &["undo", id, "recovery"])?
        .status
        .success());
    let items = recovery.items()?;
    assert_eq!(items.len(), 1);
    let path = tree.path().canonicalize()?.join("notes (2).txt");
    recovery.restore(&items[0].id, &path)?;
    assert_eq!(fs::read(path)?, b"");
    Ok(())
}

#[test]
fn undo_with_a_remembered_recovery_folder_checks_the_selected_identity() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let selected = root.join("selected");
    let other = root.join("other");
    for folder in [&selected, &other] {
        fs::DirBuilder::new().mode(0o700).create(folder)?;
    }
    let metadata = fs::metadata(&selected)?;
    #[cfg(target_os = "macos")]
    let birth = {
        let stat = rustix::fs::stat(&selected)?;
        Some([stat.st_birthtime, stat.st_birthtime_nsec])
    };
    #[cfg(target_os = "linux")]
    let birth: Option<[i64; 2]> = None;
    let identity = serde_json::json!({
        "device": metadata.dev(),
        "inode": metadata.ino(),
        "kind": metadata.mode() & u32::from(libc::S_IFMT),
        "birth": birth,
    })
    .to_string();
    let created = journal_command(root, &["create", "--skip", "notes.txt"])?;
    assert!(created.status.success(), "{:?}", created.stderr);
    let id = completed_operation_id(root)?;

    let rejected = journal_command(root, &["undo", &id, "--root-identity", &identity, "other"])?;
    assert!(!rejected.status.success());
    let message = String::from_utf8_lossy(&rejected.stderr);
    assert!(message.contains("Recovery folder has changed"), "{message}");
    assert!(root.join("notes.txt").is_file());
    assert_eq!(fs::read_dir(other)?.count(), 0);
    assert_eq!(completed_operation_id(root)?, id);

    let undone = journal_command(
        root,
        &["undo", &id, "--root-identity", &identity, "selected"],
    )?;
    assert!(
        undone.status.success(),
        "{}",
        String::from_utf8_lossy(&undone.stderr)
    );
    assert!(!root.join("notes.txt").exists());
    let recovery = pairfinder_core::recovery::Recovery::open(selected.canonicalize()?)?;
    assert_eq!(recovery.items()?.len(), 1);
    Ok(())
}

#[test]
fn undo_recovers_only_the_new_keep_both_copy_after_restart() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let recovery = create_recovery(root)?;
    let source = root.join("source.txt");
    fs::write(&source, b"source contents")?;
    fs::set_permissions(&source, fs::Permissions::from_mode(0o751))?;
    fs::write(root.join("report.txt"), b"original destination")?;

    let skipped = journal_command(root, &["copy", "--skip", "source.txt", "report.txt"])?;
    assert!(skipped.status.success());
    let outcome: serde_json::Value = serde_json::from_slice(&skipped.stdout)?;
    assert_eq!(outcome["status"], "skipped");
    let history: serde_json::Value =
        serde_json::from_slice(&journal_command(root, &["history"])?.stdout)?;
    assert_eq!(history, serde_json::json!([]));

    let copied = journal_command(root, &["copy", "--keep-both", "source.txt", "report.txt"])?;
    assert!(
        copied.status.success(),
        "{}",
        String::from_utf8_lossy(&copied.stderr)
    );
    let outcome: serde_json::Value = serde_json::from_slice(&copied.stdout)?;
    assert_eq!(outcome["status"], "copied");
    let path = root.canonicalize()?.join("report (2).txt");
    assert_eq!(outcome["path"].as_str(), path.to_str());
    assert_eq!(fs::read(&path)?, b"source contents");
    assert_eq!(fs::metadata(&path)?.permissions().mode() & 0o777, 0o751);
    let history: serde_json::Value =
        serde_json::from_slice(&journal_command(root, &["history"])?.stdout)?;
    assert_eq!(history[0]["status"], "ready");
    assert_eq!(history[0]["requires_recovery"], true);
    assert_eq!(
        history[0]["source"].as_str(),
        root.canonicalize()?.join("source.txt").to_str()
    );
    assert_eq!(history[0]["destination"].as_str(), path.to_str());
    let id = history[0]["id"].as_str().unwrap();

    fs::write(&source, b"newer source contents")?;
    fs::set_permissions(&source, fs::Permissions::from_mode(0o640))?;
    let source_before_undo = fs::metadata(&source)?;
    assert!(!journal_command(root, &["undo", id])?.status.success());
    let undone = journal_command(root, &["undo", id, "recovery"])?;
    assert!(
        undone.status.success(),
        "{}",
        String::from_utf8_lossy(&undone.stderr)
    );
    assert!(!path.exists());
    let source_after_undo = fs::metadata(&source)?;
    assert_eq!(
        source_after_undo.permissions(),
        source_before_undo.permissions()
    );
    assert_eq!(
        source_after_undo.modified()?,
        source_before_undo.modified()?
    );
    assert_eq!(fs::read(source)?, b"newer source contents");
    assert_eq!(fs::read(root.join("report.txt"))?, b"original destination");

    let items = recovery.items()?;
    assert_eq!(items.len(), 1);
    recovery.restore(&items[0].id, &path)?;
    assert_eq!(fs::metadata(&path)?.permissions().mode() & 0o777, 0o751);
    assert_eq!(fs::read(path)?, b"source contents");
    Ok(())
}

#[test]
fn a_folder_copy_can_be_recovered_after_restart() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let recovery = create_recovery(root)?;
    fs::create_dir_all(root.join("source/nested"))?;
    fs::create_dir(root.join("source/empty"))?;
    fs::write(root.join("source/nested/report"), b"copy this")?;
    std::os::unix::fs::symlink("..", root.join("source/nested/loop"))?;
    fs::create_dir(root.join("target"))?;
    fs::write(root.join("target/old"), b"keep this")?;

    let run = |args: &[&str]| -> io::Result<serde_json::Value> {
        let output = journal_command(root, args)?;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        Ok(serde_json::from_slice(&output.stdout)?)
    };
    assert_eq!(
        run(&["copy", "--skip", "source", "target"])?["status"],
        "skipped"
    );
    assert_eq!(run(&["history"])?, serde_json::json!([]));
    assert_eq!(
        run(&["copy", "--keep-both", "source", "target"])?["status"],
        "copied"
    );
    let copy = root.canonicalize()?.join("target (2)");
    assert!(copy.join("empty").is_dir());
    assert_eq!(fs::read(copy.join("nested/report"))?, b"copy this");
    assert_eq!(fs::read_link(copy.join("nested/loop"))?, Path::new(".."));
    let history = run(&["history"])?;
    assert_eq!(history[0]["status"], "ready");
    assert_eq!(history[0]["destination"].as_str(), copy.to_str());
    let id = history[0]["id"].as_str().unwrap();
    assert_eq!(run(&["undo", id, "recovery"])?["status"], "undone");
    assert!(!copy.exists());
    assert_eq!(fs::read(root.join("target/old"))?, b"keep this");
    let items = recovery.items()?;
    assert_eq!(items.len(), 1);
    recovery.restore(&items[0].id, &copy)?;
    assert_eq!(fs::read(copy.join("nested/report"))?, b"copy this");
    Ok(())
}

#[test]
fn folder_copy_undo_preserves_a_newer_edit_inside_the_tree() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let recovery = create_recovery(root)?;
    fs::create_dir_all(root.join("source/nested"))?;
    fs::write(root.join("source/nested/report"), b"first")?;
    let copy = journal_command(root, &["copy", "--skip", "source", "target"])?;
    assert!(
        copy.status.success(),
        "{}",
        String::from_utf8_lossy(&copy.stderr)
    );
    let history: serde_json::Value =
        serde_json::from_slice(&journal_command(root, &["history"])?.stdout)?;
    let id = history[0]["id"].as_str().unwrap();

    fs::write(root.join("target/nested/report"), b"newer")?;
    let undo = journal_command(root, &["undo", id, "recovery"])?;
    assert!(!undo.status.success());
    assert!(String::from_utf8_lossy(&undo.stderr).contains("changed since the operation"));
    assert_eq!(fs::read(root.join("target/nested/report"))?, b"newer");
    assert!(recovery.items()?.is_empty());
    Ok(())
}

#[test]
fn a_folder_copy_cannot_publish_inside_its_source_or_copy_special_entries() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let source = root.join("source");
    fs::create_dir(&source)?;
    std::os::unix::fs::symlink(&source, root.join("alias"))?;
    let overlap = journal_command(root, &["copy", "--keep-both", "source", "alias/nested"])?;
    assert!(!overlap.status.success());
    assert!(String::from_utf8_lossy(&overlap.stderr).contains("inside the source folder"));
    assert_eq!(fs::read_dir(&source)?.count(), 0);

    // A live Unix socket stands in for device nodes and other unsupported entries.
    let _socket = std::os::unix::net::UnixListener::bind(source.join("socket"))?;
    let failed = journal_command(root, &["copy", "--skip", "source", "target"])?;
    assert!(!failed.status.success());
    assert!(String::from_utf8_lossy(&failed.stderr).contains("unsupported item"));
    assert!(!root.join("target").exists());
    assert!(fs::read_dir(root)?.all(|entry| !entry
        .unwrap()
        .file_name()
        .to_string_lossy()
        .starts_with(".pairfinder-folder-copy-")));
    let history: serde_json::Value =
        serde_json::from_slice(&journal_command(root, &["history"])?.stdout)?;
    assert_eq!(history, serde_json::json!([]));
    Ok(())
}

#[test]
fn a_reviewed_copy_replacement_preserves_the_old_item_and_can_be_undone() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let recovery = create_recovery(root)?;
    let source = root.join("source");
    let destination = root.join("report");
    fs::write(&source, b"new contents")?;
    fs::write(&destination, b"old contents")?;
    fs::set_permissions(&destination, fs::Permissions::from_mode(0o640))?;

    let review = review_replacement(root)?;
    assert_eq!(fs::read(&destination)?, b"old contents");
    assert!(recovery.items()?.is_empty());
    let replaced = journal_command(
        root,
        &["replace-copy", "recovery", "source", "report", &review],
    )?;
    assert!(
        replaced.status.success(),
        "{}",
        String::from_utf8_lossy(&replaced.stderr)
    );
    assert_eq!(fs::read(&destination)?, b"new contents");
    assert_eq!(recovery.items()?.len(), 1);

    let id = completed_operation_id(root)?;
    let undone = journal_command(root, &["undo", &id])?;
    assert!(
        undone.status.success(),
        "{}",
        String::from_utf8_lossy(&undone.stderr)
    );
    assert_eq!(fs::read(&destination)?, b"old contents");
    assert_eq!(
        fs::metadata(&destination)?.permissions().mode() & 0o777,
        0o640
    );
    assert_eq!(fs::read(&source)?, b"new contents");
    let items = recovery.items()?;
    assert_eq!(items.len(), 1);
    let alternate = root.canonicalize()?.join("replacement copy");
    recovery.restore(&items[0].id, &alternate)?;
    assert_eq!(fs::read(alternate)?, b"new contents");
    Ok(())
}

#[test]
fn a_replacement_review_expires_when_the_collision_changes() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let recovery = create_recovery(root)?;
    fs::write(root.join("source"), b"copy")?;
    let destination = root.join("report");
    fs::write(&destination, b"old version")?;

    let review = review_replacement(root)?;
    fs::write(&destination, b"new version")?;
    let replaced = journal_command(
        root,
        &["replace-copy", "recovery", "source", "report", &review],
    )?;
    assert!(!replaced.status.success());
    assert!(String::from_utf8_lossy(&replaced.stderr).contains("review it again"));
    assert_eq!(fs::read(destination)?, b"new version");
    assert!(recovery.items()?.is_empty());
    Ok(())
}

#[test]
fn undoing_a_replacement_preserves_a_newer_edit_and_the_original() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let recovery = create_recovery(root)?;
    let destination = root.canonicalize()?.join("report");
    fs::write(root.join("source"), b"copy")?;
    fs::write(&destination, b"old contents")?;
    let review = review_replacement(root)?;
    let replaced = journal_command(
        root,
        &["replace-copy", "recovery", "source", "report", &review],
    )?;
    assert!(
        replaced.status.success(),
        "{}",
        String::from_utf8_lossy(&replaced.stderr)
    );

    let id = completed_operation_id(root)?;
    fs::write(&destination, b"edit")?;
    let undone = journal_command(root, &["undo", &id])?;
    assert!(!undone.status.success());
    assert!(String::from_utf8_lossy(&undone.stderr).contains("replacement file changed"));
    assert_eq!(fs::read(&destination)?, b"edit");
    let items = recovery.items()?;
    assert_eq!(items.len(), 1);
    let alternate = root.canonicalize()?.join("original");
    recovery.restore(&items[0].id, &alternate)?;
    assert_eq!(fs::read(alternate)?, b"old contents");
    Ok(())
}

#[test]
fn replacement_requires_an_existing_regular_collision_and_private_recovery() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    fs::write(root.join("source"), b"copy")?;
    let recovery = create_recovery(root)?;
    assert!(
        !journal_command(root, &["review-replace", "recovery", "source", "report"])?
            .status
            .success()
    );
    let destination = root.join("report");
    std::os::unix::fs::symlink(root.join("source"), &destination)?;
    assert!(
        !journal_command(root, &["review-replace", "recovery", "source", "report"])?
            .status
            .success()
    );
    assert!(fs::symlink_metadata(&destination)?.file_type().is_symlink());

    fs::remove_file(&destination)?;
    fs::write(&destination, b"existing")?;
    let review = review_replacement(root)?;
    fs::set_permissions(root.join("recovery"), fs::Permissions::from_mode(0o755))?;
    let result = journal_command(
        root,
        &["replace-copy", "recovery", "source", "report", &review],
    )?;
    assert!(!result.status.success());
    assert_eq!(fs::read(destination)?, b"existing");
    fs::set_permissions(root.join("recovery"), fs::Permissions::from_mode(0o700))?;
    assert!(recovery.items()?.is_empty());
    Ok(())
}

#[test]
fn undo_preserves_an_edit_or_replacement_of_a_copy() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let root = tree.path();
    let recovery = create_recovery(root)?;
    fs::write(root.join("source"), b"draft")?;
    assert!(
        journal_command(root, &["copy", "--skip", "source", "copy"])?
            .status
            .success()
    );
    let id = completed_operation_id(root)?;
    let path = root.join("copy");

    // The edit keeps the same inode and size.
    fs::write(&path, b"edits")?;
    let undone = journal_command(root, &["undo", &id, "recovery"])?;
    assert!(!undone.status.success());
    assert!(String::from_utf8_lossy(&undone.stderr).contains("copied file changed"));
    assert_eq!(fs::read(&path)?, b"edits");

    fs::rename(&path, root.join("edited"))?;
    fs::write(&path, b"draft")?;
    assert!(!journal_command(root, &["undo", &id, "recovery"])?
        .status
        .success());
    assert_eq!(fs::read(path)?, b"draft");
    assert_eq!(fs::read(root.join("edited"))?, b"edits");
    assert_eq!(fs::read(root.join("source"))?, b"draft");
    assert!(recovery.items()?.is_empty());
    Ok(())
}

#[test]
fn undo_recovers_an_empty_new_folder_but_preserves_one_with_contents() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let recovery = create_recovery(tree.path())?;
    let create_folder = |name| -> io::Result<String> {
        let output = journal_command(tree.path(), &["create-folder", "--skip", name])?;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        completed_operation_id(tree.path())
    };

    let id = create_folder("Empty")?;
    assert!(tree.path().join("Empty").is_dir());
    let undone = journal_command(tree.path(), &["undo", &id, "recovery"])?;
    assert!(
        undone.status.success(),
        "{}",
        String::from_utf8_lossy(&undone.stderr)
    );
    assert!(!tree.path().join("Empty").exists());

    let id = create_folder("Work")?;
    fs::write(tree.path().join("Work/notes"), b"new notes")?;
    assert!(!journal_command(tree.path(), &["undo", &id, "recovery"])?
        .status
        .success());
    assert_eq!(fs::read(tree.path().join("Work/notes"))?, b"new notes");
    let items = recovery.items()?;
    assert_eq!(items.len(), 1);
    let empty = tree.path().canonicalize()?.join("Empty");
    recovery.restore(&items[0].id, &empty)?;
    assert!(empty.is_dir());
    Ok(())
}

#[test]
fn undo_preserves_an_edit_or_replacement_of_a_created_file() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let recovery = create_recovery(tree.path())?;
    let created = journal_command(tree.path(), &["create", "--skip", "notes"])?;
    assert!(created.status.success());
    let id = completed_operation_id(tree.path())?;
    let path = tree.path().join("notes");
    fs::write(&path, b"new notes")?;

    assert!(!journal_command(tree.path(), &["undo", &id, "recovery"])?
        .status
        .success());
    assert_eq!(fs::read(&path)?, b"new notes");

    fs::rename(&path, tree.path().join("saved notes"))?;
    std::os::unix::fs::symlink("saved notes", &path)?;
    assert!(!journal_command(tree.path(), &["undo", &id, "recovery"])?
        .status
        .success());
    assert_eq!(fs::read_link(&path)?, std::path::Path::new("saved notes"));
    assert_eq!(fs::read(path)?, b"new notes");
    assert!(recovery.items()?.is_empty());
    Ok(())
}

#[test]
fn undo_preserves_a_new_file_at_the_original_path() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    fs::write(tree.path().join("draft"), b"draft")?;
    let id = record_rename(tree.path())?;
    fs::write(tree.path().join("draft"), b"newer file")?;

    let output = journal_command(tree.path(), &["undo", &id])?;
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("original path is occupied"));
    assert_eq!(fs::read(tree.path().join("draft"))?, b"newer file");
    assert_eq!(fs::read(tree.path().join("report"))?, b"draft");

    fs::rename(tree.path().join("draft"), tree.path().join("kept"))?;
    assert!(journal_command(tree.path(), &["undo", &id])?
        .status
        .success());
    assert_eq!(fs::read(tree.path().join("kept"))?, b"newer file");
    Ok(())
}

#[test]
fn undo_preserves_an_in_place_edit_to_the_moved_file() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    fs::write(tree.path().join("draft"), b"draft")?;
    let id = record_rename(tree.path())?;

    // Same inode and size as the file at move time.
    fs::write(tree.path().join("report"), b"edits")?;
    let output = journal_command(tree.path(), &["undo", &id])?;
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("moved file changed"));
    assert!(!tree.path().join("draft").exists());
    assert_eq!(fs::read(tree.path().join("report"))?, b"edits");
    Ok(())
}

#[test]
fn undo_preserves_files_when_a_parent_is_replaced() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    let folder = tree.path().join("source");
    fs::create_dir(&folder)?;
    fs::write(folder.join("draft"), b"draft")?;
    let moved = journal_command(tree.path(), &["move", "--skip", "source/draft", "report"])?;
    assert!(
        moved.status.success(),
        "{}",
        String::from_utf8_lossy(&moved.stderr)
    );
    let id = completed_operation_id(tree.path())?;
    fs::rename(&folder, tree.path().join("moved source"))?;
    fs::create_dir(&folder)?;

    let output = journal_command(tree.path(), &["undo", &id])?;
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("directory identity has changed"));
    assert!(!folder.join("draft").exists());
    assert_eq!(fs::read(tree.path().join("report"))?, b"draft");
    Ok(())
}

#[cfg(unix)]
#[test]
fn unrecorded_operations_protect_a_journal_without_creating_it() -> io::Result<()> {
    let tree = tempfile::tempdir()?;
    fs::create_dir(tree.path().join("state"))?;
    std::os::unix::fs::symlink("state", tree.path().join("state-alias"))?;
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
            .current_dir(tree.path())
            .args(["--protect-journal", "state-alias/history"])
            .args(args)
            .output()
    };
    let moved = run(&["move", "--skip", "state", "relocated"])?;
    assert!(!moved.status.success());
    assert!(String::from_utf8_lossy(&moved.stderr).contains("protected journal location"));
    let created = run(&["create", "--skip", "state/history"])?;
    assert!(!created.status.success());
    assert!(String::from_utf8_lossy(&created.stderr).contains("protected journal location"));
    assert!(tree.path().join("state").is_dir());

    fs::write(tree.path().join("draft"), b"draft")?;
    let copied = run(&["copy", "--skip", "draft", "state/history"])?;
    assert!(!copied.status.success());
    assert!(String::from_utf8_lossy(&copied.stderr).contains("protected journal location"));
    let copied = run(&["copy", "--skip", "draft", "copy"])?;
    assert!(copied.status.success());
    assert!(String::from_utf8_lossy(&copied.stderr).contains("no undo"));
    assert_eq!(fs::read(tree.path().join("copy"))?, b"draft");
    let renamed = run(&["rename", "--skip", "draft", "report"])?;
    assert!(renamed.status.success());
    assert!(String::from_utf8_lossy(&renamed.stderr).contains("no undo"));
    assert_eq!(fs::read(tree.path().join("report"))?, b"draft");
    assert!(!tree.path().join("state/history").exists());

    fs::DirBuilder::new()
        .mode(0o700)
        .create(tree.path().join("state/history"))?;
    fs::write(
        tree.path().join("state/history/record.json"),
        b"journal entry",
    )?;
    let copied = run(&["copy", "--skip", "state/history/record.json", "record"])?;
    assert!(!copied.status.success());
    assert!(String::from_utf8_lossy(&copied.stderr).contains("protected journal location"));
    assert!(!tree.path().join("record").exists());
    Ok(())
}

fn review_replacement(root: &Path) -> io::Result<String> {
    let review = journal_command(root, &["review-replace", "recovery", "source", "report"])?;
    assert!(
        review.status.success(),
        "{}",
        String::from_utf8_lossy(&review.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&review.stdout)?;
    Ok(result["review"].as_str().unwrap().to_owned())
}

fn create_recovery(folder: &Path) -> io::Result<pairfinder_core::recovery::Recovery> {
    let root = folder.canonicalize()?.join("recovery");
    fs::DirBuilder::new().mode(0o700).create(&root)?;
    pairfinder_core::recovery::Recovery::open(root)
}

fn journal_command(directory: &std::path::Path, args: &[&str]) -> io::Result<std::process::Output> {
    Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
        .current_dir(directory)
        .args(["--journal", "history"])
        .args(args)
        .output()
}

fn record_rename(directory: &std::path::Path) -> io::Result<String> {
    let moved = journal_command(directory, &["rename", "--skip", "draft", "report"])?;
    assert!(
        moved.status.success(),
        "{}",
        String::from_utf8_lossy(&moved.stderr)
    );
    completed_operation_id(directory)
}

fn completed_operation_id(directory: &std::path::Path) -> io::Result<String> {
    let listed = journal_command(directory, &["history"])?;
    assert!(listed.status.success());
    let history: serde_json::Value = serde_json::from_slice(&listed.stdout)?;
    assert_eq!(history[0]["status"], "ready");
    Ok(history[0]["id"].as_str().unwrap().to_owned())
}
