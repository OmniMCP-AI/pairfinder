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
    assert_eq!(
        triggered["entries"][0]["copy"]["source"],
        right.canonicalize()?.join("arrived").to_str().unwrap()
    );
    assert_eq!(
        triggered["entries"][0]["copy"]["destination"],
        left.canonicalize()?.join("arrived").to_str().unwrap()
    );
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

#[cfg(target_os = "macos")]
#[test]
fn a_scheduled_repeat_explains_an_occupied_destination_after_a_user_edit() -> std::io::Result<()> {
    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    fs::create_dir(&left)?;
    fs::create_dir(&right)?;
    let source = right.join("report.txt");
    let destination = left.join("report.txt");
    fs::write(&source, b"approved version")?;

    let compare = env!("CARGO_BIN_EXE_pairfinder-compare");
    let save = Command::new(compare)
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
    let scheduled_recheck = || -> std::io::Result<Value> {
        let preview = Command::new(compare)
            .args(["--recheck-pair", saved.trim(), "--scheduled-preview"])
            .output()?;
        assert!(
            preview.status.success(),
            "{}",
            String::from_utf8_lossy(&preview.stderr)
        );
        Ok(serde_json::from_slice(&preview.stdout)?)
    };

    let first = scheduled_recheck()?;
    assert_eq!(first["entries"][0]["copy"]["direction"], "right_to_left");
    assert!(!destination.exists());

    fs::write(&destination, b"user edit")?;
    fs::create_dir(left.join("left-only"))?;
    let repeat = scheduled_recheck()?;
    let conflict = &repeat["entries"][1];
    assert_eq!(conflict["path"], "report.txt");
    assert_eq!(conflict["status"], "Differs");
    assert_eq!(
        conflict["copyIssue"],
        format!(
            "Destination occupied at {}. Both entries are kept.",
            destination.canonicalize()?.display()
        )
    );
    assert!(conflict.get("copy").is_none());
    assert!(conflict.get("replacements").is_none());
    assert_eq!(repeat["entries"][0]["path"], "left-only");
    assert!(repeat["entries"][0]["copy"].is_null());
    assert!(repeat["entries"][0].get("copyIssue").is_none());
    assert_eq!(fs::read(&source)?, b"approved version");
    assert_eq!(fs::read(&destination)?, b"user edit");
    Ok(())
}

#[cfg(target_os = "macos")]
#[test]
fn a_scheduled_repeat_explains_lost_destination_write_permission() -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;

    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    fs::create_dir(&left)?;
    fs::create_dir(&right)?;
    let source = right.join("report.txt");
    let destination = left.join("report.txt");
    fs::write(&source, b"approved version")?;

    let compare = env!("CARGO_BIN_EXE_pairfinder-compare");
    let save = Command::new(compare)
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
    let scheduled_recheck = || -> std::io::Result<Value> {
        let preview = Command::new(compare)
            .args(["--recheck-pair", saved.trim(), "--scheduled-preview"])
            .output()?;
        assert!(
            preview.status.success(),
            "{}",
            String::from_utf8_lossy(&preview.stderr)
        );
        Ok(serde_json::from_slice(&preview.stdout)?)
    };
    assert_eq!(
        scheduled_recheck()?["entries"][0]["copy"]["direction"],
        "right_to_left"
    );

    let original = fs::metadata(&left)?.permissions();
    fs::set_permissions(&left, fs::Permissions::from_mode(0o500))?;
    let restricted = scheduled_recheck();
    fs::set_permissions(&left, original)?;
    let restricted = restricted?;
    let entry = &restricted["entries"][0];
    assert_eq!(entry["path"], "report.txt");
    assert!(entry["copy"].is_null());
    assert!(
        entry["copyIssue"]
            .as_str()
            .expect("the candidate should explain why it is blocked")
            .starts_with("Cannot create a file in the destination folder"),
        "{entry}"
    );
    assert!(!destination.exists());
    assert_eq!(fs::read(&source)?, b"approved version");
    assert_eq!(
        scheduled_recheck()?["entries"][0]["copy"]["direction"],
        "right_to_left"
    );
    Ok(())
}

