#![cfg(target_os = "macos")]

use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};

use serde_json::Value;

const CLI: &str = env!("CARGO_BIN_EXE_pairfinder-convert");
const RECOVERY: &str = env!("CARGO_BIN_EXE_pairfinder-compare");

fn response(mut process: Command) -> Value {
    let output = process.output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn preview(source: &Path, output: &Path) -> Value {
    let mut command = Command::new(CLI);
    command.arg("preview").arg(source).arg(output).arg("19");
    response(command)
}

fn run_protected(review: &Value, protected: Option<&Path>) -> Value {
    let mut command = Command::new(CLI);
    command
        .arg("apply")
        .arg(review["evidence"].as_str().unwrap());
    if let Some(path) = protected {
        command.arg("--protect").arg(path);
    }
    let child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    // Leave the approval session open until the operation completes.
    let mut child = child;
    let session = child.stdin.take().unwrap();
    let output = child.wait_with_output().unwrap();
    drop(session);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn run(review: &Value) -> Value {
    run_protected(review, None)
}

#[test]
fn previews_converts_and_undoes_a_binary_property_list() {
    use std::os::unix::fs::PermissionsExt;

    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("-settings ; 雪.plist");
    let output = fixture.path().join("settings copy.json");
    let recovery = fixture.path().join("Recovery");
    fs::create_dir(&recovery).unwrap();
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(
        &source,
        r#"<?xml version="1.0"?><plist version="1.0"><dict><key>Name</key><string>雪</string><key>Enabled</key><true/><key>Count</key><integer>42</integer></dict></plist>"#,
    )
    .unwrap();
    assert!(Command::new("/usr/bin/plutil")
        .args(["-convert", "binary1", "--"])
        .arg(&source)
        .status()
        .unwrap()
        .success());
    let original = fs::read(&source).unwrap();
    assert!(original.starts_with(b"bplist00"));

    let mut command = Command::new(CLI);
    command.arg("preview-plist-json").arg(&source).arg(&output);
    let review = response(command);
    let expected = serde_json::json!({"Name": "雪", "Enabled": true, "Count": 42});
    assert_eq!(
        serde_json::from_str::<Value>(review["sampleJson"].as_str().unwrap()).unwrap(),
        expected
    );
    let argv = review["argv"].as_array().unwrap();
    assert_eq!(
        argv[..7],
        ["/usr/bin/plutil", "-convert", "json", "-r", "-o", "-", "--"]
    );
    assert_eq!(argv.len(), 8);
    assert!(argv[7].as_str().unwrap().ends_with("-settings ; 雪.plist"));
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);

    let mut changed_review = review.clone();
    let mut evidence: Value = serde_json::from_str(review["evidence"].as_str().unwrap()).unwrap();
    evidence["plist_json_bytes"] = Value::from(1);
    changed_review["evidence"] = Value::from(evidence.to_string());
    assert_eq!(run(&changed_review)["status"], "blocked");
    assert!(!output.exists());

    fs::write(&output, "keep my file").unwrap();
    assert_eq!(run(&review)["status"], "blocked");
    assert_eq!(fs::read_to_string(&output).unwrap(), "keep my file");
    fs::remove_file(&output).unwrap();

    let result = run(&review);
    assert_eq!(result["status"], "copied", "{result}");
    let converted = fs::read(&output).unwrap();
    assert_eq!(review["jsonBytes"], converted.len());
    assert_eq!(
        serde_json::from_slice::<Value>(&converted).unwrap(),
        expected
    );
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 3);
    assert_eq!(fs::read(&source).unwrap(), original);

    let mut undo = Command::new(RECOVERY);
    undo.arg("--undo-copy")
        .arg(result["undo"].as_str().unwrap())
        .arg(&recovery);
    assert_eq!(response(undo)["status"], "undone");
    assert!(!output.exists());
    assert_eq!(fs::read(&source).unwrap(), original);
}

