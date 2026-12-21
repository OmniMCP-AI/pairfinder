#![cfg(unix)]

use serde_json::{json, Value};
use std::{fs, io::Write, path::Path, process::Command};

#[cfg(target_os = "macos")]
#[path = "support/pdf_fixture.rs"]
mod pdf_fixture;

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

fn word_review(folder: &Path, metadata: &Value) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_pairfinder-revisions"))
        .arg("--word-evidence")
        .arg(folder)
        .arg(json!({ "root_identity": metadata["root_identity"] }).to_string())
        .output()
        .unwrap()
}

#[cfg(target_os = "macos")]
fn body_review(folder: &Path, metadata: &Value) -> serde_json::Value {
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-revisions"))
        .arg("--body-evidence")
        .arg(folder)
        .arg(json!({ "root_identity": metadata["root_identity"] }).to_string())
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[cfg(target_os = "macos")]
#[test]
fn opt_in_pdf_body_evidence_links_a_renamed_signed_candidate_to_its_editable_source() {
    use pdf_fixture::pdf_fixture;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path();
    let editable = "Purchasing agreement v2.docx";
    let signed_candidate = "Warehouse contract signed.PDF";
    let body = [
        "Osprey Services will deliver monthly inventory reports.",
        "The procurement team accepts deliveries on Thursday.",
        "The agreement covers packaging, freight and inspection.",
    ];
    let word = word_body(&body.join(" "));
    let pdf = pdf_fixture(&["Client agreement", body[0], body[1], body[2]]);
    fs::write(root.join(editable), &word).unwrap();
    fs::write(root.join(signed_candidate), &pdf).unwrap();

    let metadata = review(root);
    assert_eq!(metadata["groups"], json!([]));
    assert!(metadata.get("pdf_content").is_none());
    let word_only = word_review(root, &metadata);
    assert!(word_only.status.success());
    let word_only: Value = serde_json::from_slice(&word_only.stdout).unwrap();
    assert_eq!(word_only["groups"], json!([]));
    assert!(word_only.get("pdf_content").is_none());

    let report = body_review(root, &metadata);
    assert_eq!(
        report["pdf_content"],
        json!({"analyzed": 1, "unavailable": 0, "over_limit": 0})
    );
    let groups = report["groups"].as_array().unwrap();
    assert_eq!(groups.len(), 1);
    let group = &groups[0];
    assert_eq!(group["different_filename_stems"], true);
    assert_eq!(group["history"], "inferred");
    assert_eq!(group["keep_signed_and_editable"], true);
    assert_eq!(group["versions"][0]["name"], editable);
    assert_eq!(group["versions"][1]["name"], signed_candidate);
    assert_eq!(group["versions"][1]["role"], "signed_candidate");
    assert!(group.get("word_evidence").is_none());
    assert_eq!(
        group["pdf_evidence"],
        json!([{
            "left": editable,
            "right": signed_candidate,
            "relationship": "similar",
            "shared_phrases": 21,
            "overlap_percent": 100,
        }])
    );
    assert!(!report.to_string().contains("Osprey Services"));
    assert_eq!(fs::read(root.join(editable)).unwrap(), word);
    assert_eq!(fs::read(root.join(signed_candidate)).unwrap(), pdf);
    assert_eq!(fs::read_dir(root).unwrap().count(), 2);
}

#[cfg(target_os = "macos")]
#[test]
fn pdf_body_review_flags_a_same_name_mismatch_and_counts_incomplete_pdf_text() {
    use pdf_fixture::pdf_fixture;
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("Reviewed");
    fs::create_dir(&root).unwrap();
    let body = [
        "Osprey Services will deliver monthly inventory reports.",
        "The procurement team accepts deliveries on Thursday.",
        "The agreement covers packaging, freight and inspection.",
    ];
    let unrelated = [
        "Astronomers discovered ancient stars beyond Orion.",
        "Their spectra suggest an unusually high amount of carbon.",
        "Next winter a different telescope will capture the cluster.",
    ];
    fs::write(root.join("Agreement.docx"), word_body(&body.join(" "))).unwrap();
    fs::write(root.join("Agreement export.pdf"), pdf_fixture(&unrelated)).unwrap();
    fs::write(
        root.join("Agreement signed.pdf"),
        pdf_fixture(&[body[0], body[1], body[2], ""]),
    )
    .unwrap();
    let outside = fixture.path().join("External export.pdf");
    fs::write(&outside, pdf_fixture(&body)).unwrap();
    symlink(&outside, root.join("Agreement v3.pdf")).unwrap();

    let report = body_review(&root, &review(&root));
    assert_eq!(report["skipped"], 1);
    assert_eq!(
        report["pdf_content"],
        json!({"analyzed": 1, "unavailable": 1, "over_limit": 0})
    );
    assert_eq!(report["groups"].as_array().unwrap().len(), 1);
    let group = &report["groups"][0];
    assert_eq!(group["different_filename_stems"], false);
    assert_eq!(group["versions"].as_array().unwrap().len(), 3);
    assert_eq!(
        group["pdf_evidence"],
        json!([{
            "left": "Agreement.docx",
            "right": "Agreement export.pdf",
            "relationship": "little_overlap",
            "shared_phrases": 0,
            "overlap_percent": 0,
        }])
    );
}

#[cfg(target_os = "macos")]
#[test]
fn bounds_opt_in_pdf_reads_separately_from_word_reads() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path();
    for index in 0..25 {
        fs::write(root.join(format!("Export {index:02}.pdf")), "invalid PDF").unwrap();
    }
    fs::write(
        root.join("Source.docx"),
        word_body("Osprey Services will deliver monthly inventory reports. The procurement team accepts deliveries on Thursday."),
    )
    .unwrap();
    let report = body_review(root, &review(root));
    assert_eq!(
        report["pdf_content"],
        json!({ "analyzed": 0, "unavailable": 24, "over_limit": 1 })
    );
    assert_eq!(
        report["word_content"],
        json!({ "analyzed": 1, "unavailable": 0, "over_limit": 0 })
    );
}

