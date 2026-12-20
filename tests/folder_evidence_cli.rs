#![cfg(unix)]

use serde_json::Value;
use std::fs;
use std::path::Path;
use std::process::{Command, Output};

const CLI: &str = env!("CARGO_BIN_EXE_pairfinder-query");

fn query(action: &str, root: &Path, arguments: &[&str]) -> Output {
    Command::new(CLI)
        .arg(action)
        .arg(root)
        .args(arguments)
        .output()
        .unwrap()
}

fn json(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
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
    assert_eq!(answer["conflicts"], serde_json::json!(["launch date"]));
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