#[test]
fn refuses_a_property_list_with_values_that_json_cannot_represent() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("date.plist");
    let output = fixture.path().join("date.json");
    let original = r#"<?xml version="1.0"?><plist version="1.0"><dict><key>Created</key><date>2025-02-03T04:05:06Z</date></dict></plist>"#;
    fs::write(&source, original).unwrap();
    let rejected = Command::new(CLI)
        .arg("preview-plist-json")
        .arg(&source)
        .arg(&output)
        .output()
        .unwrap();
    assert!(!rejected.status.success());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("JSON-compatible values"));
    assert!(!output.exists());
    assert_eq!(fs::read_to_string(&source).unwrap(), original);
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 1);
}

#[test]
fn previews_extracts_and_undoes_a_multi_member_gzip() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("-archive; 日本語.gz");
    let output = fixture.path().join("extracted.bin");
    let recovery = fixture.path().join("Recovery");
    fs::create_dir(&recovery).unwrap();
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700)).unwrap();
    // Two concatenated Gzip members containing "first\n" and "second\n".
    let compressed = [
        31, 139, 8, 0, 0, 0, 0, 0, 2, 255, 75, 203, 44, 42, 46, 225, 2, 0, 42, 179, 74, 199, 6, 0,
        0, 0, 31, 139, 8, 0, 0, 0, 0, 0, 2, 255, 43, 78, 77, 206, 207, 75, 225, 2, 0, 126, 192, 15,
        6, 7, 0, 0, 0,
    ];
    fs::write(&source, compressed).unwrap();

    let mut command = Command::new(CLI);
    command.arg("preview-gunzip").arg(&source).arg(&output);
    let review = response(command);
    assert_eq!(review["compressedBytes"], compressed.len());
    assert_eq!(review["expandedBytes"], 13);
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);
    let argv = review["argv"].as_array().unwrap();
    assert_eq!(argv.len(), 5);
    assert_eq!(argv[..4], ["/usr/bin/gzip", "-d", "-c", "--"]);
    assert!(argv[4].as_str().unwrap().ends_with("-archive; 日本語.gz"));

    let mut edited = review.clone();
    let mut evidence: Value = serde_json::from_str(review["evidence"].as_str().unwrap()).unwrap();
    evidence["expanded_bytes"] = Value::from(6);
    edited["evidence"] = Value::from(evidence.to_string());
    assert_eq!(run(&edited)["status"], "blocked");
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);

    let result = run(&review);
    assert_eq!(result["status"], "copied", "{result}");
    assert_eq!(fs::read(&output).unwrap(), b"first\nsecond\n");
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 3);

    let mut undo = Command::new(RECOVERY);
    undo.arg("--undo-copy")
        .arg(result["undo"].as_str().unwrap())
        .arg(&recovery);
    assert_eq!(response(undo)["status"], "undone");
    assert!(!output.exists());
    assert_eq!(fs::read(&source).unwrap(), compressed);
}

#[test]
fn gzip_extraction_enforces_the_combined_expanded_size() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("combined.gz");
    let output = fixture.path().join("combined");
    let input = tempfile::tempfile().unwrap();
    input.set_len(16 * 1024 * 1024).unwrap();
    let compressed = Command::new("/usr/bin/gzip")
        .args(["-n", "-c"])
        .stdin(input)
        .output()
        .unwrap();
    assert!(compressed.status.success());
    let member = compressed.stdout;
    let limit = 32 * 1024 * 1024;
    let archive = member.repeat(2);
    fs::write(&source, &archive).unwrap();
    let preview = || {
        let mut command = Command::new(CLI);
        command.arg("preview-gunzip").arg(&source).arg(&output);
        command
    };
    assert_eq!(response(preview())["expandedBytes"], limit);

    fs::write(&source, member.repeat(3)).unwrap();
    let denied = preview().output().unwrap();
    assert!(!denied.status.success());
    assert!(String::from_utf8_lossy(&denied.stderr).contains("32 MiB output limit"));
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 1);
}

