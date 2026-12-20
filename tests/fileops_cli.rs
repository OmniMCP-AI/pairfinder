#![cfg(any(target_os = "macos", target_os = "linux"))]

use std::{fs, io, process::Command};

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
    let id = completed_move_id(tree.path())?;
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
    let renamed = run(&["rename", "--skip", "draft", "report"])?;
    assert!(renamed.status.success());
    assert!(String::from_utf8_lossy(&renamed.stderr).contains("no undo"));
    assert_eq!(fs::read(tree.path().join("report"))?, b"draft");
    assert!(!tree.path().join("state/history").exists());
    Ok(())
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
    completed_move_id(directory)
}

fn completed_move_id(directory: &std::path::Path) -> io::Result<String> {
    let listed = journal_command(directory, &["history"])?;
    assert!(listed.status.success());
    let history: serde_json::Value = serde_json::from_slice(&listed.stdout)?;
    assert_eq!(history[0]["status"], "ready");
    Ok(history[0]["id"].as_str().unwrap().to_owned())
}
