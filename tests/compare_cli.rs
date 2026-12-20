#![cfg(unix)]

use serde_json::Value;
use std::fs;
use std::process::Command;

#[cfg(target_os = "macos")]
#[test]
fn saved_pair_rechecks_direction_and_rejects_a_disconnected_or_replaced_root() -> std::io::Result<()>
{
    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    fs::create_dir(&left)?;
    fs::create_dir(&right)?;
    fs::write(left.join("left-only"), "leave on left")?;
    let command = env!("CARGO_BIN_EXE_pairfinder-compare");
    let save = Command::new(command)
        .arg("--save-pair")
        .arg(&left)
        .arg(&right)
        .arg("right_to_left")
        .output()?;
    assert!(
        save.status.success(),
        "{}",
        String::from_utf8_lossy(&save.stderr)
    );
    let saved = String::from_utf8(save.stdout).unwrap();
    let recheck = || {
        Command::new(command)
            .args(["--recheck-pair", saved.trim()])
            .output()
    };

    fs::write(right.join("arrived"), "new since save")?;
    let preview = recheck()?;
    assert!(
        preview.status.success(),
        "{}",
        String::from_utf8_lossy(&preview.stderr)
    );
    let preview: Value = serde_json::from_slice(&preview.stdout)?;
    let entries = preview["entries"].as_array().unwrap();
    assert_eq!(entries[0]["path"], "arrived");
    assert_eq!(entries[0]["copy"]["direction"], "right_to_left");
    assert!(entries[1]["copy"].is_null());
    assert!(!left.join("arrived").exists());
    let scheduled = || {
        Command::new(command)
            .args(["--recheck-pair", saved.trim(), "--scheduled-preview"])
            .output()
    };
    let triggered = scheduled()?;
    assert!(
        triggered.status.success(),
        "{}",
        String::from_utf8_lossy(&triggered.stderr)
    );
    let triggered: Value = serde_json::from_slice(&triggered.stdout)?;
    assert_eq!(
        triggered["entries"][0]["copy"]["direction"],
        "right_to_left"
    );
    assert!(triggered["entries"][0]["copy"]["destination"].is_string());
    assert!(triggered["entries"][0]["copy"].get("evidence").is_none());
    assert!(triggered["entries"][1]["copy"].is_null());
    assert!(!left.join("arrived").exists());
    let evidence = entries[0]["copy"]["evidence"].as_str().unwrap();
    let copy = |evidence: &str| {
        Command::new(command)
            .args(["--copy", evidence, "--pair", saved.trim()])
            .output()
    };

    fs::write(right.join("arrived"), "edited after preview")?;
    let stale = copy(evidence)?;
    assert_eq!(
        serde_json::from_slice::<Value>(&stale.stdout)?["status"],
        "blocked"
    );
    assert!(!left.join("arrived").exists());

    let away = fixture.path().join("away");
    fs::rename(&left, &away)?;
    for disconnected in [recheck()?, scheduled()?] {
        assert!(!disconnected.status.success());
        assert!(disconnected.stdout.is_empty());
        assert!(String::from_utf8_lossy(&disconnected.stderr).contains("Left saved folder"));
    }
    let stopped = copy(evidence)?;
    assert_eq!(
        serde_json::from_slice::<Value>(&stopped.stdout)?["status"],
        "stopped"
    );
    fs::create_dir(&left)?;
    fs::write(left.join("private"), "unapproved root")?;
    for replaced in [recheck()?, scheduled()?] {
        assert!(!replaced.status.success());
        assert!(replaced.stdout.is_empty());
        assert!(String::from_utf8_lossy(&replaced.stderr).contains("the original folder changed"));
    }
    assert!(!left.join("arrived").exists());
    assert!(!away.join("arrived").exists());
    assert_eq!(fs::read(right.join("arrived"))?, b"edited after preview");

    fs::remove_file(left.join("private"))?;
    fs::remove_dir(&left)?;
    fs::rename(&away, &left)?;
    let preview = recheck()?;
    assert!(preview.status.success());
    let preview: Value = serde_json::from_slice(&preview.stdout)?;
    let evidence = preview["entries"][0]["copy"]["evidence"].as_str().unwrap();
    let completed = copy(evidence)?;
    let completed: Value = serde_json::from_slice(&completed.stdout)?;
    assert_eq!(completed["status"], "copied");
    assert!(completed["undo"].is_string());
    assert_eq!(fs::read(left.join("arrived"))?, b"edited after preview");
    Ok(())
}