#[test]
fn previews_and_undoes_a_gzip_copy() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("-archive me; 日本語.log");
    let output = fixture.path().join("copy.gz");
    let recovery = fixture.path().join("Recovery");
    fs::create_dir(&recovery).unwrap();
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700)).unwrap();
    let original = b"PairFinder log\n".repeat(1024);
    fs::write(&source, &original).unwrap();

    let mut command = Command::new(CLI);
    command
        .arg("preview-gzip")
        .arg(&source)
        .arg(&output)
        .arg("6");
    let review = response(command);
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);
    let argv = review["argv"].as_array().unwrap();
    assert_eq!(argv[..5], ["/usr/bin/gzip", "-n", "-c", "-6", "--"]);
    assert_eq!(argv.len(), 6);
    assert!(argv[5]
        .as_str()
        .unwrap()
        .ends_with(source.file_name().unwrap().to_str().unwrap()));
    assert_eq!(review["originalBytes"], original.len());
    assert!(review["compressedBytes"].as_u64().unwrap() < original.len() as u64);

    fs::write(&output, "occupied").unwrap();
    assert_eq!(run(&review)["status"], "blocked");
    assert_eq!(fs::read_to_string(&output).unwrap(), "occupied");
    fs::remove_file(&output).unwrap();

    let result = run(&review);
    assert_eq!(result["status"], "copied", "{result}");
    assert_eq!(
        fs::metadata(&output).unwrap().len(),
        review["compressedBytes"]
    );
    let restored = Command::new("/usr/bin/gzip")
        .arg("-dc")
        .arg(&output)
        .output()
        .unwrap();
    assert!(restored.status.success());
    assert_eq!(restored.stdout, original);
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 3);

    let mut undo = Command::new(RECOVERY);
    undo.arg("--undo-copy")
        .arg(result["undo"].as_str().unwrap())
        .arg(&recovery);
    assert_eq!(response(undo)["status"], "undone");
    assert!(!output.exists());
    assert_eq!(fs::read(&source).unwrap(), original);
}

#[test]
fn gzip_revalidates_the_reviewed_compression_level() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("data");
    let output = fixture.path().join("data.gz");
    let original = [0, 17, 255, 75];
    fs::write(&source, original).unwrap();

    let mut command = Command::new(CLI);
    command
        .arg("preview-gzip")
        .arg(&source)
        .arg(&output)
        .arg("9");
    let review = response(command);
    let mut edited: Value = serde_json::from_str(review["evidence"].as_str().unwrap()).unwrap();
    edited["gzip_level"] = Value::from(10);
    let denied = Command::new(CLI)
        .arg("apply")
        .arg(edited.to_string())
        .output()
        .unwrap();
    assert!(!denied.status.success());
    assert!(String::from_utf8_lossy(&denied.stderr).contains("between 1 and 9"));
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 1);
    assert_eq!(run(&review)["status"], "copied");
    assert_eq!(fs::read(&source).unwrap(), original);
}

