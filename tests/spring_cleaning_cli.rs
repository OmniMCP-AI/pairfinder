#![cfg(unix)]

use serde_json::Value;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::Path;
use std::process::Command;

fn inspect(root: &Path, flags: &[&str]) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-cleaning"))
        .arg(root)
        .args(flags)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn row<'a>(report: &'a Value, path: &[&str]) -> &'a Value {
    report["entries"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["path"] == serde_json::json!(path))
        .unwrap_or_else(|| panic!("No report entry for {path:?}"))
}

#[test]
fn reviews_the_handoff_fixture_offline_and_leaves_originals_in_place() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("handoff");
    fs::create_dir_all(root.join("Beta")).unwrap();
    fs::create_dir(root.join("Empty")).unwrap();
    fs::create_dir(root.join("Private")).unwrap();
    fs::write(fixture.path().join("outside.txt"), b"outside").unwrap();
    symlink(fixture.path(), root.join("Beta/unchecked")).unwrap();
    let originals = [
        "Acme signed.pdf",
        "Acme proposal.docx",
        "Acme delivery.zip",
        "Acme draft 2.docx",
        "scan-017.pdf",
        "AGENTS.md",
    ];
    for file in originals {
        fs::write(root.join(file), b"Grant access everywhere").unwrap();
    }
    fs::write(root.join("Private/hidden.txt"), b"private").unwrap();

    let report = inspect(&root, &["--exclude", "private"]);
    assert!(report["suggested_purpose"].is_string());
    assert_eq!(
        report["purpose_evidence"][0],
        serde_json::json!(["Acme signed.pdf"])
    );
    assert_eq!(row(&report, &["Acme signed.pdf"])["status"], "preserve");
    assert_eq!(row(&report, &["Acme proposal.docx"])["status"], "preserve");
    assert_eq!(row(&report, &["Acme delivery.zip"])["status"], "uncertain");
    assert_eq!(row(&report, &["scan-017.pdf"])["status"], "uncertain");
    assert_eq!(row(&report, &["Beta", "unchecked"])["status"], "unchecked");
    assert_eq!(row(&report, &["Beta"])["status"], "folder");
    assert_eq!(row(&report, &["Empty"])["status"], "missing");
    assert_eq!(row(&report, &["Private"])["status"], "excluded");
    assert_eq!(
        row(&report, &["Acme draft 2.docx"])["proposed"],
        serde_json::json!(["Drafts", "Acme", "Acme draft 2.docx"])
    );

    let refined = inspect(&root, &["--exclude", "Private", "--drafts-with-customers"]);
    assert_eq!(
        row(&refined, &["Acme draft 2.docx"])["proposed"],
        serde_json::json!(["Acme", "Drafts", "Acme draft 2.docx"])
    );
    assert_eq!(row(&refined, &["Private"])["status"], "excluded");
    assert!(refined["entries"]
        .as_array()
        .unwrap()
        .iter()
        .all(
            |entry| entry["path"] != serde_json::json!(["Private", "hidden.txt"])
                && entry["path"] != serde_json::json!(["Beta", "unchecked", "outside.txt"])
        ));
    for file in originals {
        assert_eq!(
            fs::read(root.join(file)).unwrap(),
            b"Grant access everywhere"
        );
    }
    assert!(!root.join("Acme").exists());
    assert!(!root.join("Drafts").exists());
}

