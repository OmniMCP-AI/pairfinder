#![cfg(unix)]

use serde_json::Value;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Child, ChildStdout, Command, Output, Stdio};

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
    fs::write(root.join("presentation.pdf"), b"unsupported").unwrap();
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