#[test]
fn previews_saves_and_undoes_an_escaped_html_copy() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("-literal; 日本語.txt");
    let output = fixture.path().join("copy.html");
    let recovery = fixture.path().join("Recovery");
    fs::create_dir(&recovery).unwrap();
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700)).unwrap();
    let text = "<script>alert(1)</script> & goodbye\n";
    fs::write(&source, text).unwrap();

    let mut command = Command::new(CLI);
    command
        .arg("preview-html")
        .arg(&source)
        .arg(&output)
        .arg("19");
    let review = response(command);
    let argv = review["argv"].as_array().unwrap();
    assert_eq!(&argv[..3], ["/usr/bin/textutil", "-convert", "html"]);
    assert_eq!(argv[argv.len() - 2], "--");
    assert!(argv
        .last()
        .unwrap()
        .as_str()
        .unwrap()
        .ends_with("-literal; 日本語.txt"));
    let sample = review["sampleHtml"].as_str().unwrap();
    assert!(sample.starts_with("<!DOCTYPE html"));
    assert!(sample.trim_end().ends_with("</html>"));
    assert!(sample.contains("&lt;script&gt;alert(1)&lt;/script&gt; &amp; goodbye"));
    assert!(!sample.contains("<script>"));
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);

    let mut edited: Value = serde_json::from_str(review["evidence"].as_str().unwrap()).unwrap();
    edited["html_points"] = Value::from(49);
    let denied = Command::new(CLI)
        .arg("apply")
        .arg(edited.to_string())
        .output()
        .unwrap();
    assert!(!denied.status.success());
    assert!(String::from_utf8_lossy(&denied.stderr).contains("between 8 and 48"));
    assert!(!output.exists());

    let result = run(&review);
    assert_eq!(result["status"], "copied", "{result}");
    assert_eq!(fs::read_to_string(&output).unwrap(), sample);
    assert_eq!(fs::read_to_string(&source).unwrap(), text);
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 3);

    let mut undo = Command::new(RECOVERY);
    undo.arg("--undo-copy")
        .arg(result["undo"].as_str().unwrap())
        .arg(&recovery);
    assert_eq!(response(undo)["status"], "undone");
    assert!(!output.exists());
    assert_eq!(fs::read_to_string(&source).unwrap(), text);
}

#[test]
fn preview_shows_the_rtf_that_will_be_saved_for_short_text() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source.txt");
    let output = fixture.path().join("copy.rtf");
    let text = "\u{feff}First\r\nSecond\rThird\tEnd\n";
    fs::write(&source, text).unwrap();

    let review = preview(&source, &output);
    assert!(!output.exists());
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 1);
    let sample = review["sampleRtf"].as_str().expect("converted RTF preview");
    assert!(sample.starts_with("{\\rtf"));
    assert!(sample.contains("\\fs38"));

    assert_eq!(run(&review)["status"], "copied");
    assert_eq!(fs::read_to_string(&output).unwrap(), sample);
    assert_eq!(fs::read_to_string(&source).unwrap(), text);
}

#[test]
fn approves_literal_text_conversion_and_undoes_through_recovery() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("-name = 'with spaces'; 日本語.txt");
    let output = fixture.path().join("copy.rtf");
    let recovery = fixture.path().join("Recovery");
    fs::create_dir(&recovery).unwrap();
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(&source, "Hello local conversion\n日本語").unwrap();

    let review = preview(&source, &output);
    assert!(!output.exists());
    let argv = review["argv"].as_array().unwrap();
    assert_eq!(argv[0], "/usr/bin/textutil");
    assert!(argv
        .windows(2)
        .any(|args| args[0] == "-fontsize" && args[1] == "19"));
    assert!(argv
        .last()
        .unwrap()
        .as_str()
        .unwrap()
        .ends_with(source.file_name().unwrap().to_str().unwrap()));
    assert_eq!(review["sample"], "Hello local conversion\n日本語");
    assert!(!review["evidence"]
        .as_str()
        .unwrap()
        .contains("Hello local conversion"));

    let result = run(&review);
    assert_eq!(result["status"], "copied", "{result}");
    let converted = fs::read_to_string(&output).unwrap();
    assert!(converted.starts_with("{\\rtf"));
    assert!(converted.contains("\\fs38"));
    assert!(converted.contains("Hello local conversion"));
    assert_eq!(
        fs::read_to_string(&source).unwrap(),
        "Hello local conversion\n日本語"
    );
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 3);

    let mut undo = Command::new(RECOVERY);
    undo.arg("--undo-copy")
        .arg(result["undo"].as_str().unwrap())
        .arg(&recovery);
    assert_eq!(response(undo)["status"], "undone");
    assert!(!output.exists());
    assert_eq!(
        fs::read_to_string(&source).unwrap(),
        "Hello local conversion\n日本語"
    );
}

