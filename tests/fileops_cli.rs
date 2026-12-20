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
