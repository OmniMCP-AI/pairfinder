#![cfg(unix)]

use serde_json::{json, Value};
use std::{fs, io::Write, path::Path, process::Command};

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

fn word_body(line: &str) -> Vec<u8> {
    let mut package = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let options = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    package.start_file("_rels/.rels", options).unwrap();
    write!(package, r#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>"#).unwrap();
    package.start_file("word/document.xml", options).unwrap();
    write!(package, r#"<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Client agreement</w:t></w:r></w:p><w:p><w:r><w:t>{line}</w:t></w:r></w:p></w:body></w:document>"#).unwrap();
    package.start_file("word/header1.xml", options).unwrap();
    write!(package, "private header").unwrap();
    package.finish().unwrap().into_inner()
}

fn compare_word(folder: &Path, selection: &Value) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_pairfinder-revisions"))
        .arg("--compare-word")
        .arg(folder)
        .arg(selection.to_string())
        .output()
        .unwrap()
}

fn reviewed_pair(folder: &Path) -> Value {
    let report = review(folder);
    let versions = &report["groups"][0]["versions"];
    json!({
        "root_identity": report["root_identity"],
        "left": versions[0],
        "right": versions[1],
    })
}

#[test]
fn compares_the_reviewed_word_body_text_without_changing_the_documents() {
    let fixture = tempfile::tempdir().unwrap();
    let first = fixture.path().join("Agreement v2.docx");
    let next = fixture.path().join("Agreement v3.DOCX");
    let old = word_body("Delivery in June");
    let new = word_body("Delivery in July");
    fs::write(&first, &old).unwrap();
    fs::write(&next, &new).unwrap();

    let output = compare_word(fixture.path(), &reviewed_pair(fixture.path()));
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let diff: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(diff["status"], "compared");
    assert_eq!(diff["identical"], false);
    assert_eq!(diff["rows"].as_array().unwrap().len(), 2);
    assert_eq!(diff["rows"][0]["kind"], "equal");
    assert_eq!(diff["rows"][1]["kind"], "replace");
    assert_eq!(diff["rows"][1]["left"]["text"], "Delivery in June");
    assert_eq!(diff["rows"][1]["right"]["text"], "Delivery in July");
    assert!(diff["left_issue"].as_str().unwrap().contains("omitted"));
    assert!(!diff.to_string().contains("private header"));
    assert_eq!(fs::read(first).unwrap(), old);
    assert_eq!(fs::read(next).unwrap(), new);
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);
}

#[test]
fn rejects_changed_revisions_links_and_changed_review_folders() {
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("Reviewed");
    let earlier = root.join("Agreement v1.docx");
    let later = root.join("Agreement v2.docx");
    fs::create_dir(&root).unwrap();
    fs::write(&earlier, word_body("Original draft")).unwrap();
    fs::write(&later, word_body("Reviewed draft")).unwrap();
    let selection = reviewed_pair(&root);

    let assert_right_skipped = |selection: &Value| {
        let output = compare_word(&root, selection);
        assert!(output.status.success());
        let diff: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(diff["status"], "skipped");
        assert_eq!(diff["inputs"].as_array().unwrap().len(), 1);
        assert_eq!(diff["inputs"][0]["side"], "right");
        assert!(diff.get("rows").is_none());
    };

    fs::write(&later, word_body("Edited after review")).unwrap();
    assert_right_skipped(&selection);
    let selection = reviewed_pair(&root);
    let outside = fixture.path().join("Moved.docx");
    fs::rename(&later, &outside).unwrap();
    fs::write(&later, fs::read(&outside).unwrap()).unwrap();
    assert_right_skipped(&selection);
    fs::remove_file(&later).unwrap();
    symlink(&outside, &later).unwrap();
    assert_right_skipped(&selection);
    let mut traversal = selection.clone();
    traversal["right"]["name"] = json!("../Moved.docx");
    assert_right_skipped(&traversal);

    let moved_root = fixture.path().join("Moved folder");
    fs::rename(&root, &moved_root).unwrap();
    symlink(&moved_root, &root).unwrap();
    assert!(!compare_word(&root, &selection).status.success());
    fs::remove_file(&root).unwrap();
    fs::create_dir(&root).unwrap();
    assert!(!compare_word(&root, &selection).status.success());
}
