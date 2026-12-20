use serde_json::{json, Value};
use std::{fs, process::Command};

#[test]
fn lists_a_directory_for_desktop_shells_as_json() {
    let fixture = tempfile::tempdir().unwrap();
    fs::create_dir(fixture.path().join("Inbox")).unwrap();
    fs::write(fixture.path().join("caf\u{e9} notes [1].txt"), "notes").unwrap();

    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-list"))
        .arg("--json")
        .arg(fixture.path())
        .output()
        .unwrap();
    assert!(output.status.success(), "{:?}", output);
    let entries: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        entries,
        json!([
            {"name": "Inbox", "kind": "directory"},
            {"name": "caf\u{e9} notes [1].txt", "kind": "file"}
        ])
    );
}
