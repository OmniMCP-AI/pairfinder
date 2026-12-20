#![cfg(unix)]

use serde_json::Value;
use std::{fs, process::Command};

fn review(folder: &std::path::Path) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-revisions"))
        .arg(folder)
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
fn suggests_a_draft_export_and_signed_sequence_from_metadata() {
    let fixture = tempfile::tempdir().unwrap();
    let files = [
        ("Client agreement signed.pdf", "private signed record"),
        ("Client agreement v10.docx", "private second draft"),
        ("Client agreement export.pdf", "private export"),
        ("Client agreement v2.docx", "private first draft"),
        ("Client agreement reference.pdf", "different file"),
    ];
    for (name, contents) in files {
        fs::write(fixture.path().join(name), contents).unwrap();
    }

    let report = review(fixture.path());
    let groups = report["groups"].as_array().unwrap();
    assert_eq!(groups.len(), 1);
    let group = &groups[0];
    assert_eq!(group["history"], "inferred");
    assert_eq!(group["keep_signed_and_editable"], true);
    let versions = group["versions"].as_array().unwrap();
    let names: Vec<_> = versions
        .iter()
        .map(|entry| entry["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        [
            "Client agreement v2.docx",
            "Client agreement v10.docx",
            "Client agreement export.pdf",
            "Client agreement signed.pdf",
        ]
    );
    assert_eq!(versions[1]["version"], 10);
    assert_eq!(versions[2]["role"], "pdf");
    assert_eq!(versions[3]["role"], "signed_candidate");
    assert!(!report.to_string().contains("private "));
    for (name, contents) in files {
        assert_eq!(
            fs::read_to_string(fixture.path().join(name)).unwrap(),
            contents
        );
    }
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), files.len());
}

#[test]
fn reports_unavailable_entries_and_distinguishes_lookalikes() {
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let outside_pdf = outside.path().join("Private.pdf");
    fs::write(&outside_pdf, "unselected content").unwrap();
    symlink(&outside_pdf, fixture.path().join("Budget-plan signed.pdf")).unwrap();
    fs::write(fixture.path().join("Budget-plan.docx"), "budget").unwrap();
    fs::write(fixture.path().join("Budget_plan.pdf"), "another budget").unwrap();
    fs::write(fixture.path().join("Budget plan 2025.pdf"), "separate year").unwrap();
    let nested = fixture.path().join("Subfolder");
    fs::create_dir(&nested).unwrap();
    fs::write(nested.join("Budget-plan draft.docx"), "out of scope").unwrap();

    let report = review(fixture.path());
    assert_eq!(report["skipped"], 1);
    let groups = report["groups"].as_array().unwrap();
    assert_eq!(groups.len(), 1);
    assert_eq!(groups[0]["history"], "inferred");
    assert_eq!(groups[0]["keep_signed_and_editable"], false);
    let versions = groups[0]["versions"].as_array().unwrap();
    assert_eq!(versions.len(), 2);
    assert_eq!(versions[0]["name"], "Budget-plan.docx");
    assert_eq!(versions[1]["name"], "Budget_plan.pdf");
}

#[test]
fn limits_work_even_when_most_entries_are_hidden() {
    let fixture = tempfile::tempdir().unwrap();
    for index in 0..1001 {
        fs::write(fixture.path().join(format!(".hidden-{index}")), "").unwrap();
    }
    let report = review(fixture.path());
    assert_eq!(report["entries_scanned"], 1000);
    assert_eq!(report["limited"], true);
    assert_eq!(report["groups"], serde_json::json!([]));
}