#[cfg(target_os = "macos")]
#[test]
fn a_saved_pair_copy_can_be_recovered_from_history_without_its_process_output(
) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;

    let fixture = tempfile::tempdir()?;
    let root = fixture.path().canonicalize()?;
    let left = root.join("left");
    let right = root.join("right");
    let journal = root.join("history");
    let recovery = root.join("recovery");
    fs::create_dir(&left)?;
    fs::create_dir(&right)?;
    fs::DirBuilder::new().mode(0o700).create(&recovery)?;
    let source = left.join("report");
    let destination = right.join("report");
    fs::write(&source, b"approved draft")?;
    let compare = env!("CARGO_BIN_EXE_pairfinder-compare");
    let fileops = env!("CARGO_BIN_EXE_pairfinder-fileops");
    let saved = Command::new(compare)
        .arg("--save-pair")
        .arg(&left)
        .arg(&right)
        .arg("left_to_right")
        .output()?;
    assert!(saved.status.success());
    let saved = String::from_utf8(saved.stdout).unwrap();
    let preview = Command::new(compare)
        .args(["--recheck-pair", saved.trim()])
        .output()?;
    assert!(preview.status.success());
    let preview: Value = serde_json::from_slice(&preview.stdout)?;
    let evidence = preview["entries"][0]["copy"]["evidence"].as_str().unwrap();
    let mut copy = Command::new(compare);
    copy.args(["--copy", evidence, "--pair", saved.trim(), "--journal"])
        .arg(&journal);
    fs::write(&destination, b"concurrent edit")?;
    let blocked = copy.output()?;
    assert!(blocked.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&blocked.stdout)?["status"],
        "blocked"
    );
    assert_eq!(fs::read(&destination)?, b"concurrent edit");
    fs::remove_file(&destination)?;

    // Like a client interrupted before consuming the receipt, reopen only the journal.
    assert!(copy.stdout(std::process::Stdio::null()).status()?.success());
    let history = Command::new(fileops)
        .arg("--journal")
        .arg(&journal)
        .arg("history")
        .output()?;
    assert!(history.status.success());
    let records: Vec<Value> = serde_json::from_slice(&history.stdout)?;
    assert_eq!(records.len(), 1);
    let record = &records[0];
    assert_eq!(record["source"], source.to_str().unwrap());
    assert_eq!(record["destination"], destination.to_str().unwrap());
    assert_eq!(record["status"], "ready");
    let undone = Command::new(fileops)
        .arg("--journal")
        .arg(&journal)
        .args(["undo", record["id"].as_str().unwrap()])
        .arg(&recovery)
        .output()?;
    assert!(
        undone.status.success(),
        "{}",
        String::from_utf8_lossy(&undone.stderr)
    );
    assert!(!destination.exists());
    assert_eq!(fs::read(source)?, b"approved draft");
    let item = fs::read_dir(&recovery)?
        .next()
        .unwrap()?
        .path()
        .join("item");
    assert_eq!(fs::read(item)?, b"approved draft");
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
fn stopping_a_reviewed_copy_keeps_completed_copies_and_their_undo() -> std::io::Result<()> {
    use std::io::Write;
    use std::os::fd::OwnedFd;
    use std::os::unix::fs::DirBuilderExt;
    use std::os::unix::net::UnixStream;

    let fixture = tempfile::tempdir()?;
    let root = fixture.path().canonicalize()?;
    let left = root.join("left");
    let right = root.join("right");
    let recovery = root.join("recovery");
    fs::create_dir(&left)?;
    fs::create_dir(&right)?;
    fs::DirBuilder::new().mode(0o700).create(&recovery)?;
    let files = ["completed", "active", "pending"];
    for name in files {
        fs::write(left.join(name), name)?;
    }

    let compare = env!("CARGO_BIN_EXE_pairfinder-compare");
    let run = |command: &mut Command| -> std::io::Result<Value> {
        let output = command.output()?;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        Ok(serde_json::from_slice(&output.stdout)?)
    };
    let preview = run(Command::new(compare).arg(&left).arg(&right))?;
    let evidence = |name: &str| {
        preview["entries"]
            .as_array()
            .unwrap()
            .iter()
            .find(|entry| entry["path"] == name)
            .unwrap()["copy"]["evidence"]
            .as_str()
            .unwrap()
    };
    let (reader, mut writer) = UnixStream::pair()?;
    let completed = run(Command::new(compare)
        .args(["--copy", evidence("completed"), "--cancel-stdin"])
        .stdin(OwnedFd::from(reader.try_clone()?)))?;
    assert_eq!(completed["status"], "copied");

    writer.write_all(&[1])?;
    let cancelled = run(Command::new(compare)
        .args(["--copy", evidence("active"), "--cancel-stdin"])
        .stdin(OwnedFd::from(reader)))?;
    assert_eq!(cancelled["status"], "cancelled");
    assert!(cancelled["undo"].is_null());
    assert_eq!(fs::read(right.join("completed"))?, b"completed");
    assert_eq!(fs::read_dir(&right)?.count(), 1);
    for name in files {
        assert_eq!(fs::read(left.join(name))?, name.as_bytes());
    }

    let receipt = completed["undo"].as_str().unwrap();
    let undone = run(Command::new(compare)
        .args(["--undo-copy", receipt])
        .arg(&recovery))?;
    assert_eq!(undone["status"], "undone");
    assert_eq!(fs::read_dir(&right)?.count(), 0);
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

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn comparison_replaces_only_the_confirmed_file_and_undo_restores_its_original(
) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;

    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    let recovery = fixture.path().join("recovery");
    let journal = fixture.path().join("history");
    fs::create_dir(&left)?;
    fs::create_dir(&right)?;
    fs::DirBuilder::new().mode(0o700).create(&recovery)?;
    let source = left.join("report");
    let destination = right.join("report");
    fs::write(&source, b"reviewed source")?;
    fs::write(&destination, b"original")?;
    fs::write(left.join("unselected"), b"another new file")?;
    let compare = env!("CARGO_BIN_EXE_pairfinder-compare");
    let fileops = env!("CARGO_BIN_EXE_pairfinder-fileops");
    let run = |command: &mut Command| -> std::io::Result<Value> {
        let output = command.output()?;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).map_err(std::io::Error::other)
    };
    let preview = || {
        let preview = run(Command::new(compare).arg(&left).arg(&right))?;
        assert!(preview["entries"][0]["copy"].is_null());
        let candidates = preview["entries"][0]["replacements"]
            .as_array()
            .expect("reviewed replacements");
        assert_eq!(candidates.len(), 2);
        let candidate = &candidates[0];
        assert_eq!(candidate["direction"], "left_to_right");
        assert_eq!(
            candidate["destination"],
            destination.canonicalize()?.to_str().unwrap()
        );
        Ok::<_, std::io::Error>(candidate["evidence"].as_str().unwrap().to_owned())
    };
    let review = |evidence: &str| {
        run(Command::new(compare)
            .args(["--review-replacement", evidence])
            .arg(&recovery))
    };
    let replace = |evidence: &str, approval: &str| {
        run(Command::new(compare)
            .args(["--replace-copy", evidence, approval])
            .arg(&recovery)
            .arg(&journal))
    };

    let evidence = preview()?;
    assert_eq!(
        run(Command::new(compare).args(["--copy", &evidence]))?["status"],
        "blocked"
    );
    let approval = review(&evidence)?;
    assert_eq!(approval["status"], "ready");
    assert_eq!(fs::read(&destination)?, b"original");
    assert!(!journal.exists());
    assert_eq!(fs::read_dir(&recovery)?.count(), 0);
    let approval = approval["approval"].as_str().unwrap();

    fs::write(&destination, b"destination changed after review")?;
    assert_eq!(replace(&evidence, approval)?["status"], "blocked");
    assert_eq!(fs::read(&destination)?, b"destination changed after review");
    assert_eq!(fs::read_dir(&recovery)?.count(), 0);

    let stale = preview()?;
    fs::write(&source, b"updated source")?;
    assert_eq!(review(&stale)?["status"], "blocked");
    let evidence = preview()?;
    let approval = review(&evidence)?;
    let approval = approval["approval"].as_str().unwrap();
    assert_eq!(replace(&evidence, approval)?["status"], "replaced");
    assert_eq!(fs::read(&destination)?, b"updated source");
    assert_eq!(fs::read(&source)?, b"updated source");
    assert!(!right.join("unselected").exists());

    let history = run(Command::new(fileops)
        .arg("--journal")
        .arg(&journal)
        .arg("history"))?;
    let record = &history[0];
    let original_id = record["original_recovery_id"].as_str().unwrap();
    assert_eq!(
        fs::read(recovery.join(original_id).join("item"))?,
        b"destination changed after review"
    );
    let undo = || {
        Command::new(fileops)
            .arg("--journal")
            .arg(&journal)
            .args(["undo", record["id"].as_str().unwrap()])
            .output()
    };
    assert!(undo()?.status.success());
    assert_eq!(fs::read(&destination)?, b"destination changed after review");

    let evidence = preview()?;
    let approval = review(&evidence)?;
    let approval = approval["approval"].as_str().unwrap();
    assert_eq!(replace(&evidence, approval)?["status"], "replaced");
    let history = run(Command::new(fileops)
        .arg("--journal")
        .arg(&journal)
        .arg("history"))?;
    let record = history
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["status"] == "ready")
        .unwrap();
    fs::write(&destination, b"newer work")?;
    let blocked = Command::new(fileops)
        .arg("--journal")
        .arg(&journal)
        .args(["undo", record["id"].as_str().unwrap()])
        .output()?;
    assert!(!blocked.status.success());
    assert_eq!(fs::read(&destination)?, b"newer work");
    Ok(())
}