#[test]
fn reports_nested_differences_and_keeps_an_unavailable_side_explicit() -> std::io::Result<()> {
    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    fs::create_dir_all(left.join("nested"))?;
    fs::create_dir_all(right.join("nested"))?;
    fs::write(left.join("nested/left.txt"), "left")?;
    fs::write(left.join("nested/changed.txt"), "abc")?;
    fs::write(right.join("nested/changed.txt"), "xyz")?;
    let compare = |right_path: &std::path::Path, options: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-compare"))
            .arg(&left)
            .arg(right_path)
            .arg("--recursive")
            .arg("--verify-contents")
            .args(options)
            .output()?;
        assert!(output.status.success(), "{:?}", output.stderr);
        serde_json::from_slice::<Value>(&output.stdout).map_err(std::io::Error::other)
    };
    let result = compare(&right, &[])?;
    assert_eq!(result["complete"], true);
    assert!(result["entries"]
        .as_array()
        .unwrap()
        .iter()
        .any(|entry| { entry["path"] == "nested/left.txt" && entry["status"] == "Only on left" }));
    assert!(result["entries"]
        .as_array()
        .unwrap()
        .iter()
        .any(|entry| { entry["path"] == "nested/changed.txt" && entry["status"] == "Differs" }));
    let excluded = compare(&right, &["--exclude", "nested"])?;
    assert_eq!(excluded["entries"][0]["status"], "Excluded");
    assert_eq!(excluded["entries"].as_array().unwrap().len(), 1);
    let partial = compare(&right.join("absent"), &[])?;
    assert_eq!(partial["complete"], false);
    assert_eq!(partial["errors"][0]["side"], "Right");
    assert!(partial["entries"]
        .as_array()
        .unwrap()
        .iter()
        .all(|entry| entry["status"] != "Only on left"));
    Ok(())
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn selected_copy_preserves_concurrent_edits_and_unselected_entries() -> std::io::Result<()> {
    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    fs::create_dir_all(left.join("nested"))?;
    fs::create_dir_all(right.join("nested"))?;
    for name in [
        "copy",
        "changed",
        "collision",
        "unselected",
        "after-disconnect",
    ] {
        fs::write(left.join("nested").join(name), name)?;
    }
    fs::write(right.join("right-only"), "right")?;
    fs::write(left.join("excluded"), "unreviewed")?;
    fs::write(left.join("conflict"), "from left")?;
    fs::write(right.join("conflict"), "keep on right")?;
    let command = env!("CARGO_BIN_EXE_pairfinder-compare");
    let output = Command::new(command)
        .arg(&left)
        .arg(&right)
        .args(["--recursive", "--exclude", "excluded"])
        .output()?;
    assert!(output.status.success());
    let preview: Value = serde_json::from_slice(&output.stdout)?;
    let entries = preview["entries"].as_array().unwrap();
    let entry = |path: &str| entries.iter().find(|row| row["path"] == path).unwrap();
    assert_eq!(entry("nested/copy")["copy"]["direction"], "left_to_right");
    assert_eq!(
        entry("nested/copy")["copy"]["destination"],
        right.canonicalize()?.join("nested/copy").to_str().unwrap()
    );
    assert_eq!(entry("right-only")["copy"]["direction"], "right_to_left");
    assert!(entry("conflict")["copy"].is_null());
    assert!(entry("excluded")["copy"].is_null());
    assert!(!right.join("nested/copy").exists());

    let apply = |path: &str| -> std::io::Result<Value> {
        let evidence = entry(path)["copy"]["evidence"].as_str().unwrap();
        let output = Command::new(command).args(["--copy", evidence]).output()?;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).map_err(std::io::Error::other)
    };
    let source = left.join("nested/changed");
    let modified = fs::metadata(&source)?.modified()?;
    fs::write(&source, "CHANGED")?;
    fs::File::options()
        .write(true)
        .open(&source)?
        .set_times(fs::FileTimes::new().set_modified(modified))?;
    fs::write(right.join("nested/collision"), "arrived while reviewing")?;
    assert_eq!(apply("nested/changed")?["status"], "blocked");
    assert_eq!(apply("nested/collision")?["status"], "blocked");
    assert_eq!(apply("nested/copy")?["status"], "copied");
    assert_eq!(apply("right-only")?["status"], "copied");
    assert_eq!(fs::read(right.join("nested/copy"))?, b"copy");
    assert_eq!(
        fs::metadata(left.join("nested/copy"))?.modified()?,
        fs::metadata(right.join("nested/copy"))?.modified()?
    );
    assert_eq!(fs::read(left.join("right-only"))?, b"right");
    assert_eq!(
        fs::read(right.join("nested/collision"))?,
        b"arrived while reviewing"
    );
    assert!(!right.join("nested/changed").exists());
    assert!(!right.join("nested/unselected").exists());
    assert_eq!(fs::read(&source)?, b"CHANGED");
    let disconnected = fixture.path().join("disconnected");
    fs::rename(&right, &disconnected)?;
    assert_eq!(apply("nested/after-disconnect")?["status"], "blocked");
    fs::create_dir_all(right.join("nested"))?;
    assert_eq!(apply("nested/after-disconnect")?["status"], "blocked");
    assert!(!right.join("nested/after-disconnect").exists());
    assert!(!disconnected.join("nested/after-disconnect").exists());
    assert_eq!(
        fs::read(left.join("nested/after-disconnect"))?,
        b"after-disconnect"
    );
    Ok(())
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn undo_only_moves_unchanged_copies_into_private_recovery() -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;

    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    let recovery = fixture.path().join("recovery");
    fs::create_dir(&left)?;
    fs::create_dir(&right)?;
    fs::create_dir(&recovery)?;
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700))?;
    fs::write(left.join("undo"), "original")?;
    fs::write(left.join("edited"), "source")?;
    let command = env!("CARGO_BIN_EXE_pairfinder-compare");
    let run = |command: &mut Command| -> std::io::Result<Value> {
        let output = command.output()?;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).map_err(std::io::Error::other)
    };
    let preview = run(Command::new(command).arg(&left).arg(&right))?;
    let copy = |path: &str| -> std::io::Result<Value> {
        let entry = preview["entries"]
            .as_array()
            .unwrap()
            .iter()
            .find(|entry| entry["path"] == path)
            .unwrap();
        run(Command::new(command).args(["--copy", entry["copy"]["evidence"].as_str().unwrap()]))
    };
    let undo = |outcome: &Value| {
        run(Command::new(command)
            .args(["--undo-copy", outcome["undo"].as_str().unwrap()])
            .arg(&recovery))
    };
    let unchanged = copy("undo")?;
    let edited = copy("edited")?;
    fs::write(right.join("edited"), "new work")?;
    assert_eq!(undo(&edited)?["status"], "undo_blocked");
    assert_eq!(fs::read(right.join("edited"))?, b"new work");
    assert_eq!(fs::read(left.join("edited"))?, b"source");
    let outcome = undo(&unchanged)?;
    assert_eq!(outcome["status"], "undone");
    let id = outcome["recoveryID"].as_str().unwrap();
    assert_eq!(fs::read(recovery.join(id).join("item"))?, b"original");
    assert_eq!(fs::read(left.join("undo"))?, b"original");
    assert!(!right.join("undo").exists());
    assert_eq!(undo(&unchanged)?["status"], "undo_blocked");
    Ok(())
}
