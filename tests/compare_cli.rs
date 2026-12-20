#![cfg(unix)]

use serde_json::Value;
use std::fs;
use std::process::Command;

#[test]
fn reports_nested_differences_and_keeps_an_unavailable_side_explicit() -> std::io::Result<()> {
    let fixture = tempfile::tempdir()?;
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    fs::create_dir_all(left.join("nested"))?;
    fs::create_dir_all(right.join("nested"))?;
    fs::write(left.join("nested/left.txt"), "left")?;
    let compare = |right_path: &std::path::Path| {
        let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-compare"))
            .arg(&left)
            .arg(right_path)
            .arg("--recursive")
            .output()?;
        assert!(output.status.success(), "{:?}", output.stderr);
        serde_json::from_slice::<Value>(&output.stdout).map_err(std::io::Error::other)
    };
    let result = compare(&right)?;
    assert_eq!(result["complete"], true);
    assert!(result["entries"]
        .as_array()
        .unwrap()
        .iter()
        .any(|entry| { entry["path"] == "nested/left.txt" && entry["status"] == "Only on left" }));
    let partial = compare(&right.join("absent"))?;
    assert_eq!(partial["complete"], false);
    assert_eq!(partial["errors"][0]["side"], "Right");
    assert!(partial["entries"]
        .as_array()
        .unwrap()
        .iter()
        .all(|entry| entry["status"] != "Only on left"));
    Ok(())
}