#[test]
fn opt_in_word_evidence_suggests_a_renamed_draft_and_explains_its_relationship() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path();
    let body = "Osprey Services will deliver monthly inventory reports for the northern warehouse. The procurement team accepts delivery on the first Thursday of each month. The agreement covers packaging, freight and inspection charges. The warehouse manager will sign the receiving record.";
    let before = word_body(body);
    let after = word_body(&body.replace("Thursday", "Friday"));
    fs::write(root.join("Purchasing agreement v1.docx"), &before).unwrap();
    fs::write(root.join("Warehouse contract v2.DOCX"), &after).unwrap();

    let metadata = review(root);
    assert_eq!(metadata["groups"], json!([]));
    assert!(metadata.get("word_content").is_none());
    let output = word_review(root, &metadata);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    let groups = report["groups"].as_array().unwrap();
    assert_eq!(groups.len(), 1);
    let group = &groups[0];
    assert_eq!(group["history"], "inferred");
    assert_eq!(group["different_filename_stems"], true);
    assert_eq!(group["versions"][0]["name"], "Purchasing agreement v1.docx");
    assert_eq!(group["versions"][1]["name"], "Warehouse contract v2.DOCX");
    let evidence = &group["word_evidence"][0];
    assert_eq!(evidence["relationship"], "similar");
    assert_eq!(evidence["shared_phrases"], 36);
    assert_eq!(evidence["overlap_percent"], 92);
    assert_eq!(report["word_content"]["analyzed"], 2);
    assert!(!report.to_string().contains("Osprey"));
    let pair = json!({
        "root_identity": report["root_identity"],
        "left": group["versions"][0],
        "right": group["versions"][1],
    });
    let diff = compare_word(root, &pair);
    assert!(diff.status.success());
    let diff: Value = serde_json::from_slice(&diff.stdout).unwrap();
    assert_eq!(diff["status"], "compared");
    assert_eq!(diff["rows"][1]["kind"], "replace");
    assert_eq!(
        fs::read(root.join("Purchasing agreement v1.docx")).unwrap(),
        before
    );
    assert_eq!(
        fs::read(root.join("Warehouse contract v2.DOCX")).unwrap(),
        after
    );
}

