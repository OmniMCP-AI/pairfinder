#![cfg(unix)]

use serde_json::Value;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Child, ChildStdout, Command, Output, Stdio};

#[cfg(target_os = "macos")]
#[path = "support/pdf_fixture.rs"]
mod pdf_fixture;
#[cfg(target_os = "macos")]
use pdf_fixture::pdf_fixture;

const CLI: &str = env!("CARGO_BIN_EXE_pairfinder-query");

fn query(action: &str, root: &Path, arguments: &[&str]) -> Output {
    let mut command = Command::new(CLI);
    command.arg(action).arg(root);
    if action == "answer" {
        let [scope, question] = arguments else {
            panic!("Answer requires a scope and a question");
        };
        let mut child = command
            .arg(scope)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(question.as_bytes())
            .unwrap();
        child.wait_with_output().unwrap()
    } else {
        command.args(arguments).output().unwrap()
    }
}

fn json(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

struct TextSession {
    child: Child,
    output: BufReader<ChildStdout>,
}

impl TextSession {
    fn start(root: &Path, scope: &str) -> Self {
        let mut child = Command::new(CLI)
            .arg("session")
            .arg(root)
            .arg(scope)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let output = BufReader::new(child.stdout.take().unwrap());
        Self { child, output }
    }

    fn request(&mut self, command: Value) -> Value {
        let input = self.child.stdin.as_mut().unwrap();
        writeln!(input, "{command}").unwrap();
        let mut response = String::new();
        assert!(self.output.read_line(&mut response).unwrap() > 0);
        serde_json::from_str(&response).unwrap()
    }
}

impl Drop for TextSession {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[test]
fn csv_evidence_reopens_the_exact_record_and_revision_within_the_grant() {
    use serde_json::json;
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("authorized");
    fs::create_dir(&root).unwrap();
    let csv = root.join("schedule.CSV");
    let original = concat!(
        "\u{feff}Project,Launch date,Notes\r\n",
        "Orion,12 June,Pending\r\n",
        "\r\n",
        "\"Horizon, North\",19 June,\"The \"\"green\"\" room\r\n",
        "after rehearsal\"\r\n",
        "Asteria,30 June,=TODAY()",
    );
    fs::write(&csv, original).unwrap();
    let grant = json(query("scope", &root, &[]));
    let mut session = TextSession::start(&root, grant.as_str().unwrap());
    let question = json!({"question": "What is the Horizon launch date?"});

    let response = session.request(question.clone());
    let answer = &response["result"];
    assert_eq!(answer["sufficient"], true);
    assert_eq!(answer["read"], 1);
    assert_eq!(answer["partial"], 0);
    let citation = &answer["citations"][0];
    assert_eq!(citation["path"], json!(b"schedule.CSV"));
    assert_eq!(citation["line"], 4);
    assert_eq!(citation["csv"], json!({"row": 3, "end_line": 5}));
    assert_eq!(
        citation["text"],
        "\"Horizon, North\",19 June,\"The \"\"green\"\" room\nafter rehearsal\""
    );
    let open = json!({"citation": citation});
    let passage = session.request(open.clone());
    assert_eq!(passage["result"]["first_line"], 2);
    assert_eq!(passage["result"]["csv"], citation["csv"]);
    assert_eq!(passage["result"]["csv_header"], "Project,Launch date,Notes");
    assert_eq!(
        passage["result"]["lines"],
        json!([
            "Orion,12 June,Pending",
            "",
            "\"Horizon, North\",19 June,\"The \"\"green\"\" room",
            "after rehearsal\"",
            "Asteria,30 June,=TODAY()"
        ])
    );
    let mut mid_record = citation.clone();
    mid_record["line"] = json!(5);
    assert!(session.request(json!({"citation": mid_record}))["error"].is_string());
    assert_eq!(fs::read_to_string(&csv).unwrap(), original);

    fs::write(&csv, original.replace("Orion", "Lyrae")).unwrap();
    assert!(session.request(open)["error"].is_string());
    let current = session.request(question.clone());
    let current_citation = &current["result"]["citations"][0];
    assert_ne!(current_citation["revision"], citation["revision"]);

    let outside = fixture.path().join("revoked.csv");
    fs::rename(&csv, &outside).unwrap();
    symlink(&outside, &csv).unwrap();
    assert_eq!(session.request(question)["result"]["citations"], json!([]));
    assert!(session.request(json!({"citation": current_citation}))["error"].is_string());
}

#[test]
fn csv_evidence_reports_omissions_and_unreadable_sources() {
    let root = tempfile::tempdir().unwrap();
    let csv = format!(
        "Project,Launch date\nHorizon,19 June,Pending\n{}\"omitted record without a closing quote",
        "Orion,12 June\n".repeat(3998),
    );
    fs::write(root.path().join("schedule.csv"), csv).unwrap();
    fs::write(root.path().join("invalid.csv"), "Heading\n\"value\" text").unwrap();
    fs::write(root.path().join("encoding.csv"), b"Heading\n\xff").unwrap();
    fs::write(
        root.path().join("oversized.csv"),
        vec![b'a'; 512 * 1024 + 1],
    )
    .unwrap();
    fs::write(root.path().join("long-row.csv"), "x".repeat(4097)).unwrap();
    let grant = json(query("scope", root.path(), &[]));
    let answer = json(query(
        "answer",
        root.path(),
        &[grant.as_str().unwrap(), "What is Horizon's launch date?"],
    ));
    assert_eq!(answer["read"], 1);
    assert_eq!(answer["partial"], 1);
    assert_eq!(answer["unreadable"], 4);
    assert_eq!(answer["skipped"], 0);
    assert_eq!(answer["sufficient"], false);
    assert_eq!(answer["citations"][0]["text"], "Horizon,19 June,Pending");
    let issues = answer["issues"].as_array().unwrap();
    for (path, expected) in [
        (&b"schedule.csv"[..], "were omitted"),
        (b"schedule.csv", "read without column headings"),
        (b"invalid.csv", "quoting at line 2"),
        (b"encoding.csv", "Expected UTF-8 CSV"),
        (b"oversized.csv", "byte limit"),
        (b"long-row.csv", "byte record limit"),
    ] {
        let path = serde_json::to_value(path).unwrap();
        let issue = issues.iter().find(|issue| issue["path"] == path).unwrap();
        assert!(issue["reason"].as_str().unwrap().contains(expected));
    }
}

fn docx_fixture(body: &str) -> Vec<u8> {
    docx_fixture_with_parts(body, &[])
}

fn docx_fixture_with_parts(body: &str, parts: &[(&str, &str)]) -> Vec<u8> {
    docx_fixture_with_main_part(body, "word/document.xml", parts)
}

fn docx_fixture_with_main_part(body: &str, main: &str, parts: &[(&str, &str)]) -> Vec<u8> {
    let mut package = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let options = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    package.start_file("[Content_Types].xml", options).unwrap();
    write!(package, r#"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/{main}" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>"#).unwrap();
    package.start_file("_rels/.rels", options).unwrap();
    write!(package, r#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="{main}"/></Relationships>"#).unwrap();
    package.start_file("word/document.xml", options).unwrap();
    write!(package, r#"<doc:document xmlns:doc="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><doc:body>{body}</doc:body></doc:document>"#).unwrap();
    for (name, content) in parts {
        package.start_file(*name, options).unwrap();
        package.write_all(content.as_bytes()).unwrap();
    }
    package.finish().unwrap().into_inner()
}

#[test]
fn word_evidence_uses_only_the_internal_main_document() {
    let root = tempfile::tempdir().unwrap();
    let unreferenced = "<doc:p><doc:r><doc:t>Launch date: 12 June</doc:t></doc:r></doc:p>";
    let actual = "<doc:document xmlns:doc=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><doc:body><doc:p><doc:r><doc:t>Launch date: 19 June</doc:t></doc:r></doc:p></doc:body></doc:document>";
    fs::write(
        root.path().join("schedule.docx"),
        docx_fixture_with_main_part(
            unreferenced,
            "word/actual.xml",
            &[("word/actual.xml", actual)],
        ),
    )
    .unwrap();
    let grant = json(query("scope", root.path(), &[]));
    let answer = json(query(
        "answer",
        root.path(),
        &[grant.as_str().unwrap(), "What is the launch date?"],
    ));
    assert_eq!(answer["citations"][0]["text"], "Launch date: 19 June");
    assert_eq!(answer["unreadable"], 0);
}

#[test]
fn word_evidence_reopens_the_same_body_lines_under_the_current_grant() {
    use serde_json::json;
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("authorized");
    fs::create_dir(&root).unwrap();
    let report = root.join("schedule.DOCX");
    let body = concat!(
        "<doc:p><doc:r><doc:t>Project: Horizon</doc:t></doc:r></doc:p>",
        "<doc:tbl><doc:tr><doc:tc><doc:p>",
        "<doc:r><doc:t xml:space=\"preserve\">Launch date: </doc:t></doc:r>",
        "<doc:r><doc:t>12 June &amp; 19 June</doc:t></doc:r>",
        "</doc:p></doc:tc></doc:tr></doc:tbl>",
        "<doc:p><doc:r><doc:t>Confirm with release team.</doc:t></doc:r></doc:p>",
    );
    let original = docx_fixture(body);
    fs::write(&report, &original).unwrap();
    let grant = json(query("scope", &root, &[]));
    let mut session = TextSession::start(&root, grant.as_str().unwrap());
    let question = json!({"question": "What is the launch date?"});

    let response = session.request(question.clone());
    let answer = &response["result"];
    assert_eq!(answer["sufficient"], true);
    assert_eq!(answer["read"], 1);
    assert_eq!(answer["partial"], 0);
    let citation = &answer["citations"][0];
    assert_eq!(citation["path"], json!(b"schedule.DOCX"));
    assert!(citation.get("page").is_none());
    assert_eq!(citation["line"], 2);
    assert_eq!(citation["text"], "Launch date: 12 June & 19 June");
    let open = json!({"citation": citation});
    let passage = session.request(open.clone());
    assert!(passage["result"].get("page").is_none());
    assert_eq!(
        passage["result"]["lines"],
        json!([
            "Project: Horizon",
            "Launch date: 12 June & 19 June",
            "Confirm with release team."
        ])
    );
    assert_eq!(fs::read(&report).unwrap(), original);

    fs::write(&report, docx_fixture(&body.replace("Horizon", "Asteria"))).unwrap();
    assert!(session.request(open)["error"].is_string());
    let current = session.request(question.clone());
    let current_citation = &current["result"]["citations"][0];
    assert_ne!(current_citation["revision"], citation["revision"]);

    let outside = fixture.path().join("revoked.docx");
    fs::rename(&report, &outside).unwrap();
    symlink(&outside, &report).unwrap();
    assert_eq!(session.request(question)["result"]["citations"], json!([]));
    assert!(session.request(json!({"citation": current_citation}))["error"].is_string());
}

#[test]
fn word_evidence_discloses_omitted_and_unreadable_content() {
    let root = tempfile::tempdir().unwrap();
    let body = "<doc:p><doc:r><doc:t>Launch date: 12 June</doc:t></doc:r></doc:p>";
    let header = "<doc:hdr xmlns:doc=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><doc:p><doc:r><doc:t>Renewal date: 17 October</doc:t></doc:r></doc:p></doc:hdr>";
    fs::write(
        root.path().join("schedule.docx"),
        docx_fixture_with_parts(body, &[("word/header1.xml", header)]),
    )
    .unwrap();
    fs::write(root.path().join("broken.docx"), b"Broken package").unwrap();
    fs::write(
        root.path().join("oversized.docx"),
        docx_fixture(&format!("{body}{}", " ".repeat(1024 * 1024))),
    )
    .unwrap();

    let grant = json(query("scope", root.path(), &[]));
    let ask = |question| {
        json(query(
            "answer",
            root.path(),
            &[grant.as_str().unwrap(), question],
        ))
    };
    let answer = ask("What is the launch date?");
    assert_eq!(answer["citations"][0]["text"], "Launch date: 12 June");
    assert_eq!(answer["read"], 1);
    assert_eq!(answer["partial"], 1);
    assert_eq!(answer["unreadable"], 2);
    assert_eq!(answer["skipped"], 0);
    let issues = answer["issues"].as_array().unwrap();
    for (path, reason) in [
        (&b"schedule.docx"[..], "omitted"),
        (b"broken.docx", "Could not open Word document package"),
        (b"oversized.docx", "extraction limit"),
    ] {
        let path = serde_json::to_value(path).unwrap();
        let issue = issues.iter().find(|issue| issue["path"] == path).unwrap();
        assert!(issue["reason"].as_str().unwrap().contains(reason));
    }
    assert_eq!(ask("What is the renewal date?")["sufficient"], false);
}

fn odt_fixture(body: &str, parts: &[(&str, &str)]) -> Vec<u8> {
    let mut package = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let stored =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let compressed = stored.compression_method(zip::CompressionMethod::Deflated);
    package.start_file("mimetype", stored).unwrap();
    package
        .write_all(b"application/vnd.oasis.opendocument.text")
        .unwrap();
    package
        .start_file("META-INF/manifest.xml", compressed)
        .unwrap();
    package.write_all(br#"<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.3"><manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.text" manifest:version="1.3"/><manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>"#).unwrap();
    for (name, _) in parts {
        write!(
            package,
            r#"<manifest:file-entry manifest:full-path="{name}" manifest:media-type="text/xml"/>"#
        )
        .unwrap();
    }
    package.write_all(b"</manifest:manifest>").unwrap();
    package.start_file("content.xml", compressed).unwrap();
    write!(package, r#"<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:d="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:xlink="http://www.w3.org/1999/xlink" office:version="1.3"><office:body><office:text>{body}</office:text></office:body></office:document-content>"#).unwrap();
    for (name, text) in parts {
        package.start_file(*name, compressed).unwrap();
        package.write_all(text.as_bytes()).unwrap();
    }
    package.finish().unwrap().into_inner()
}

#[test]
fn opendocument_evidence_reopens_body_lines_under_the_current_grant() {
    use serde_json::json;
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("authorized");
    fs::create_dir(&root).unwrap();
    let report = root.join("schedule.ODT");
    let body = concat!(
        "<d:h d:outline-level=\"1\">Project: Horizon</d:h>",
        "<d:list><d:list-item><d:p>Launch   <d:span>date:</d:span>",
        "<d:s d:c=\"2\"/>12 June &amp; 19 June",
        "<d:line-break/>Bring a copy.</d:p></d:list-item></d:list>",
        "<d:p><d:a xlink:href=\"https://example.invalid/schedule\">Confirm</d:a>",
        "<d:tab/>with release team.</d:p>",
    );
    let original = odt_fixture(body, &[]);
    fs::write(&report, &original).unwrap();
    let grant = json(query("scope", &root, &[]));
    let mut session = TextSession::start(&root, grant.as_str().unwrap());
    let question = json!({"question": "What is the launch date?"});

    let response = session.request(question.clone());
    let answer = &response["result"];
    assert_eq!(answer["sufficient"], true);
    assert_eq!(answer["read"], 1);
    assert_eq!(answer["partial"], 0);
    let citation = &answer["citations"][0];
    assert_eq!(citation["path"], json!(b"schedule.ODT"));
    assert!(citation.get("page").is_none());
    assert_eq!(citation["line"], 2);
    assert_eq!(citation["text"], "Launch date:  12 June & 19 June");
    let open = json!({"citation": citation});
    let passage = session.request(open.clone());
    assert_eq!(passage["result"]["first_line"], 1);
    assert_eq!(
        passage["result"]["lines"],
        json!([
            "Project: Horizon",
            "Launch date:  12 June & 19 June",
            "Bring a copy.",
            "Confirm\twith release team."
        ])
    );
    assert_eq!(fs::read(&report).unwrap(), original);

    fs::write(
        &report,
        odt_fixture(&body.replace("Horizon", "Asteria"), &[]),
    )
    .unwrap();
    assert!(session.request(open)["error"].is_string());
    let current = session.request(question.clone());
    let current_citation = &current["result"]["citations"][0];
    assert_ne!(current_citation["revision"], citation["revision"]);

    let outside = fixture.path().join("revoked.odt");
    fs::rename(&report, &outside).unwrap();
    symlink(&outside, &report).unwrap();
    let revoked = session.request(question);
    assert_eq!(revoked["result"]["citations"], json!([]));
    assert_eq!(revoked["result"]["sufficient"], false);
    assert!(session.request(json!({"citation": current_citation}))["error"].is_string());
}

#[test]
fn opendocument_evidence_discloses_omitted_and_unreadable_content() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("authorized");
    fs::create_dir(&root).unwrap();
    fs::write(
        fixture.path().join("outside.odt"),
        odt_fixture("<d:p>Renewal date: 31 October</d:p>", &[]),
    )
    .unwrap();
    let body = "<d:p>Launch date: 12 June</d:p>";
    let styles = concat!(
        r#"<office:document-styles xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" xmlns:d="urn:oasis:names:tc:opendocument:xmlns:text:1.0" office:version="1.3">"#,
        r#"<office:master-styles><style:master-page style:name="Default" style:page-layout-name="Layout">"#,
        "<style:header><d:p>Renewal date: 17 October</d:p></style:header>",
        "</style:master-page></office:master-styles></office:document-styles>",
    );
    fs::write(
        root.join("header.odt"),
        odt_fixture(body, &[("styles.xml", styles)]),
    )
    .unwrap();
    fs::write(
        root.join("omissions.odt"),
        odt_fixture(
            concat!(
                "<d:p>Launch date: 19 June</d:p>",
                r#"<d:section d:display="none"><d:p>Renewal date: 12 October</d:p></d:section>"#,
                r#"<d:section d:name="External"><d:section-source xlink:href="../outside.odt"/>"#,
                "<d:p>Renewal date: 21 October</d:p></d:section>",
                r#"<d:p>Renewal<d:s d:c="1000000000"/>date: 28 October</d:p>"#,
            ),
            &[],
        ),
    )
    .unwrap();
    fs::write(root.join("broken.odt"), b"Broken package").unwrap();
    fs::write(
        root.join("oversized.odt"),
        odt_fixture(&format!("{body}{}", " ".repeat(1024 * 1024)), &[]),
    )
    .unwrap();

    let grant = json(query("scope", &root, &[]));
    let ask = |question| json(query("answer", &root, &[grant.as_str().unwrap(), question]));
    let answer = ask("What is the launch date?");
    assert_eq!(answer["read"], 2);
    assert_eq!(answer["partial"], 2);
    assert_eq!(answer["unreadable"], 2);
    assert_eq!(answer["skipped"], 0);
    assert_eq!(answer["conflicts"][0]["field"], "launch date");
    let issues = answer["issues"].as_array().unwrap();
    for (path, reason) in [
        (&b"header.odt"[..], "omitted"),
        (b"omissions.odt", "omitted"),
        (b"broken.odt", "Could not open OpenDocument Text package"),
        (b"oversized.odt", "extraction limit"),
    ] {
        let path = serde_json::to_value(path).unwrap();
        let issue = issues.iter().find(|issue| issue["path"] == path).unwrap();
        assert!(issue["reason"].as_str().unwrap().contains(reason));
    }
    let ask_renewal = ask("What is the renewal date?");
    assert_eq!(ask_renewal["sufficient"], false);
    assert!(ask_renewal["citations"]
        .as_array()
        .unwrap()
        .iter()
        .all(|citation| !citation["text"].as_str().unwrap().contains("October")));
}

#[cfg(target_os = "macos")]
#[test]
fn pdf_evidence_reopens_the_exact_page_and_revision_within_the_grant() {
    use serde_json::json;
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("authorized");
    fs::create_dir(&root).unwrap();
    let report = root.join("report.PDF");
    let original = pdf_fixture(&["Project: Horizon", "", "Launch date: 12 June"]);
    fs::write(&report, &original).unwrap();
    let grant = json(query("scope", &root, &[]));
    let mut session = TextSession::start(&root, grant.as_str().unwrap());
    let question = json!({"question": "What is the launch date?"});

    let answer = session.request(question.clone());
    let answer = &answer["result"];
    assert_eq!(answer["sufficient"], true);
    assert_eq!(answer["read"], 1);
    assert_eq!(answer["partial"], 1);
    assert_eq!(answer["unreadable"], 0);
    assert!(answer["issues"][0]["reason"]
        .as_str()
        .unwrap()
        .contains("1 page"));
    let citation = &answer["citations"][0];
    assert_eq!(citation["path"], json!(b"report.PDF"));
    assert_eq!(citation["page"], 3);
    assert_eq!(citation["line"], 1);
    assert_eq!(citation["text"], "Launch date: 12 June");
    let open = json!({"citation": citation});
    let passage = session.request(open.clone());
    assert_eq!(passage["result"]["page"], 3);
    assert_eq!(passage["result"]["lines"], json!(["Launch date: 12 June"]));
    assert_eq!(fs::read(&report).unwrap(), original);

    fs::write(
        &report,
        pdf_fixture(&["Project: Asteria", "", "Launch date: 12 June"]),
    )
    .unwrap();
    assert!(session.request(open.clone())["error"].is_string());
    let refreshed = session.request(question.clone());
    let refreshed_citation = &refreshed["result"]["citations"][0];
    assert_ne!(refreshed_citation["revision"], citation["revision"]);
    let reopened = json!({"citation": refreshed_citation});

    let outside = fixture.path().join("revoked.pdf");
    fs::rename(&report, &outside).unwrap();
    symlink(&outside, &report).unwrap();
    let revoked = session.request(question);
    assert_eq!(revoked["result"]["citations"], json!([]));
    assert_eq!(revoked["result"]["sufficient"], false);
    assert!(session.request(reopened)["error"].is_string());
}

#[cfg(target_os = "macos")]
#[test]
fn scanned_pdf_evidence_is_opt_in_and_reopens_the_recognized_page_within_the_grant() {
    use serde_json::json;
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("authorized");
    fs::create_dir(&root).unwrap();
    let report = root.join("report.pdf");
    // This fixture has embedded text, a raster image of text, and a blank page.
    let original = include_bytes!("fixtures/scanned-evidence.pdf");
    fs::write(&report, original).unwrap();
    let grant = json(query("scope", &root, &[]));
    let mut session = TextSession::start(&root, grant.as_str().unwrap());
    let question = json!({"question": "What is the launch date?"});
    let opt_in = json!({"question": "What is the launch date?", "recognize_scans": true});

    let default = session.request(question.clone());
    assert_eq!(default["result"]["citations"], json!([]));
    assert!(default["result"]["issues"][0]["reason"]
        .as_str()
        .unwrap()
        .contains("OCR"));

    let answer = session.request(opt_in.clone());
    let result = &answer["result"];
    assert_eq!(result["sufficient"], true);
    assert_eq!(result["partial"], 1);
    assert!(result["issues"][0]["reason"]
        .as_str()
        .unwrap()
        .contains("1 page"));
    let citation = &result["citations"][0];
    assert_eq!(citation["path"], json!(b"report.pdf"));
    assert_eq!(citation["page"], 2);
    assert_eq!(citation["line"], 1);
    assert_eq!(citation["text"], "Launch date: 12 June");
    assert_eq!(citation["ocr"], true);
    let open = json!({"citation": citation});
    let passage = session.request(open.clone());
    assert_eq!(passage["result"]["page"], 2);
    assert_eq!(passage["result"]["lines"], json!(["Launch date: 12 June"]));
    assert_eq!(fs::read(&report).unwrap(), original);

    assert_eq!(session.request(question)["result"]["citations"], json!([]));
    assert!(session.request(open.clone())["error"].is_string());
    let current = session.request(opt_in.clone());
    let current = json!({"citation": current["result"]["citations"][0]});
    fs::write(&report, [&original[..], b"\n% Different revision"].concat()).unwrap();
    assert!(session.request(current)["error"].is_string());

    let refreshed = session.request(opt_in.clone());
    let refreshed = json!({"citation": refreshed["result"]["citations"][0]});
    let outside = fixture.path().join("revoked.pdf");
    fs::rename(&report, &outside).unwrap();
    symlink(&outside, &report).unwrap();
    assert!(session.request(refreshed)["error"].is_string());
    assert_eq!(session.request(opt_in)["result"]["citations"], json!([]));
}

#[cfg(target_os = "macos")]
#[test]
fn scanned_pdf_evidence_reports_the_query_wide_ocr_limit() {
    use serde_json::json;

    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("first.pdf"), pdf_fixture(&[""; 5])).unwrap();
    fs::write(
        root.path().join("second.pdf"),
        pdf_fixture(&["", "", "", "", "", "Launch date: 12 June"]),
    )
    .unwrap();
    let grant = json(query("scope", root.path(), &[]));
    let mut session = TextSession::start(root.path(), grant.as_str().unwrap());
    let answer = session.request(json!({
        "question": "What is the launch date?",
        "recognize_scans": true
    }));

    let result = &answer["result"];
    assert_eq!(result["sufficient"], true);
    assert_eq!(result["citations"][0]["page"], 6);
    assert!(result["citations"][0].get("ocr").is_none());
    assert!(result["issues"].as_array().unwrap().iter().any(|issue| {
        issue["reason"].as_str().is_some_and(|reason| {
            reason.contains("Skipped OCR on 2 page(s)")
                && reason.contains("8-page OCR limit per question")
        })
    }));
}

#[cfg(target_os = "macos")]
#[test]
fn pdf_evidence_discloses_unreadable_pdfs_and_the_page_limit() {
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("malformed.pdf"), b"Missing PDF data").unwrap();
    fs::write(root.path().join("textless.pdf"), pdf_fixture(&[""])).unwrap();
    let mut pages = vec!["Project: Horizon"; 64];
    pages.push("Launch date: 12 June");
    fs::write(root.path().join("long.pdf"), pdf_fixture(&pages)).unwrap();

    let grant = json(query("scope", root.path(), &[]));
    let answer = json(query(
        "answer",
        root.path(),
        &[grant.as_str().unwrap(), "What is the launch date?"],
    ));
    assert_eq!(answer["sufficient"], false);
    assert!(answer["citations"].as_array().unwrap().is_empty());
    assert_eq!(answer["read"], 1);
    assert_eq!(answer["partial"], 1);
    assert_eq!(answer["skipped"], 0);
    assert_eq!(answer["unreadable"], 2);
    let issues = answer["issues"].as_array().unwrap();
    for (path, reason) in [
        (&b"long.pdf"[..], "exceeded extraction limits"),
        (b"malformed.pdf", "Could not open PDF"),
        (b"textless.pdf", "No extractable text"),
    ] {
        let path = serde_json::to_value(path).unwrap();
        let issue = issues.iter().find(|issue| issue["path"] == path).unwrap();
        assert!(issue["reason"].as_str().unwrap().contains(reason));
    }
}

#[test]
fn refreshes_index_and_revalidates_citations_within_one_grant() {
    use serde_json::json;
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("authorized");
    fs::create_dir(&root).unwrap();
    let notes = root.join("notes.md");
    fs::write(&notes, "Launch date: 12 June\nOwner: Hana\n").unwrap();
    let grant = json(query("scope", &root, &[]));
    let mut session = TextSession::start(&root, grant.as_str().unwrap());
    let question = json!({"question": "What is the launch date?"});

    let first = session.request(question.clone());
    let citation = &first["result"]["citations"][0];
    assert_eq!(citation["text"], "Launch date: 12 June");
    let open = json!({"citation": citation});
    assert_eq!(
        session.request(open.clone())["result"]["lines"][0],
        citation["text"]
    );

    let follow_up = session.request(json!({"question": "Who is the owner?"}));
    assert_eq!(follow_up["result"]["citations"][0]["text"], "Owner: Hana");

    // Even an unchanged cited line should reopen only the original revision.
    fs::write(&notes, "Launch date: 12 June\nOwner: Delia\n").unwrap();
    assert!(session.request(open.clone())["error"].is_string());
    let follow_up = session.request(json!({"question": "Who is the owner?"}));
    assert_eq!(follow_up["result"]["citations"][0]["text"], "Owner: Delia");

    let revoked = fixture.path().join("revoked.md");
    fs::rename(&notes, &revoked).unwrap();
    symlink(&revoked, &notes).unwrap();
    let after_removal = session.request(question.clone());
    assert_eq!(after_removal["result"]["citations"], json!([]));
    assert_eq!(after_removal["result"]["sufficient"], false);
    assert!(session.request(open)["error"].is_string());

    fs::rename(&root, fixture.path().join("revoked-folder")).unwrap();
    fs::create_dir(&root).unwrap();
    fs::write(root.join("new.md"), "Launch date: 26 June\n").unwrap();
    let after_replacement = session.request(question);
    assert!(after_replacement["error"].is_string());
    assert!(after_replacement["result"].is_null());
}

#[test]
fn answers_with_an_exact_passage_from_the_authorized_folder() {
    let root = tempfile::tempdir().unwrap();
    fs::create_dir(root.path().join("planning")).unwrap();
    fs::write(
        root.path().join("planning/schedule.md"),
        "# Launch schedule\nLaunch date: 12 June\nConfirm with the release team.\n\n# Retention policy\n",
    )
    .unwrap();
    let scope = json(query("scope", root.path(), &[]));
    let scope = scope.as_str().unwrap();
    let answer = json(query(
        "answer",
        root.path(),
        &[scope, "When is the launch?"],
    ));
    assert_eq!(answer["sufficient"], true);
    let cite = &answer["citations"][0];
    assert_eq!(
        cite["path"],
        serde_json::to_value(b"planning/schedule.md").unwrap()
    );
    assert_eq!(cite["line"], 2);
    assert_eq!(cite["text"], "Launch date: 12 June");
    let passage = json(query(
        "passage",
        root.path(),
        &[scope, "planning/schedule.md", "2"],
    ));
    assert_eq!(passage["line"], 2);
    assert_eq!(passage["lines"][1], cite["text"]);
    assert_eq!(passage["lines"][2], "Confirm with the release team.");
    let topic_only = json(query(
        "answer",
        root.path(),
        &[scope, "What is the retention policy?"],
    ));
    assert_eq!(topic_only["sufficient"], false);
    assert_eq!(topic_only["citations"][0]["text"], "# Retention policy");
}

#[test]
fn reports_disagreeing_sources_and_gaps_and_rechecks_revoked_access() {
    use std::os::unix::fs::symlink;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("authorized");
    fs::create_dir(&root).unwrap();
    fs::write(
        root.join("internal.md"),
        "Launch date: 12 June\n".repeat(12),
    )
    .unwrap();
    fs::write(root.join("public.txt"), "Launch date: 19 June\n").unwrap();
    fs::write(root.join("damaged.md"), [255]).unwrap();
    fs::write(root.join("presentation.pptx"), b"unsupported").unwrap();
    let private = fixture.path().join("private.md");
    fs::write(&private, "Launch date: a private source\n").unwrap();
    symlink(&private, root.join("symlink.md")).unwrap();

    let grant = json(query("scope", &root, &[]));
    let grant = grant.as_str().unwrap();
    let ask = |question| json(query("answer", &root, &[grant, question]));
    let answer = ask("What is the launch date?");
    let conflicts = answer["conflicts"].as_array().unwrap();
    assert_eq!(conflicts.len(), 1);
    assert_eq!(conflicts[0]["field"], "launch date");
    assert_eq!(conflicts[0]["citations"].as_array().unwrap().len(), 2);
    assert_eq!(answer["citations"].as_array().unwrap().len(), 2);
    assert_eq!(answer["unreadable"], 1);
    assert_eq!(
        answer["issues"][0]["path"],
        serde_json::to_value(b"damaged.md").unwrap()
    );
    assert_eq!(answer["skipped"], 2);
    assert_eq!(ask("What is the renewal date?")["sufficient"], false);
    assert!(!query("passage", &root, &[grant, "symlink.md", "1"])
        .status
        .success());
    assert!(!query("passage", &root, &[grant, "../private.md", "1"])
        .status
        .success());

    // Remove one source from the scope. Its former path cannot reopen the passage.
    fs::rename(root.join("public.txt"), fixture.path().join("revoked.txt")).unwrap();
    let answer = ask("What is the launch date?");
    assert!(answer["conflicts"].as_array().unwrap().is_empty());
    assert_eq!(answer["citations"].as_array().unwrap().len(), 1);
    assert!(!query("passage", &root, &[grant, "public.txt", "1"])
        .status
        .success());

    // Replace the folder at the authorized path. Old approval cannot read the new folder.
    fs::rename(&root, fixture.path().join("revoked")).unwrap();
    fs::create_dir(&root).unwrap();
    fs::write(root.join("current.txt"), "Launch date: 26 June\n").unwrap();
    assert!(!query("answer", &root, &[grant, "launch date"])
        .status
        .success());
    assert!(!query("answer", &root, &["", "launch date"])
        .status
        .success());
    let new_grant = json(query("scope", &root, &[]));
    let answer = json(query(
        "answer",
        &root,
        &[new_grant.as_str().unwrap(), "launch date"],
    ));
    assert_eq!(answer["citations"][0]["text"], "Launch date: 26 June");
}

#[test]
fn reports_conflicting_values_beyond_the_top_citations() {
    let root = tempfile::tempdir().unwrap();
    for index in 0..10 {
        fs::write(
            root.path().join(format!("{index}.txt")),
            "Launch date: 12 June\n",
        )
        .unwrap();
    }
    fs::write(
        root.path().join("public.md"),
        "Launch date owner: release team\nLaunch date: 19 June\n",
    )
    .unwrap();
    let grant = json(query("scope", root.path(), &[]));
    let answer = json(query(
        "answer",
        root.path(),
        &[grant.as_str().unwrap(), "What is the launch date?"],
    ));
    assert_eq!(answer["citations"].as_array().unwrap().len(), 8);
    let conflict = &answer["conflicts"][0];
    assert_eq!(conflict["field"], "launch date");
    let citations = conflict["citations"].as_array().unwrap();
    let differing = citations
        .iter()
        .find(|citation| citation["text"] == "Launch date: 19 June")
        .unwrap();
    assert_eq!(differing["line"], 2);
    assert_eq!(
        differing["path"],
        serde_json::to_value(b"public.md").unwrap()
    );
}

#[test]
fn reports_disagreement_when_a_source_also_contains_the_other_sources_value() {
    use serde_json::json;

    let root = tempfile::tempdir().unwrap();
    let first = root.path().join("internal.md");
    let second = root.path().join("public.txt");
    let shared = "Launch date: 12 June";
    let differing = "Launch date: 19 June";
    let both = format!("{shared}\n{differing}\n");
    fs::write(&first, &both).unwrap();
    let grant = json(query("scope", root.path(), &[]));
    let mut session = TextSession::start(root.path(), grant.as_str().unwrap());
    let question = json!({"question": "What is the launch date?"});
    assert_eq!(
        session.request(question.clone())["result"]["conflicts"],
        json!([])
    );

    // Give each file the two values in turn, preserving both directory entries.
    for (mixed, single) in [(&first, &second), (&second, &first)] {
        fs::write(mixed, &both).unwrap();
        fs::write(single, shared).unwrap();
        let response = session.request(question.clone());
        let conflicts = response["result"]["conflicts"].as_array().unwrap();
        assert_eq!(conflicts.len(), 1, "{response}");
        assert_eq!(conflicts[0]["field"], "launch date");
        for (file, line, text) in [(mixed, 2, differing), (single, 1, shared)] {
            let name = file.file_name().unwrap().as_encoded_bytes();
            let citation = conflicts[0]["citations"]
                .as_array()
                .unwrap()
                .iter()
                .find(|citation| citation["path"] == json!(name))
                .unwrap();
            assert_eq!(citation["line"], line);
            assert_eq!(citation["text"], text);
            let passage = session.request(json!({"citation": citation}));
            assert_eq!(passage["result"]["lines"][line - 1], text);
        }
    }
}

#[test]
fn stops_at_the_source_limit_and_discloses_partial_coverage() {
    let root = tempfile::tempdir().unwrap();
    for index in 0..130 {
        fs::write(
            root.path().join(format!("{index}.txt")),
            "Launch date: 12 June\n",
        )
        .unwrap();
    }
    let grant = json(query("scope", root.path(), &[]));
    let answer = json(query(
        "answer",
        root.path(),
        &[grant.as_str().unwrap(), "Launch date"],
    ));
    assert_eq!(answer["read"], 128);
    assert_eq!(answer["limited"], true);
    assert_eq!(answer["citations"].as_array().unwrap().len(), 8);
}

#[test]
fn reports_a_field_conflict_when_values_contain_colons() {
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("internal.md"), "Launch time is 10:00\n").unwrap();
    fs::write(root.path().join("public.md"), "Launch time is 11:00\n").unwrap();
    let grant = json(query("scope", root.path(), &[]));
    let answer = json(query(
        "answer",
        root.path(),
        &[grant.as_str().unwrap(), "What is the launch time?"],
    ));
    assert_eq!(answer["conflicts"][0]["field"], "launch time");
}
