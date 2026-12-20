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