#[test]
fn reports_little_word_overlap_for_matching_stems_and_accounts_for_missing_evidence() {
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("Reviewed");
    fs::create_dir(&root).unwrap();
    let astronomy = word_body("Astronomers discovered a dense cluster of ancient stars beyond the constellation Orion. Their spectra suggest very little iron and an unusually high abundance of carbon.");
    let pastry = word_body("Chill the pastry dough overnight before adding softened butter and powdered sugar. Sprinkle the finished biscuits with cinnamon and serve alongside fresh figs from the garden.");
    fs::write(root.join("Notes v1.docx"), &astronomy).unwrap();
    fs::write(root.join("Notes v2.docx"), &pastry).unwrap();
    fs::write(root.join("Notes v3.docx"), "inaccessible package").unwrap();
    fs::write(root.join("Short.docx"), word_body("Short memo")).unwrap();
    fs::write(root.join(".Private.docx"), &astronomy).unwrap();
    let nested = root.join("Nested");
    fs::create_dir(&nested).unwrap();
    fs::write(nested.join("Nested files.docx"), &pastry).unwrap();
    let outside = fixture.path().join("Private.docx");
    fs::write(&outside, &pastry).unwrap();
    symlink(outside, root.join("Possible rename.docx")).unwrap();

    let metadata = review(&root);
    let output = word_review(&root, &metadata);
    assert!(output.status.success());
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["skipped"], 1);
    assert_eq!(
        report["word_content"],
        json!({ "analyzed": 2, "unavailable": 2, "over_limit": 0 })
    );
    let groups = report["groups"].as_array().unwrap();
    assert_eq!(groups.len(), 1);
    let group = &groups[0];
    assert_eq!(group["name_stem"], "notes");
    assert_eq!(group["history"], "inferred");
    assert_eq!(group["versions"].as_array().unwrap().len(), 3);
    assert_eq!(
        group["word_evidence"],
        json!([{
            "left": "Notes v1.docx",
            "right": "Notes v2.docx",
            "shared_phrases": 0,
            "overlap_percent": 0,
            "relationship": "little_overlap",
        }])
    );

    fs::rename(&root, fixture.path().join("Moved")).unwrap();
    fs::create_dir(&root).unwrap();
    assert!(!word_review(&root, &metadata).status.success());
}