#[test]
fn rejects_argument_edits_and_destination_collisions() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source.txt");
    let output = fixture.path().join("copy.rtf");
    fs::write(&source, "source text").unwrap();

    let denied = Command::new(CLI)
        .arg("preview")
        .arg(&source)
        .arg(&output)
        .arg("-output")
        .output()
        .unwrap();
    assert!(!denied.status.success());
    assert!(String::from_utf8_lossy(&denied.stderr).contains("font size"));

    let approved = preview(&source, &output);
    let mut edited: Value = serde_json::from_str(approved["evidence"].as_str().unwrap()).unwrap();
    edited["points"] = Value::from(4);
    let denied = Command::new(CLI)
        .arg("apply")
        .arg(edited.to_string())
        .output()
        .unwrap();
    assert!(!denied.status.success());
    assert!(String::from_utf8_lossy(&denied.stderr).contains("between 8 and 48"));
    assert!(!output.exists());

    fs::write(&output, "other user's output").unwrap();
    let result = run(&approved);
    assert_eq!(result["status"], "blocked");
    assert!(result["message"]
        .as_str()
        .unwrap()
        .contains("already exists"));
    assert_eq!(fs::read_to_string(&output).unwrap(), "other user's output");
    assert_eq!(fs::read_to_string(&source).unwrap(), "source text");
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);
}

#[test]
fn closed_approval_session_cancels_without_publishing() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source.txt");
    let output = fixture.path().join("copy.rtf");
    fs::write(&source, "source text").unwrap();
    let approved = preview(&source, &output);
    let mut command = Command::new(CLI);
    command
        .arg("apply")
        .arg(approved["evidence"].as_str().unwrap())
        .stdin(Stdio::piped());
    assert_eq!(response(command)["status"], "cancelled");
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 1);
}

#[test]
fn changed_source_and_changed_output_are_refused() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source.txt");
    let output = fixture.path().join("copy.rtf");
    let recovery = fixture.path().join("Recovery");
    fs::create_dir(&recovery).unwrap();
    fs::set_permissions(&recovery, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(&source, "reviewed source text").unwrap();
    let old_review = preview(&source, &output);
    fs::write(&source, "new source text").unwrap();
    assert_eq!(run(&old_review)["status"], "blocked");
    assert!(!output.exists());

    let result = run(&preview(&source, &output));
    assert_eq!(result["status"], "copied", "{result}");
    fs::write(&output, "replacement output").unwrap();
    let mut undo = Command::new(RECOVERY);
    undo.arg("--undo-copy")
        .arg(result["undo"].as_str().unwrap())
        .arg(&recovery);
    assert_eq!(response(undo)["status"], "undo_blocked");
    assert_eq!(fs::read_to_string(&output).unwrap(), "replacement output");
}

#[test]
fn write_permission_is_required_for_preview_and_apply() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source.txt");
    let destination = fixture.path().join("destination");
    let output = destination.join("copy.rtf");
    fs::create_dir(&destination).unwrap();
    fs::write(&source, "source text").unwrap();
    let approved = preview(&source, &output);
    fs::set_permissions(&destination, fs::Permissions::from_mode(0o500)).unwrap();

    let denied = Command::new(CLI)
        .arg("preview")
        .arg(&source)
        .arg(&output)
        .arg("19")
        .output()
        .unwrap();
    assert!(!denied.status.success());
    assert_eq!(run(&approved)["status"], "blocked");
    assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);
    assert_eq!(fs::read_to_string(&source).unwrap(), "source text");
}

#[test]
fn rechecks_protected_destination_at_approval() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source.txt");
    let storage = fixture.path().join("Recovery");
    let output = storage.join("copy.rtf");
    fs::create_dir(&storage).unwrap();
    fs::write(&source, "source text").unwrap();

    let approved = preview(&source, &output);
    let result = run_protected(&approved, Some(&storage));
    assert_eq!(result["status"], "blocked");
    assert!(!output.exists());
    assert_eq!(fs::read_dir(&storage).unwrap().count(), 0);
    assert_eq!(fs::read_to_string(&source).unwrap(), "source text");
}