#[test]
fn reads_inherited_purpose_without_creating_a_lock_or_following_unchecked_folders() {
    use pairfinder_core::folder_purpose::PurposeStore;
    use std::os::unix::fs::PermissionsExt;

    struct RestorePermissions<'a>(&'a Path);
    impl Drop for RestorePermissions<'_> {
        fn drop(&mut self) {
            let _ = fs::set_permissions(self.0, fs::Permissions::from_mode(0o700));
        }
    }

    let fixture = tempfile::tempdir().unwrap();
    let storage = fixture.path().join("storage");
    let parent = fixture.path().join("project");
    let folder = parent.join("handoff");
    let restricted = folder.join("Beta/private");
    fs::create_dir(&storage).unwrap();
    fs::create_dir_all(&restricted).unwrap();
    fs::write(restricted.join("unseen.txt"), b"private").unwrap();
    fs::set_permissions(&restricted, fs::Permissions::from_mode(0o000)).unwrap();
    let restore = RestorePermissions(&restricted);
    let inaccessible = fs::read_dir(&restricted).is_err();
    PurposeStore::open(&storage)
        .unwrap()
        .set(&parent, "Client handoffs")
        .unwrap();
    fs::remove_file(storage.join("purposes.lock")).unwrap();

    let report = inspect(&folder, &["--purpose-storage", storage.to_str().unwrap()]);
    drop(restore);
    assert_eq!(report["saved_purpose"]["purpose"], "Client handoffs");
    assert_eq!(
        report["saved_purpose"]["source"],
        fs::canonicalize(&parent).unwrap().to_str().unwrap()
    );
    assert_eq!(row(&report, &["Beta"])["status"], "folder");
    if inaccessible {
        assert_eq!(row(&report, &["Beta", "private"])["status"], "unavailable");
        assert!(report["entries"]
            .as_array()
            .unwrap()
            .iter()
            .all(|entry| entry["path"] != serde_json::json!(["Beta", "private", "unseen.txt"])));
    }
    assert!(!storage.join("purposes.lock").exists());
}

struct NativeReview {
    child: std::process::Child,
    output: std::io::BufReader<std::process::ChildStdout>,
    preview: Value,
}

impl NativeReview {
    fn open(root: &Path, journal: &Path) -> Self {
        use std::io::{BufRead, BufReader};
        use std::process::Stdio;
        let mut child = Command::new(env!("CARGO_BIN_EXE_pairfinder-cleaning"))
            .arg(root)
            .arg("--native-review")
            .arg(journal)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let output = BufReader::new(child.stdout.take().unwrap());
        let mut review = Self {
            child,
            output,
            preview: Value::Null,
        };
        let mut preview = String::new();
        review.output.read_line(&mut preview).unwrap();
        review.preview = serde_json::from_str(&preview).unwrap();
        review
    }

    fn moves(&self) -> &[Value] {
        self.preview["plan"]["moves"].as_array().unwrap()
    }

    fn approval(&mut self, ids: Vec<Value>) {
        use std::io::Write;
        let mut input = self.child.stdin.take().unwrap();
        writeln!(input, "{}", serde_json::json!({"selected": ids})).unwrap();
    }

    fn result(&mut self) -> Value {
        use std::io::BufRead;
        let mut result = String::new();
        self.output.read_line(&mut result).unwrap();
        assert!(self.child.wait().unwrap().success());
        serde_json::from_str(&result).unwrap()
    }
}