#[test]
fn bounds_opt_in_word_reads() {
    let fixture = tempfile::tempdir().unwrap();
    for index in 0..49 {
        fs::write(
            fixture.path().join(format!("Document {index}.docx")),
            "invalid package",
        )
        .unwrap();
    }
    let output = word_review(fixture.path(), &review(fixture.path()));
    assert!(output.status.success());
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        report["word_content"],
        json!({ "analyzed": 0, "unavailable": 48, "over_limit": 1 })
    );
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
    write!(package, r#"<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><w:body><w:p><w:r><w:t>Client agreement</w:t></w:r></w:p><w:p><w:r><w:t>{line}</w:t></w:r></w:p><w:sectPr><w:headerReference w:type="default" r:id="rId2"/></w:sectPr></w:body></w:document>"#).unwrap();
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

#[cfg(target_os = "macos")]
#[test]
fn previews_text_changes_between_a_reviewed_word_draft_and_signed_pdf() {
    use pdf_fixture::pdf_fixture;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path();
    let draft = root.join("Agreement v2.docx");
    let signed = root.join("Agreement signed.PDF");
    let before = word_body("Delivery in June");
    let after = pdf_fixture(&["Client agreement", "Delivery in July"]);
    fs::write(&draft, &before).unwrap();
    fs::write(&signed, &after).unwrap();
    let selection = reviewed_pair(root);
    let compare = |selection: &Value| {
        let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-revisions"))
            .arg("--compare-reviewed-body")
            .arg(root)
            .arg(selection.to_string())
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };

    let diff = compare(&selection);
    assert_eq!(diff["status"], "compared");
    assert_eq!(diff["rows"][0]["kind"], "equal");
    assert_eq!(diff["rows"][1]["kind"], "replace");
    assert_eq!(diff["rows"][1]["left"]["text"], "Delivery in June");
    assert_eq!(diff["rows"][1]["right"]["text"], "Delivery in July");
    assert_eq!(fs::read(&draft).unwrap(), before);
    assert_eq!(fs::read(&signed).unwrap(), after);
    assert_eq!(fs::read_dir(root).unwrap().count(), 2);

    fs::write(&signed, pdf_fixture(&["Unreviewed replacement text"])).unwrap();
    let skipped = compare(&selection);
    assert_eq!(skipped["status"], "skipped");
    assert_eq!(
        skipped["inputs"],
        json!([{
            "side": "right",
            "reason": "The original changed or is unavailable. Review the folder again."
        }])
    );

    fs::write(&signed, pdf_fixture(&["Client agreement", ""])).unwrap();
    let partial = compare(&reviewed_pair(root));
    assert_eq!(partial["status"], "skipped");
    assert_eq!(partial["inputs"][0]["side"], "right");
    assert!(partial["inputs"][0]["reason"]
        .as_str()
        .unwrap()
        .contains("Some PDF pages could not be checked"));
    assert!(partial.get("rows").is_none());
}

fn compare_selected_word_files(left: &Path, right: &Path) -> Value {
    compare_selected_files("--compare-word-files", left, right)
}

fn compare_selected_files(mode: &str, left: &Path, right: &Path) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-revisions"))
        .arg(mode)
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
fn compares_only_the_selected_documents_in_different_folders() {
    let fixture = tempfile::tempdir().unwrap();
    let left = fixture.path().join("Left drafts");
    let right = fixture.path().join("Right Archive");
    fs::create_dir(&left).unwrap();
    fs::create_dir(&right).unwrap();
    let left_file = left.join("Café agreement.docx");
    let right_file = right.join("Handoff [3].DOCX");
    let original = word_body("Delivery in June");
    let changed = word_body("Delivery in July");
    fs::write(&left_file, &original).unwrap();
    fs::write(&right_file, &changed).unwrap();
    fs::write(right.join("Nearby.docx"), word_body("Unselected")).unwrap();

    let result = compare_selected_word_files(&left_file, &right_file);
    assert_eq!(result["status"], "compared");
    assert_eq!(result["identical"], false);
    assert_eq!(result["rows"][1]["left"]["text"], "Delivery in June");
    assert_eq!(result["rows"][1]["right"]["text"], "Delivery in July");
    assert!(result["right_issue"].as_str().unwrap().contains("omitted"));
    assert!(!result.to_string().contains("Unselected"));
    assert_eq!(fs::read(left_file).unwrap(), original);
    assert_eq!(fs::read(right_file).unwrap(), changed);
    assert_eq!(fs::read_dir(left).unwrap().count(), 1);
    assert_eq!(fs::read_dir(right).unwrap().count(), 2);
}

#[test]
fn selected_word_diff_reports_unavailable_links_and_invalid_documents_by_side() {
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let original = fixture.path().join("Original.docx");
    let link = fixture.path().join("Link.docx");
    let malformed = fixture.path().join("Unreadable.docx");
    fs::write(&original, word_body("Original body")).unwrap();
    fs::write(&malformed, "not a Word file").unwrap();
    symlink(&original, &link).unwrap();

    let result = compare_selected_word_files(&link, &malformed);
    assert_eq!(result["status"], "skipped");
    assert_eq!(result["inputs"].as_array().unwrap().len(), 2);
    assert_eq!(result["inputs"][0]["side"], "left");
    assert_eq!(result["inputs"][1]["side"], "right");
    assert!(result.get("rows").is_none());

    let result = compare_selected_word_files(&original, &fixture.path().join("Missing.docx"));
    assert_eq!(result["status"], "skipped");
    assert_eq!(result["inputs"].as_array().unwrap().len(), 1);
    assert_eq!(result["inputs"][0]["side"], "right");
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

fn odt_body(paragraphs: &str) -> Vec<u8> {
    let mut package = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let options = zip::write::SimpleFileOptions::default();
    package.start_file("mimetype", options).unwrap();
    package
        .write_all(b"application/vnd.oasis.opendocument.text")
        .unwrap();
    package.start_file("content.xml", options).unwrap();
    write!(package, r#"<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0"><office:body><office:text>{paragraphs}</office:text></office:body></office:document-content>"#).unwrap();
    package.finish().unwrap().into_inner()
}

#[test]
fn compares_selected_open_document_body_text_without_changing_the_originals() {
    let fixture = tempfile::tempdir().unwrap();
    let left = fixture.path().join("Left draft.odt");
    let right = fixture.path().join("Right draft.ODT");
    let original = odt_body("<text:h>Client agreement</text:h><text:p>Delivery in June</text:p>");
    let changed = odt_body(concat!(
        "<text:h>Client agreement</text:h><text:p>Delivery in July</text:p>",
        "<table:table><table:table-row><table:table-cell><text:p>Private table</text:p></table:table-cell></table:table-row></table:table>"
    ));
    fs::write(&left, &original).unwrap();
    fs::write(&right, &changed).unwrap();

    let result = compare_selected_files("--compare-document-files", &left, &right);
    assert_eq!(result["status"], "compared");
    assert_eq!(result["rows"][0]["kind"], "equal");
    assert_eq!(result["rows"][1]["left"]["text"], "Delivery in June");
    assert_eq!(result["rows"][1]["right"]["text"], "Delivery in July");
    assert!(result["left_issue"].is_null());
    assert!(result["right_issue"].as_str().unwrap().contains("omitted"));
    assert!(!result.to_string().contains("Private table"));
    assert_eq!(fs::read(left).unwrap(), original);
    assert_eq!(fs::read(right).unwrap(), changed);
    assert_eq!(fs::read_dir(fixture.path()).unwrap().count(), 2);
}

#[test]
fn compares_open_document_and_word_body_text_across_folders() {
    let fixture = tempfile::tempdir().unwrap();
    let archive = fixture.path().join("Archive");
    fs::create_dir(&archive).unwrap();
    let left = archive.join("Agreement.docx");
    let right = fixture.path().join("Agreement.odt");
    fs::write(&left, word_body("Delivery in June")).unwrap();
    fs::write(
        &right,
        odt_body("<text:h>Client agreement</text:h><text:p>Delivery in June</text:p>"),
    )
    .unwrap();

    let result = compare_selected_files("--compare-document-files", &left, &right);
    assert_eq!(result["status"], "compared");
    assert_eq!(result["identical"], true);
    assert!(result["left_issue"].as_str().unwrap().contains("omitted"));
    assert!(result["right_issue"].is_null());

    let word_only = compare_selected_word_files(&left, &right);
    assert_eq!(word_only["status"], "skipped");
    assert_eq!(word_only["inputs"][0]["side"], "right");
}

#[test]
fn selected_document_diff_reports_links_and_oversized_packages_by_side() {
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let original = fixture.path().join("Original.odt");
    let link = fixture.path().join("Link.odt");
    let oversized = fixture.path().join("Oversized.odt");
    fs::write(&original, odt_body("<text:p>Original body</text:p>")).unwrap();
    symlink(&original, &link).unwrap();
    fs::File::create(&oversized)
        .unwrap()
        .set_len(4 * 1024 * 1024 + 1)
        .unwrap();

    let result = compare_selected_files("--compare-document-files", &link, &oversized);
    assert_eq!(result["status"], "skipped");
    assert_eq!(result["inputs"].as_array().unwrap().len(), 2);
    assert_eq!(result["inputs"][0]["side"], "left");
    assert_eq!(result["inputs"][1]["side"], "right");
    assert!(result["inputs"][1]["reason"]
        .as_str()
        .unwrap()
        .contains("4194304-byte limit"));
    assert!(result.get("rows").is_none());
}
