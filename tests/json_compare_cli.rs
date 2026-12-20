#![cfg(unix)]

use serde_json::{json, Value};
use std::{fs, path::Path, process::Command};

fn compare(left: &Path, right: &Path) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-diff"))
        .arg("--json")
        .args([left, right])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn compares_fields_by_key_and_array_members_by_index() {
    let directory = tempfile::tempdir().unwrap();
    let left = directory.path().join("left.JSON");
    let right = directory.path().join("right.json");
    let original = br#"{"items":[1,2],"config":{"a/b":null,"":true},"name":"caf\u00e9"}"#;
    let reformatted =
        "{\n  \"name\": \"café\", \"config\": {\"\": true, \"a/b\": null}, \"items\": [1, 2]\n}";
    fs::write(&left, original).unwrap();
    fs::write(&right, reformatted).unwrap();
    assert_eq!(
        compare(&left, &right),
        json!({"status":"compared","rows":[]})
    );

    let edited =
        "{\"name\": \"café\", \"config\": {\"a/b\": false, \"new\": null}, \"items\": [2, 1]}";
    fs::write(&right, edited).unwrap();
    assert_eq!(
        compare(&left, &right),
        json!({
            "status":"compared",
            "rows":[
                {"path":"$[\"config\"][\"\"]","left":"true","right":null},
                {"path":"$[\"config\"][\"a/b\"]","left":"null","right":"false"},
                {"path":"$[\"config\"][\"new\"]","left":null,"right":"null"},
                {"path":"$[\"items\"][0]","left":"1","right":"2"},
                {"path":"$[\"items\"][1]","left":"2","right":"1"}
            ]
        })
    );
    assert_eq!(fs::read(&left).unwrap(), original);
    assert_eq!(fs::read(&right).unwrap(), edited.as_bytes());
}

#[test]
fn reports_ambiguous_and_malformed_inputs_by_side() {
    let directory = tempfile::tempdir().unwrap();
    let left = directory.path().join("left.json");
    let right = directory.path().join("right.json");
    fs::write(&left, br#"{"nested":{"a":1,"\u0061":2}}"#).unwrap();
    fs::write(&right, br#"{"bad":[true,]}"#).unwrap();

    let report = compare(&left, &right);
    assert_eq!(report["status"], "skipped");
    assert!(report.get("rows").is_none());
    assert_eq!(report["inputs"][0]["side"], "left");
    assert!(report["inputs"][0]["reason"]
        .as_str()
        .unwrap()
        .contains("Duplicate object key \"a\""));
    assert_eq!(report["inputs"][1]["side"], "right");
    assert!(report["inputs"][1]["reason"]
        .as_str()
        .unwrap()
        .contains("Invalid JSON"));
}

#[test]
fn keeps_exact_number_tokens_and_accepts_minified_json() {
    let directory = tempfile::tempdir().unwrap();
    let left = directory.path().join("left.json");
    let right = directory.path().join("right.json");
    let padding = "x".repeat(9_000);
    fs::write(
        &left,
        format!(r#"{{"count":900719925474099200000,"padding":"{padding}"}}"#),
    )
    .unwrap();
    fs::write(
        &right,
        format!(r#"{{"count":900719925474099200001,"padding":"{padding}"}}"#),
    )
    .unwrap();

    assert_eq!(
        compare(&left, &right),
        json!({
            "status":"compared",
            "rows":[{"path":"$[\"count\"]","left":"900719925474099200000","right":"900719925474099200001"}]
        })
    );
}

#[test]
fn reports_input_limits_and_unsupported_formats() {
    let directory = tempfile::tempdir().unwrap();
    let left = directory.path().join("left.json");
    let right = directory.path().join("right.yaml");
    fs::File::create(&left).unwrap().set_len(524_289).unwrap();
    fs::write(&right, "{}").unwrap();
    let report = compare(&left, &right);
    assert_eq!(report["status"], "skipped");
    assert!(report["inputs"][0]["reason"]
        .as_str()
        .unwrap()
        .contains("524288 bytes"));
    assert!(report["inputs"][1]["reason"]
        .as_str()
        .unwrap()
        .contains("Choose a .json file"));

    fs::write(&left, format!("{}0{}", "[".repeat(65), "]".repeat(65))).unwrap();
    let right = directory.path().join("right.json");
    fs::write(&right, "[]").unwrap();
    let report = compare(&left, &right);
    assert_eq!(report["status"], "skipped");
    assert!(report["inputs"][0]["reason"]
        .as_str()
        .unwrap()
        .contains("levels of nesting"));

    fs::write(&left, format!("[{}0]", "0,".repeat(500))).unwrap();
    let report = compare(&left, &right);
    assert_eq!(report["status"], "work_limit");
    assert!(report.get("rows").is_none());
}