#[cfg(target_os = "macos")]
#[test]
fn saved_pair_replacement_requires_its_direction_and_current_locations() -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;

    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    let recovery = fixture.path().join("recovery");
    let journal = fixture.path().join("history");
    fs::create_dir(&left)?;
    fs::create_dir(&right)?;
    fs::DirBuilder::new().mode(0o700).create(&recovery)?;
    fs::write(left.join("report"), b"original")?;
    fs::write(right.join("report"), b"reviewed source")?;
    let compare = env!("CARGO_BIN_EXE_pairfinder-compare");
    let run = |command: &mut Command| -> std::io::Result<Value> {
        let output = command.output()?;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).map_err(std::io::Error::other)
    };
    let save = |direction| {
        run(Command::new(compare)
            .arg("--save-pair")
            .arg(&left)
            .arg(&right)
            .arg(direction))
        .map(|pair| pair.to_string())
    };
    let saved = save("right_to_left")?;
    let wrong_direction = save("left_to_right")?;
    let recheck = |options: &[&str]| {
        run(Command::new(compare)
            .args(["--recheck-pair", &saved])
            .args(options))
    };
    let scheduled = recheck(&["--scheduled-preview"])?;
    assert!(scheduled["entries"][0]["replacements"].is_null());
    let excluded = recheck(&["--exclude", "report"])?;
    assert!(excluded["entries"][0]["replacements"].is_null());
    let fresh = recheck(&[])?;
    let replacements = fresh["entries"][0]["replacements"].as_array().unwrap();
    assert_eq!(replacements.len(), 1);
    assert_eq!(replacements[0]["direction"], "right_to_left");
    let evidence = replacements[0]["evidence"].as_str().unwrap();
    let review = |saved: &str| {
        run(Command::new(compare)
            .args(["--review-replacement", evidence])
            .arg(&recovery)
            .args(["--pair", saved]))
    };
    assert_eq!(review(&wrong_direction)?["status"], "blocked");
    let protected = run(Command::new(compare)
        .args(["--review-replacement", evidence])
        .arg(&recovery)
        .args(["--pair", &saved])
        .arg("--protect")
        .arg(&left))?;
    assert_eq!(protected["status"], "blocked");
    let reviewed = review(&saved)?;
    let approval = reviewed["approval"].as_str().unwrap();
    let away = fixture.path().join("away");
    fs::rename(&right, &away)?;
    fs::create_dir(&right)?;
    fs::write(right.join("report"), b"unapproved volume contents")?;
    let blocked = run(Command::new(compare)
        .args(["--replace-copy", evidence, approval])
        .arg(&recovery)
        .arg(&journal)
        .args(["--pair", &saved]))?;
    assert_eq!(blocked["status"], "blocked");
    assert_eq!(fs::read(left.join("report"))?, b"original");
    assert_eq!(fs::read_dir(&recovery)?.count(), 0);
    assert!(!journal.exists());
    Ok(())
}