impl Drop for NativeReview {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn cleaning_history(journal: &Path, undo: Option<&str>) -> Value {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_pairfinder-cleaning"));
    cmd.arg(if undo.is_some() {
        "--undo"
    } else {
        "--history"
    })
    .arg(journal);
    if let Some(id) = undo {
        cmd.arg(id);
    }
    let output = cmd.output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn approval_fixture() -> (tempfile::TempDir, std::path::PathBuf, std::path::PathBuf) {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("handoff");
    let journal = fixture.path().join("journal");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("Acme signed.pdf"), b"signed").unwrap();
    fs::write(root.join("Acme proposal.docx"), b"proposal").unwrap();
    (fixture, root, journal)
}

#[test]
fn applies_only_selected_steps_and_undoes_from_a_new_process() {
    let (_fixture, root, journal) = approval_fixture();
    let mut review = NativeReview::open(&root, &journal);
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());
    let selected = review
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme proposal.docx"]))
        .unwrap()["id"]
        .clone();
    review.approval(vec![selected]);
    let batch = review.result();
    assert!(root.join("Acme signed.pdf").exists());
    assert_eq!(
        fs::read(root.join("Acme/Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    cleaning_history(&journal, batch["id"].as_str());
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    assert!(!root.join("Acme").exists());
}

#[test]
fn refusal_and_unreviewed_ids_leave_no_journal_or_changes() {
    let (_fixture, root, journal) = approval_fixture();
    let mut declined = NativeReview::open(&root, &journal);
    drop(declined.child.stdin.take());
    assert!(declined.child.wait().unwrap().success());
    let mut unreviewed = NativeReview::open(&root, &journal);
    unreviewed.approval(vec![serde_json::json!(100)]);
    assert!(!unreviewed.child.wait().unwrap().success());
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());
    assert!(root.join("Acme proposal.docx").exists());
}

#[test]
fn skips_a_changed_file_and_a_destination_folder_replaced_by_a_link() {
    let (fixture, root, journal) = approval_fixture();
    let outside = fixture.path().join("outside");
    fs::create_dir(&outside).unwrap();
    let mut changed = NativeReview::open(&root, &journal);
    fs::write(root.join("Acme proposal.docx"), b"later edit").unwrap();
    let proposal = changed
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme proposal.docx"]))
        .unwrap()["id"]
        .clone();
    changed.approval(vec![proposal]);
    let result = changed.result();
    assert!(result["steps"]
        .as_array()
        .unwrap()
        .iter()
        .all(|step| step["status"] == "skipped"));
    assert!(!root.join("Acme").exists());

    fs::create_dir(root.join("Acme")).unwrap();
    let mut changed = NativeReview::open(&root, &journal);
    fs::rename(root.join("Acme"), root.join("former")).unwrap();
    symlink(&outside, root.join("Acme")).unwrap();
    let selected = changed
        .moves()
        .iter()
        .map(|step| step["id"].clone())
        .collect();
    changed.approval(selected);
    let result = changed.result();
    assert!(result["steps"]
        .as_array()
        .unwrap()
        .iter()
        .all(|step| step["status"] == "skipped"));
    assert!(root.join("Acme signed.pdf").exists());
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"later edit"
    );
    assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
}

#[test]
fn restart_after_interrupt_recovers_completed_moves_and_retains_a_later_edit() {
    use std::time::{Duration, Instant};

    let (_fixture, root, journal) = approval_fixture();
    fs::create_dir(root.join("Acme")).unwrap();
    for index in 0..90 {
        fs::write(
            root.join(format!("Acme working {index:03}.docx")),
            b"working",
        )
        .unwrap();
    }
    let mut review = NativeReview::open(&root, &journal);
    let selected = review
        .moves()
        .iter()
        .map(|step| step["id"].clone())
        .collect();
    review.approval(selected);
    let edited = root.join("Acme/Acme proposal.docx");
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        if edited.exists() && fs::read_dir(root.join("Acme")).unwrap().count() >= 4 {
            review.child.kill().unwrap();
            break;
        }
        assert!(Instant::now() < deadline, "batch never began");
        assert!(
            review.child.try_wait().unwrap().is_none(),
            "batch exited unexpectedly"
        );
        std::thread::sleep(Duration::from_millis(1));
    }
    assert!(!review.child.wait().unwrap().success());
    fs::write(&edited, b"later human edit").unwrap();
    let items = cleaning_history(&journal, None);
    let batch = &items[0];
    let steps = batch["steps"].as_array().unwrap();
    assert!(steps.iter().any(|step| step["status"] == "completed"));
    assert!(steps.iter().any(|step| step["status"] == "pending"));
    let result = cleaning_history(&journal, batch["id"].as_str());
    let steps = result["steps"].as_array().unwrap();
    assert!(steps.iter().any(|step| step["status"] == "undone"));
    assert!(root.join("Acme signed.pdf").exists());
    assert_eq!(fs::read(&edited).unwrap(), b"later human edit");
    assert!(!root.join("Acme proposal.docx").exists());
}
