#![cfg(unix)]

use serde_json::Value;
use std::{fs, path::Path, process::Command};

fn compare(left: &Path, right: &Path) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-diff"))
        .arg("--csv")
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
fn compares_csv_cell_values_and_preserves_the_selected_originals() {
    let fixture = tempfile::tempdir().unwrap();
    let left = fixture.path().join("Before café.csv");
    let right = fixture.path().join("After [1].CSV");
    let original = "Name,Notes\r\n\"Acme\",\"one, two\r\nmore \"\"text\"\"\"\r\nDexter,\r\n";
    let updated = "\u{feff}Name,Notes\nAcme,\"one, two\nmore \"\"text\"\"\"\nDexter\nNew,=1+2\n";
    fs::write(&left, original).unwrap();
    fs::write(&right, updated).unwrap();
    let result = compare(&left, &right);
    assert_eq!(result["status"], "compared");
    let rows = result["rows"].as_array().unwrap();
    assert_eq!(rows.len(), 3);
    assert_eq!(rows[0]["path"], "Record 3, column 2");
    assert_eq!(rows[0]["left"], "\"\"");
    assert!(rows[0]["right"].is_null());
    assert_eq!(rows[2]["right"], "\"=1+2\"");
    assert_eq!(fs::read_to_string(left).unwrap(), original);
    assert_eq!(fs::read_to_string(right).unwrap(), updated);
}

#[test]
fn reports_invalid_inputs_on_the_affected_side_without_a_partial_report() {
    let fixture = tempfile::tempdir().unwrap();
    let left = fixture.path().join("left.csv");
    let right = fixture.path().join("right.csv");
    fs::write(&left, "Name,Notes\n").unwrap();
    fs::write(&right, "Name,\"bad\n").unwrap();
    let result = compare(&left, &right);
    assert_eq!(result["status"], "skipped");
    let inputs = result["inputs"].as_array().unwrap();
    assert_eq!(inputs.len(), 1);
    assert_eq!(inputs[0]["side"], "right");
    assert!(inputs[0]["reason"].as_str().unwrap().contains("quoted"));
    assert!(result.get("rows").is_none());
}

#[test]
fn refuses_a_silently_truncated_table_or_oversized_change_report() {
    let fixture = tempfile::tempdir().unwrap();
    let left = fixture.path().join("left.csv");
    let right = fixture.path().join("right.csv");
    fs::write(&left, "Before\n".repeat(501)).unwrap();
    fs::write(&right, "After\n".repeat(501)).unwrap();
    assert_eq!(compare(&left, &right)["status"], "work_limit");
    let truncated = "Value\n".repeat(4001);
    fs::write(&left, &truncated).unwrap();
    fs::write(&right, &truncated).unwrap();
    let result = compare(&left, &right);
    assert_eq!(result["status"], "skipped");
    let inputs = result["inputs"].as_array().unwrap();
    assert_eq!(inputs.len(), 2);
    assert!(inputs[0]["reason"].as_str().unwrap().contains("4,000"));
}
