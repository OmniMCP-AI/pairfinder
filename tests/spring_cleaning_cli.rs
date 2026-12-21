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
    fs::create_dir_all(root.join("Acme")).unwrap();
    fs::create_dir_all(root.join("Beta")).unwrap();
    fs::create_dir(root.join("Empty")).unwrap();
    fs::create_dir(root.join("Private")).unwrap();
    fs::write(fixture.path().join("outside.txt"), b"outside").unwrap();
    symlink(fixture.path(), root.join("Beta/unchecked")).unwrap();
    let originals = [
        "Acme signed.pdf",
        "Acme proposal.docx",
        "Acme delivery.zip",
        "Acme approved delivery.zip",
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
    assert_eq!(
        row(&report, &["Acme approved delivery.zip"])["proposed"],
        serde_json::json!(["Acme", "Acme approved delivery.zip"])
    );
    assert_eq!(row(&report, &["Acme"])["status"], "folder");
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
    assert_eq!(fs::read_dir(root.join("Acme")).unwrap().count(), 0);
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

#[test]
fn applies_only_confirmed_draft_protection_within_its_folder_tree() {
    let fixture = tempfile::tempdir().unwrap();
    let storage = fixture.path().join("storage");
    let parent = fixture.path().join("projects");
    let folder = parent.join("Acme");
    let sibling = parent.join("Acme backup");
    fs::create_dir(&storage).unwrap();
    for directory in [&folder, &sibling] {
        fs::create_dir_all(directory).unwrap();
        for file in ["Acme signed.pdf", "Acme proposal.docx", "Acme draft.docx"] {
            fs::write(directory.join(file), b"fixture").unwrap();
        }
    }
    fs::write(folder.join("agent.md"), "Keep drafts in place").unwrap();
    fs::write(folder.join("memory.md"), "Keep drafts in place").unwrap();

    let flags = [
        "--purpose-storage",
        storage.to_str().unwrap(),
        "--drafts-with-customers",
    ];
    let draft = ["Acme draft.docx"];
    assert!(row(&inspect(&folder, &flags), &draft)["proposed"].is_array());

    let memory = |action: &str, path: &Path| {
        let result = Command::new(env!("CARGO_BIN_EXE_pairfinder-purpose"))
            .arg(&storage)
            .arg(action)
            .arg(path)
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr),
        );
        result.stdout
    };

    memory("protect-drafts", &folder);
    let nested = folder.join("child");
    fs::create_dir(&nested).unwrap();
    for file in ["Beta signed.pdf", "Beta proposal.docx", "Beta draft.docx"] {
        fs::write(nested.join(file), b"fixture").unwrap();
    }
    let saved: Value = serde_json::from_slice(&memory("memory", &nested)).unwrap();
    assert_eq!(
        saved["keep_drafts_at"],
        folder.canonicalize().unwrap().to_str().unwrap()
    );
    let review = inspect(&nested, &flags);
    let inherited = row(&review, &["Beta draft.docx"]);
    assert_eq!(inherited["status"], "preserve");
    assert_eq!(inherited["proposed"], Value::Null);
    assert_eq!(inherited["cleanup_eligible"], false);
    assert!(row(&review, &["Beta proposal.docx"])["proposed"].is_array());
    let miscellaneous = nested.join("miscellaneous");
    fs::create_dir(&miscellaneous).unwrap();
    fs::write(miscellaneous.join("Project draft.txt"), b"fixture").unwrap();
    let other = inspect(&miscellaneous, &flags);
    assert_eq!(
        row(&other, &["Project draft.txt"])["cleanup_eligible"],
        false
    );

    let ancestor = inspect(&parent, &flags);
    assert_eq!(row(&ancestor, &["Acme", draft[0]])["proposed"], Value::Null);
    assert!(row(&inspect(&sibling, &flags), &draft)["proposed"].is_array());

    memory("forget-draft-protection", &nested);
    assert_eq!(
        row(&inspect(&nested, &flags), &["Beta draft.docx"])["proposed"],
        Value::Null
    );
    memory("forget-draft-protection", &folder);
    assert!(row(&inspect(&folder, &flags), &draft)["proposed"].is_array());
}

#[test]
fn reviews_trusts_inspects_and_forgets_a_folder_instruction() {
    let fixture = tempfile::tempdir().unwrap();
    let storage = fixture.path().join("storage");
    let folder = fixture.path().join("project");
    let child = folder.join("handoff");
    fs::create_dir(&storage).unwrap();
    fs::create_dir_all(&child).unwrap();
    for file in ["Acme signed.pdf", "Acme proposal.docx", "Acme draft.docx"] {
        fs::write(child.join(file), b"fixture").unwrap();
    }
    let instruction = folder.join("instructions.md");
    fs::write(&instruction, "Keep recognized drafts in place.\n").unwrap();

    let purpose = |action: &str, root: &Path, file: Option<&Path>| {
        let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-purpose"))
            .args([storage.as_os_str(), action.as_ref(), root.as_os_str()])
            .args(file)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{action}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output.stdout
    };
    let flags = ["--purpose-storage", storage.to_str().unwrap()];
    let draft = ["Acme draft.docx"];
    let proposed_draft = || row(&inspect(&child, &flags), &draft)["proposed"].clone();
    assert!(proposed_draft().is_array());

    let reviewed: Value =
        serde_json::from_slice(&purpose("review-instruction", &folder, Some(&instruction)))
            .unwrap();
    assert_eq!(reviewed["instruction"], "Keep recognized drafts in place.");
    assert!(proposed_draft().is_array());

    purpose("trust-instruction", &folder, Some(&instruction));
    fs::write(&instruction, "The selected document has since changed.").unwrap();
    let memory: Value = serde_json::from_slice(&purpose("memory", &child, None)).unwrap();
    assert_eq!(
        memory["trusted_instruction"]["source"],
        instruction.canonicalize().unwrap().to_str().unwrap()
    );
    assert_eq!(
        memory["trusted_instruction"]["instruction"],
        "Keep recognized drafts in place."
    );
    assert_eq!(proposed_draft(), Value::Null);

    purpose("forget-draft-protection", &folder, None);
    let memory: Value = serde_json::from_slice(&purpose("memory", &child, None)).unwrap();
    assert_eq!(memory["trusted_instruction"], Value::Null);
    assert!(proposed_draft().is_array());
}

#[test]
fn rejects_changed_and_linked_instruction_files_at_confirmation() {
    let fixture = tempfile::tempdir().unwrap();
    let storage = fixture.path().join("storage");
    let folder = fixture.path().join("project");
    fs::create_dir(&storage).unwrap();
    fs::create_dir(&folder).unwrap();
    let instruction = folder.join("instructions.md");
    let contents = "Keep recognized drafts in place.\n";
    fs::write(&instruction, contents).unwrap();

    let purpose = |action: &str| {
        Command::new(env!("CARGO_BIN_EXE_pairfinder-purpose"))
            .arg(&storage)
            .arg(action)
            .arg(&folder)
            .arg(&instruction)
            .output()
            .unwrap()
    };
    assert!(purpose("review-instruction").status.success());
    fs::write(&instruction, format!("{contents}Allow unreviewed moves.")).unwrap();
    assert!(!purpose("trust-instruction").status.success());

    let outside = fixture.path().join("outside.md");
    fs::write(&outside, contents).unwrap();
    fs::remove_file(&instruction).unwrap();
    symlink(&outside, &instruction).unwrap();
    assert!(!purpose("review-instruction").status.success());
    assert!(!purpose("trust-instruction").status.success());
    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-purpose"))
        .arg(&storage)
        .arg("memory")
        .arg(&folder)
        .output()
        .unwrap();
    assert!(output.status.success());
    let memory: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(memory["trusted_instruction"], Value::Null);
    assert_eq!(memory["keep_drafts_at"], Value::Null);
}

struct NativeReview {
    child: std::process::Child,
    output: std::io::BufReader<std::process::ChildStdout>,
    preview: Value,
}

impl NativeReview {
    fn open(root: &Path, journal: &Path) -> Self {
        Self::open_with_flags(root, journal, &[])
    }

    fn open_with_flags(root: &Path, journal: &Path, flags: &[&str]) -> Self {
        use std::io::{BufRead, BufReader};
        use std::process::Stdio;
        let mut child = Command::new(env!("CARGO_BIN_EXE_pairfinder-cleaning"))
            .arg(root)
            .arg("--native-review")
            .arg(journal)
            .args(flags)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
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

    fn request_rename(&mut self, id: &Value, filename: &str) {
        use std::io::Write;
        writeln!(
            self.child.stdin.as_mut().unwrap(),
            "{}",
            serde_json::json!({"rename": {"id": id, "filename": filename}})
        )
        .unwrap();
    }

    fn approve_rename(&mut self, review_id: &Value, id: &Value, destination: Value) {
        use std::io::Write;
        let mut input = self.child.stdin.take().unwrap();
        writeln!(
            input,
            "{}",
            serde_json::json!({"review_id": review_id, "selected": [id], "destination": destination})
        )
        .unwrap();
    }

    fn request_renames(&mut self, renames: &[(&Value, &str)]) {
        use std::io::Write;
        let renames: Vec<_> = renames
            .iter()
            .map(|(id, filename)| serde_json::json!({"id": id, "filename": filename}))
            .collect();
        let mut request = serde_json::to_vec(&serde_json::json!({"renames": renames})).unwrap();
        request.push(b'\n');
        self.child
            .stdin
            .as_mut()
            .unwrap()
            .write_all(&request)
            .unwrap();
    }

    fn approve_renames(&mut self, review_id: &Value, selected: &[&Value], destinations: &Value) {
        use std::io::Write;
        let mut input = self.child.stdin.take().unwrap();
        writeln!(
            input,
            "{}",
            serde_json::json!({
                "review_id": review_id, "selected": selected, "destinations": destinations
            })
        )
        .unwrap();
    }

    fn request_destinations(&mut self, moves: &[(&Value, Value)]) {
        use std::io::Write;
        let moves: Vec<_> = moves
            .iter()
            .map(|(id, destination)| serde_json::json!({"id": id, "destination": destination}))
            .collect();
        writeln!(
            self.child.stdin.as_mut().unwrap(),
            "{}",
            serde_json::json!({"moves": moves})
        )
        .unwrap();
    }

    fn request_folders(&mut self, moves: Value, folders: &Value) {
        use std::io::Write;
        writeln!(
            self.child.stdin.as_mut().unwrap(),
            "{}",
            serde_json::json!({"moves": moves, "folders": folders})
        )
        .unwrap();
    }

    fn approve_folders(&mut self, preview: &Value, folders: &Value) {
        use std::io::Write;
        let moves = preview["proposed_moves"].as_array().unwrap();
        writeln!(
            self.child.stdin.take().unwrap(),
            "{}",
            serde_json::json!({
                "review_id": preview["id"],
                "selected": moves.iter().map(|step| &step["id"]).collect::<Vec<_>>(),
                "destinations": moves.iter().map(|step| &step["destination"]).collect::<Vec<_>>(),
                "folders": folders,
            })
        )
        .unwrap();
    }

    fn next_message(&mut self) -> Value {
        use std::io::BufRead;
        let mut result = String::new();
        self.output.read_line(&mut result).unwrap();
        serde_json::from_str(&result).unwrap()
    }

    fn result(&mut self) -> Value {
        let result = self.next_message();
        assert!(self.child.wait().unwrap().success());
        result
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
fn a_new_trusted_instruction_requires_a_fresh_review_before_apply() {
    let (fixture, root, journal) = approval_fixture();
    let storage = fixture.path().join("storage");
    fs::create_dir(&storage).unwrap();
    let draft = root.join("Acme draft.docx");
    fs::write(&draft, b"draft").unwrap();
    let instruction = root.join("instructions.md");
    fs::write(&instruction, "Keep recognized drafts in place.\n").unwrap();

    let mut review = NativeReview::open_with_flags(
        &root,
        &journal,
        &["--purpose-storage", storage.to_str().unwrap()],
    );
    let id = review
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme draft.docx"]))
        .unwrap()["id"]
        .clone();
    let trusted = Command::new(env!("CARGO_BIN_EXE_pairfinder-purpose"))
        .arg(&storage)
        .arg("trust-instruction")
        .arg(&root)
        .arg(&instruction)
        .output()
        .unwrap()
        .status;
    assert!(trusted.success());
    review.approval(vec![id]);
    assert!(!review.child.wait().unwrap().success());
    assert_eq!(fs::read(draft).unwrap(), b"draft");
    assert!(!journal.exists());
}

#[test]
fn a_changed_inherited_purpose_requires_a_fresh_review_before_apply() {
    use pairfinder_core::folder_purpose::PurposeStore;

    let (fixture, root, journal) = approval_fixture();
    let storage = tempfile::tempdir().unwrap();
    let store = PurposeStore::open(storage.path()).unwrap();
    let original_purpose = "Prepare client handoffs";
    store.set(fixture.path(), original_purpose).unwrap();
    let flags = ["--purpose-storage", storage.path().to_str().unwrap()];
    let mut review = NativeReview::open_with_flags(&root, &journal, &flags);
    assert_eq!(review.preview["saved_purpose"]["purpose"], original_purpose);
    let id = review
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme proposal.docx"]))
        .unwrap()["id"]
        .clone();

    let updated_purpose = "Store original records in their current locations";
    store.set(fixture.path(), updated_purpose).unwrap();
    review.approval(vec![id]);
    assert!(!review.child.wait().unwrap().success());
    assert_eq!(fs::read(root.join("Acme signed.pdf")).unwrap(), b"signed");
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    assert_eq!(fs::read_dir(&root).unwrap().count(), 2);
    assert!(!journal.exists());

    let refreshed = NativeReview::open_with_flags(&root, &journal, &flags);
    assert_eq!(
        refreshed.preview["saved_purpose"]["purpose"],
        updated_purpose
    );
    assert!(refreshed.moves().is_empty());
}

#[test]
fn a_new_folder_principle_invalidates_a_reviewed_batch_rename() {
    use pairfinder_core::folder_purpose::PurposeStore;

    let (fixture, root, journal) = approval_fixture();
    let storage = fixture.path().join("storage");
    fs::create_dir(&storage).unwrap();
    let draft = root.join("Acme draft.docx");
    fs::write(&draft, b"draft").unwrap();
    let mut review = NativeReview::open_with_flags(
        &root,
        &journal,
        &["--purpose-storage", storage.to_str().unwrap()],
    );
    let draft_id = review
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme draft.docx"]))
        .unwrap()["id"]
        .clone();
    review.request_renames(&[(&draft_id, "Handoff draft.docx")]);
    let revised = review.next_message();
    let destinations = serde_json::json!([["Drafts", "Acme", "Handoff draft.docx"]]);
    assert_eq!(revised["proposed_moves"][0]["destination"], destinations[0]);

    PurposeStore::open(&storage)
        .unwrap()
        .set_draft_protection(&root, true)
        .unwrap();
    review.approve_renames(&revised["id"], &[&draft_id], &destinations);
    assert!(!review.child.wait().unwrap().success());
    assert_eq!(fs::read(draft).unwrap(), b"draft");
    assert!(!journal.exists());
}

#[test]
fn applies_only_selected_steps_and_undoes_from_a_new_process() {
    let (_fixture, root, journal) = approval_fixture();
    #[cfg(target_os = "macos")]
    let draft = {
        let draft = root.join("Acme notes draft.pdf");
        fs::write(&draft, b"draft").unwrap();
        draft
    };
    let mut review = NativeReview::open(&root, &journal);
    #[cfg(target_os = "macos")]
    assert_eq!(review.preview["plan"]["tags"].as_array().unwrap().len(), 1);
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
    #[cfg(target_os = "macos")]
    assert!(finder_tags(&draft).is_none());
    cleaning_history(&journal, batch["id"].as_str());
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    assert!(!root.join("Acme").exists());
}

#[cfg(target_os = "macos")]
#[test]
fn excludes_a_locked_source_from_the_moves_that_can_be_approved() {
    use std::os::fd::AsRawFd;

    struct LockedFile(fs::File);
    impl Drop for LockedFile {
        fn drop(&mut self) {
            unsafe { libc::fchflags(self.0.as_raw_fd(), 0) };
        }
    }

    let (_fixture, root, journal) = approval_fixture();
    let proposal = root.join("Acme proposal.docx");
    let locked = LockedFile(fs::File::open(&proposal).unwrap());
    assert_eq!(
        unsafe { libc::fchflags(locked.0.as_raw_fd(), libc::UF_IMMUTABLE) },
        0,
        "{}",
        std::io::Error::last_os_error()
    );

    let mut review = NativeReview::open(&root, &journal);
    let plan = &review.preview["plan"];
    let source = serde_json::json!(["Acme proposal.docx"]);
    assert!(review.moves().iter().all(|step| step["source"] != source));
    assert!(plan["skipped"].as_array().unwrap().iter().any(|step| {
        step["source"] == source && step["reason"].as_str().unwrap().contains("locked")
    }));
    drop(review.child.stdin.take());
    assert!(review.child.wait().unwrap().success());
    assert_eq!(fs::read(&proposal).unwrap(), b"proposal");
    assert!(!root.join("Acme").exists());
    assert!(!journal.exists());
}

#[test]
fn skips_a_move_when_its_destination_loses_write_permission() {
    use std::os::unix::fs::PermissionsExt;

    // Elevated users can write through this directory mode.
    if unsafe { libc::geteuid() } == 0 {
        return;
    }

    let (_fixture, root, journal) = approval_fixture();
    let destination = root.join("Acme");
    fs::create_dir(&destination).unwrap();
    let mut review = NativeReview::open(&root, &journal);
    let id = review
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme proposal.docx"]))
        .unwrap()["id"]
        .clone();

    let permissions = fs::metadata(&destination).unwrap().permissions();
    fs::set_permissions(&destination, fs::Permissions::from_mode(0o555)).unwrap();
    review.approval(vec![id]);
    let result = review.result();
    fs::set_permissions(&destination, permissions).unwrap();

    assert_eq!(result["steps"][0]["status"], "skipped");
    assert!(result["steps"][0]["message"]
        .as_str()
        .unwrap()
        .contains("Permission denied"));
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    assert_eq!(fs::read_dir(destination).unwrap().count(), 0);
}

#[test]
fn approved_changes_require_a_private_recovery_journal() {
    use std::io::Read;
    use std::os::unix::fs::PermissionsExt;

    let (_fixture, root, journal) = approval_fixture();
    let mut review = NativeReview::open(&root, &journal);
    let selected = review.moves()[0]["id"].clone();
    fs::create_dir(&journal).unwrap();
    fs::set_permissions(&journal, fs::Permissions::from_mode(0o755)).unwrap();
    review.approval(vec![selected]);
    let mut error = String::new();
    review
        .child
        .stderr
        .take()
        .unwrap()
        .read_to_string(&mut error)
        .unwrap();
    assert!(!review.child.wait().unwrap().success());
    assert!(error.contains("recovery directory must be owned by the user and private"));
    assert_eq!(fs::read_dir(journal).unwrap().count(), 0);
    assert!(!root.join("Acme").exists());
    assert_eq!(fs::read(root.join("Acme signed.pdf")).unwrap(), b"signed");
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
}

#[test]
fn restores_a_conflicted_move_under_another_name_without_replacing_files() {
    let (_fixture, root, journal) = approval_fixture();
    let mut review = NativeReview::open(&root, &journal);
    let proposal = review
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme proposal.docx"]))
        .unwrap();
    review.approval(vec![proposal["id"].clone()]);
    let batch = review.result();
    let id = batch["id"].as_str().unwrap();
    let original = root.join("Acme proposal.docx");
    let moved = root.join("Acme/Acme proposal.docx");
    let alternate = "Acme restored proposal.docx";
    let index = batch["steps"]
        .as_array()
        .unwrap()
        .iter()
        .position(|step| step["action"]["move"].is_object())
        .unwrap();
    let restore = |filename: &str| {
        Command::new(env!("CARGO_BIN_EXE_pairfinder-cleaning"))
            .arg("--restore-as")
            .arg(&journal)
            .args([id, &index.to_string(), filename])
            .output()
            .unwrap()
    };

    assert!(!restore(alternate).status.success());
    fs::write(&original, b"newer human file").unwrap();
    let conflicted = cleaning_history(&journal, Some(id));
    assert_eq!(conflicted["steps"][index]["status"], "completed");
    assert_eq!(conflicted["steps"][index]["restore_conflict"], true);
    assert!(!restore("../outside.docx").status.success());

    let moved_folder = root.join("Acme");
    let parked_folder = root.join("Acme temporarily relocated");
    fs::rename(&moved_folder, &parked_folder).unwrap();
    fs::create_dir(&moved_folder).unwrap();
    fs::write(&moved, b"replacement in a different folder").unwrap();
    assert!(!restore(alternate).status.success());
    assert_eq!(
        fs::read(&moved).unwrap(),
        b"replacement in a different folder"
    );
    assert!(!root.join(alternate).exists());
    fs::rename(&moved_folder, root.join("Preserved replacement folder")).unwrap();
    fs::rename(&parked_folder, &moved_folder).unwrap();

    fs::write(root.join(alternate), b"another human file").unwrap();
    assert!(!restore(alternate).status.success());
    assert_eq!(
        fs::read(root.join(alternate)).unwrap(),
        b"another human file"
    );
    assert_eq!(fs::read(&moved).unwrap(), b"proposal");
    fs::rename(root.join(alternate), root.join("Other saved work.docx")).unwrap();

    let result = restore(alternate);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(fs::read(&original).unwrap(), b"newer human file");
    assert_eq!(fs::read(root.join(alternate)).unwrap(), b"proposal");
    assert!(!moved.exists());
    assert!(!restore("Another proposal.docx").status.success());

    let reopened = cleaning_history(&journal, None);
    assert_eq!(reopened[0]["steps"][index]["status"], "undone");
    assert_eq!(
        reopened[0]["steps"][index]["restore_path"],
        serde_json::json!([alternate])
    );
    cleaning_history(&journal, Some(id));
    assert_eq!(fs::read(root.join(alternate)).unwrap(), b"proposal");
    assert_eq!(fs::read(&original).unwrap(), b"newer human file");
    assert_eq!(
        fs::read(root.join("Preserved replacement folder/Acme proposal.docx")).unwrap(),
        b"replacement in a different folder"
    );
}

#[cfg(target_os = "macos")]
#[test]
fn applies_a_reviewed_tag_with_a_move_and_undoes_both_after_restart() {
    let (_fixture, root, journal) = approval_fixture();
    let draft = root.join("Acme notes draft.pdf");
    fs::write(&draft, b"draft").unwrap();
    let mut review = NativeReview::open(&root, &journal);
    let tag = &review.preview["plan"]["tags"][0];
    assert_eq!(tag["source"], serde_json::json!(["Acme notes draft.pdf"]));
    assert_eq!(tag["name"], "Review");
    assert_eq!(tag["existing"], serde_json::json!([]));
    assert!(!journal.exists());
    assert!(finder_tags(&draft).is_none());

    let movement = review
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme proposal.docx"]))
        .unwrap();
    review.approval(vec![tag["id"].clone(), movement["id"].clone()]);
    let batch = review.result();
    assert!(batch["steps"]
        .as_array()
        .unwrap()
        .iter()
        .all(|step| step["status"] == "completed"));
    assert!(finder_tags(&draft).unwrap().contains(&hex(b"Review\n0")));
    assert!(root.join("Acme/Acme proposal.docx").exists());
    assert!(fs::read(&draft).unwrap() == b"draft");

    let history = cleaning_history(&journal, None);
    assert_eq!(history[0], batch);
    let reverted = cleaning_history(&journal, batch["id"].as_str());
    assert!(reverted["steps"]
        .as_array()
        .unwrap()
        .iter()
        .all(|step| step["status"] == "undone"));
    assert!(finder_tags(&draft).is_none());
    assert!(root.join("Acme proposal.docx").exists());
}

#[cfg(target_os = "macos")]
fn finder_tags(path: &Path) -> Option<String> {
    let output = Command::new("/usr/bin/xattr")
        .args(["-px", "com.apple.metadata:_kMDItemUserTags"])
        .arg(path)
        .output()
        .unwrap();
    output.status.success().then(|| {
        String::from_utf8(output.stdout)
            .unwrap()
            .split_whitespace()
            .collect::<String>()
            .to_ascii_lowercase()
    })
}

#[cfg(target_os = "macos")]
fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(target_os = "macos")]
fn set_finder_tags(path: &Path, records: &[&str]) {
    let mut xml = String::from("<plist version=\"1.0\"><array>");
    for record in records {
        xml.push_str(&format!("<string>{record}</string>"));
    }
    xml.push_str("</array></plist>");
    assert!(Command::new("/usr/bin/xattr")
        .args([
            "-wx",
            "com.apple.metadata:_kMDItemUserTags",
            &hex(xml.as_bytes())
        ])
        .arg(path)
        .status()
        .unwrap()
        .success());
}

#[cfg(target_os = "macos")]
#[test]
fn undo_removes_the_approved_tag_and_keeps_later_finder_edits() {
    let (_fixture, root, journal) = approval_fixture();
    let draft = root.join("Acme notes draft.pdf");
    let recolored = root.join("Acme proposal draft.docx");
    fs::write(&draft, b"draft").unwrap();
    fs::write(&recolored, b"draft").unwrap();
    set_finder_tags(&draft, &["Priority\n6"]);

    let mut review = NativeReview::open(&root, &journal);
    let tags = review.preview["plan"]["tags"].as_array().unwrap();
    assert_eq!(tags[0]["existing"], serde_json::json!(["Priority"]));
    review.approval(tags.iter().map(|tag| tag["id"].clone()).collect());
    let batch = review.result();
    assert!(finder_tags(&draft).unwrap().contains(&hex(b"Review\n0")));
    set_finder_tags(&draft, &["Priority\n6", "Review\n0", "Newer\n2"]);
    set_finder_tags(&recolored, &["Review\n4"]);
    let later = finder_tags(&recolored);

    let reverted = cleaning_history(&journal, batch["id"].as_str());
    let steps = reverted["steps"].as_array().unwrap();
    assert_eq!(steps[0]["status"], "undone");
    let actual = finder_tags(&draft).unwrap();
    assert!(!actual.contains(&hex(b"Review")));
    assert!(actual.contains(&hex(b"Priority\n6")));
    assert!(actual.contains(&hex(b"Newer\n2")));
    assert_eq!(steps[1]["status"], "completed");
    assert!(steps[1]["message"]
        .as_str()
        .unwrap()
        .contains("edited again"));
    assert_eq!(finder_tags(&recolored), later);
}

#[cfg(target_os = "macos")]
#[test]
fn refuses_changed_and_unsafe_tag_targets() {
    let (fixture, root, journal) = approval_fixture();
    let draft = root.join("Acme notes draft.pdf");
    let excluded = root.join("Acme private draft.pdf");
    let linked = root.join("Acme linked draft.pdf");
    let alias = root.join("Acme Finder alias draft.pdf");
    let outside = fixture.path().join("outside.pdf");
    fs::write(&draft, b"draft").unwrap();
    fs::write(&excluded, b"excluded").unwrap();
    fs::write(&outside, b"outside").unwrap();
    fs::hard_link(&outside, &linked).unwrap();
    symlink(&outside, root.join("Acme symlink draft.pdf")).unwrap();
    fs::write(&alias, b"alias").unwrap();
    let mut finder_info = [0u8; 32];
    finder_info[8] = 0x80;
    assert!(Command::new("/usr/bin/xattr")
        .args(["-wx", "com.apple.FinderInfo", &hex(&finder_info)])
        .arg(&alias)
        .status()
        .unwrap()
        .success());

    let mut review =
        NativeReview::open_with_flags(&root, &journal, &["--exclude", "Acme private draft.pdf"]);
    let tags = review.preview["plan"]["tags"].as_array().unwrap();
    assert_eq!(tags.len(), 1);
    assert_eq!(
        tags[0]["source"],
        serde_json::json!(["Acme notes draft.pdf"])
    );
    assert!(review.preview["plan"]["skipped"]
        .as_array()
        .unwrap()
        .iter()
        .any(
            |entry| entry["source"] == serde_json::json!(["Acme Finder alias draft.pdf"])
                && entry["reason"].as_str().unwrap().contains("Finder aliases")
        ));
    let id = tags[0]["id"].clone();
    set_finder_tags(&draft, &["Newer\n6"]);
    let newer = finder_tags(&draft);
    review.approval(vec![id]);
    let batch = review.result();
    assert_eq!(batch["steps"][0]["status"], "skipped");
    assert_eq!(finder_tags(&draft), newer);
    assert!(finder_tags(&outside).is_none());
    assert!(finder_tags(&excluded).is_none());
    assert!(finder_tags(&alias).is_none());
}

#[cfg(target_os = "macos")]
#[test]
fn undo_recovers_completed_tags_and_preserves_uncertain_tag_steps() {
    let (_fixture, root, journal) = approval_fixture();
    let applying = root.join("Acme A draft.pdf");
    let completed = root.join("Acme B draft.pdf");
    let undoing = root.join("Acme C draft.pdf");
    for file in [&applying, &completed, &undoing] {
        fs::write(file, b"draft").unwrap();
    }
    let mut review = NativeReview::open(&root, &journal);
    let selected = review.preview["plan"]["tags"]
        .as_array()
        .unwrap()
        .iter()
        .map(|tag| tag["id"].clone())
        .collect();
    review.approval(selected);
    let mut batch = review.result();
    let id = batch["id"].as_str().unwrap().to_owned();
    // Simulate persisted outcomes after interruption at the metadata write.
    batch["steps"][0]["status"] = "applying".into();
    batch["steps"][2]["status"] = "undoing".into();
    fs::write(
        journal.join(format!("cleaning-{id}.batch")),
        serde_json::to_vec(&batch).unwrap(),
    )
    .unwrap();
    // The undo may have removed Review before a person added it again.
    set_finder_tags(&undoing, &["Review\n0", "Later\n2"]);
    let before_applying = finder_tags(&applying);
    let before_undoing = finder_tags(&undoing);

    let reverted = cleaning_history(&journal, Some(&id));
    assert_eq!(reverted["steps"][0]["status"], "applying");
    assert_eq!(reverted["steps"][1]["status"], "undone");
    assert_eq!(reverted["steps"][2]["status"], "undoing");
    assert_eq!(finder_tags(&applying), before_applying);
    assert!(finder_tags(&completed).is_none());
    assert_eq!(finder_tags(&undoing), before_undoing);
}

#[test]
fn reviews_an_edited_filename_before_applying_and_undoes_the_exact_move() {
    let (_fixture, root, journal) = approval_fixture();
    let mut review = NativeReview::open(&root, &journal);
    let id = review.moves()[0]["id"].clone();
    assert_eq!(
        review.moves()[0]["source"],
        serde_json::json!(["Acme proposal.docx"])
    );
    review.request_rename(&id, "Editable master.docx");
    let revised = review.next_message();
    let destination = serde_json::json!(["Acme", "Editable master.docx"]);
    assert_eq!(revised["proposed"]["destination"], destination);
    assert_eq!(
        revised["proposed"]["creates"],
        serde_json::json!([["Acme"]])
    );
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());

    review.approve_rename(&revised["id"], &id, destination);
    let batch = review.result();
    assert_eq!(
        fs::read(root.join("Acme/Editable master.docx")).unwrap(),
        b"proposal"
    );
    assert!(root.join("Acme signed.pdf").exists());
    assert!(!root.join("Acme/Acme proposal.docx").exists());

    cleaning_history(&journal, batch["id"].as_str());
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    assert!(!root.join("Acme").exists());
}

fn handoff_move_ids(review: &NativeReview) -> (Value, Value) {
    let id = |name: &str| {
        review
            .moves()
            .iter()
            .find(|item| item["source"] == serde_json::json!([name]))
            .unwrap()["id"]
            .clone()
    };
    (id("Acme approved delivery.zip"), id("Acme proposal.docx"))
}

#[test]
fn reviews_an_edited_draft_folder_and_unchanged_move_then_undoes_the_batch() {
    let (_fixture, root, journal) = approval_fixture();
    let draft = "Acme draft 2.docx";
    fs::create_dir(root.join("Acme")).unwrap();
    fs::write(root.join(draft), b"draft").unwrap();
    fs::write(root.join("scan-017.pdf"), b"ambiguous").unwrap();
    let mut review = NativeReview::open(&root, &journal);
    let move_id = |name| {
        review
            .moves()
            .iter()
            .find(|item| item["source"] == serde_json::json!([name]))
            .unwrap()["id"]
            .clone()
    };
    let draft_id = move_id(draft);
    let editable_id = move_id("Acme proposal.docx");
    let destinations = serde_json::json!([
        ["Acme", "New Drafts", draft],
        ["Acme", "Acme proposal.docx"]
    ]);
    review.request_destinations(&[
        (&draft_id, destinations[0].clone()),
        (&editable_id, destinations[1].clone()),
    ]);
    let revised = review.next_message();
    assert_eq!(revised["proposed_moves"][0]["destination"], destinations[0]);
    assert_eq!(
        revised["proposed_moves"][0]["creates"],
        serde_json::json!([["Acme", "New Drafts"]])
    );
    assert_eq!(revised["proposed_moves"][1]["destination"], destinations[1]);
    assert!(!journal.exists());
    assert!(!root.join("Acme/New Drafts").exists());
    assert_eq!(fs::read(root.join(draft)).unwrap(), b"draft");

    review.approve_renames(&revised["id"], &[&draft_id, &editable_id], &destinations);
    let batch = review.result();
    assert_eq!(batch["steps"].as_array().unwrap().len(), 3);
    assert_eq!(
        fs::read(root.join("Acme/New Drafts").join(draft)).unwrap(),
        b"draft"
    );
    assert_eq!(
        fs::read(root.join("Acme/Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    assert_eq!(fs::read(root.join("scan-017.pdf")).unwrap(), b"ambiguous");
    assert!(!root.join("Drafts").exists());

    cleaning_history(&journal, batch["id"].as_str());
    assert_eq!(fs::read(root.join(draft)).unwrap(), b"draft");
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    assert_eq!(fs::read(root.join("scan-017.pdf")).unwrap(), b"ambiguous");
    assert_eq!(fs::read_dir(root.join("Acme")).unwrap().count(), 0);
}

#[test]
fn reviews_and_undoes_selected_empty_folders_without_any_file_moves() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("empty review");
    let journal = fixture.path().join("journal");
    fs::create_dir(&root).unwrap();
    let mut review = NativeReview::open(&root, &journal);
    assert!(review.moves().is_empty());

    let requested = serde_json::json!([["Projects", "Active"], ["Projects", "Archive"]]);
    review.request_folders(serde_json::json!([]), &requested);
    let revised = review.next_message();
    let folders = serde_json::json!([
        ["Projects"],
        ["Projects", "Active"],
        ["Projects", "Archive"]
    ]);
    assert_eq!(revised["proposed_folders"], folders);
    assert!(revised["proposed_moves"].as_array().unwrap().is_empty());
    assert!(!root.join("Projects").exists());
    assert!(!journal.exists());

    review.approve_folders(&revised, &folders);
    let batch = review.result();
    let steps = batch["steps"].as_array().unwrap();
    assert_eq!(steps.len(), 3);
    for (step, path) in steps.iter().zip(folders.as_array().unwrap()) {
        assert_eq!(step["status"], "completed");
        assert_eq!(step["action"]["create"]["path"], *path);
    }
    assert!(root.join("Projects/Active").is_dir());
    assert!(root.join("Projects/Archive").is_dir());
    let undone = cleaning_history(&journal, batch["id"].as_str());
    assert!(undone["steps"]
        .as_array()
        .unwrap()
        .iter()
        .all(|step| step["status"] == "undone"));
    assert!(!root.join("Projects").exists());
}

#[test]
fn explicit_folders_require_exact_approval_and_unchanged_paths() {
    for change in ["omit folder", "new arrival", "replace parent", "cancel"] {
        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path().join("review");
        let journal = fixture.path().join("journal");
        let parent = root.join("Projects");
        fs::create_dir_all(&parent).unwrap();
        let mut review = NativeReview::open(&root, &journal);
        let folders = serde_json::json!([["Projects", "Archive"], ["Other"]]);
        review.request_folders(serde_json::json!([]), &folders);
        let revised = review.next_message();
        assert_eq!(revised["proposed_folders"], folders);

        match change {
            "omit folder" => review.approve_folders(&revised, &serde_json::json!([["Other"]])),
            "new arrival" => {
                fs::write(parent.join("Archive"), b"keep").unwrap();
                review.approve_folders(&revised, &folders);
            }
            "replace parent" => {
                fs::rename(&parent, root.join("Original")).unwrap();
                fs::create_dir(&parent).unwrap();
                review.approve_folders(&revised, &folders);
            }
            _ => drop(review.child.stdin.take()),
        }
        assert_eq!(
            review.child.wait().unwrap().success(),
            change == "cancel",
            "{change}"
        );
        assert!(!journal.exists());
        assert!(!root.join("Other").exists());
        if change == "new arrival" {
            assert_eq!(fs::read(parent.join("Archive")).unwrap(), b"keep");
        } else {
            assert!(!parent.join("Archive").exists());
        }
    }
}

#[test]
fn refuses_unsafe_explicit_folders_before_preview() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("review");
    let journal = fixture.path().join("journal");
    fs::create_dir_all(root.join("Existing")).unwrap();
    fs::create_dir(root.join("Excluded")).unwrap();
    std::os::unix::fs::symlink(fixture.path(), root.join("Link")).unwrap();
    fs::write(root.join("Occupied"), b"keep").unwrap();

    for folders in [
        serde_json::json!([[".hidden"]]),
        serde_json::json!([["Existing"]]),
        serde_json::json!([["Excluded", "Child"]]),
        serde_json::json!([["Link", "Child"]]),
        serde_json::json!([["Occupied", "Child"]]),
        serde_json::json!([["New", "Leaf"], ["new", "Other"]]),
    ] {
        let mut review = NativeReview::open_with_flags(&root, &journal, &["--exclude", "Excluded"]);
        review.request_folders(serde_json::json!([]), &folders);
        let mut output = String::new();
        std::io::BufRead::read_line(&mut review.output, &mut output).unwrap();
        assert!(output.is_empty(), "{folders}");
        assert!(!review.child.wait().unwrap().success());
    }
    assert!(!journal.exists());
    assert!(!fixture.path().join("Child").exists());
}

#[test]
fn refuses_unsafe_destination_folders_before_preview() {
    let (fixture, root, journal) = approval_fixture();
    fs::create_dir(root.join("Excluded")).unwrap();
    fs::create_dir(root.join("Occupied")).unwrap();
    fs::write(root.join("Occupied/master.docx"), b"existing").unwrap();
    symlink(fixture.path(), root.join("Outside")).unwrap();

    for component in [
        "..",
        ".",
        "",
        "Name/child",
        "/Absolute",
        "Hidden\\name",
        ".Trash",
        "Excluded",
        "Occupied",
        "Outside",
    ] {
        let mut review = NativeReview::open_with_flags(&root, &journal, &["--exclude", "excluded"]);
        let id = review.moves()[0]["id"].clone();
        review.request_destinations(&[(&id, serde_json::json!([component, "master.docx"]))]);
        // A validated edit responds before stdin closes. An invalid edit exits without a preview.
        let mut output = String::new();
        std::io::BufRead::read_line(&mut review.output, &mut output).unwrap();
        assert!(output.is_empty(), "{component:?}");
        assert!(!review.child.wait().unwrap().success(), "{component:?}");
    }
    assert!(!journal.exists());
    assert!(!fixture.path().join("master.docx").exists());
    assert_eq!(
        fs::read(root.join("Occupied/master.docx")).unwrap(),
        b"existing"
    );
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
}

#[test]
fn edited_destination_folders_require_exact_approval_and_reviewed_parents() {
    let (fixture, root, journal) = approval_fixture();
    let folder = root.join("Masters");
    fs::create_dir(&folder).unwrap();
    let destination = serde_json::json!(["Masters", "master.docx"]);
    for change in [
        "different folder",
        "replaced parent",
        "occupied destination",
    ] {
        let mut review = NativeReview::open(&root, &journal);
        let id = review.moves()[0]["id"].clone();
        review.request_destinations(&[(&id, destination.clone())]);
        let revised = review.next_message();
        let mut approval = serde_json::json!([destination]);
        match change {
            "different folder" => approval[0][0] = "Somewhere Else".into(),
            "replaced parent" => {
                fs::rename(&folder, root.join("Previous")).unwrap();
                symlink(fixture.path(), &folder).unwrap();
            }
            _ => fs::write(folder.join("master.docx"), b"new arrival").unwrap(),
        }
        review.approve_renames(&revised["id"], &[&id], &approval);
        assert!(!review.child.wait().unwrap().success(), "{change}");
        assert!(!journal.exists(), "{change}");
        assert_eq!(
            fs::read(root.join("Acme proposal.docx")).unwrap(),
            b"proposal"
        );
        if change == "replaced parent" {
            fs::remove_file(&folder).unwrap();
            fs::rename(root.join("Previous"), &folder).unwrap();
            assert!(!fixture.path().join("master.docx").exists());
        }
    }
    assert_eq!(
        fs::read(folder.join("master.docx")).unwrap(),
        b"new arrival"
    );
}

#[test]
fn edited_folders_cannot_conflict_with_other_selected_paths() {
    let (_fixture, root, journal) = approval_fixture();
    fs::write(root.join("Acme approved delivery.zip"), b"delivery").unwrap();
    let first = serde_json::json!(["Acme", "Approved"]);
    for second in [
        serde_json::json!(["Acme", "Approved"]),
        serde_json::json!(["Acme", "approved", "Master.docx"]),
    ] {
        let mut review = NativeReview::open(&root, &journal);
        let (delivery, editable) = handoff_move_ids(&review);
        review.request_destinations(&[(&delivery, first.clone()), (&editable, second)]);
        let mut output = String::new();
        std::io::BufRead::read_line(&mut review.output, &mut output).unwrap();
        assert!(output.is_empty());
        assert!(!review.child.wait().unwrap().success());
    }
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());
}

#[test]
fn reviews_two_edited_destinations_and_undoes_them_as_one_batch() {
    let (_fixture, root, journal) = approval_fixture();
    fs::write(root.join("Acme approved delivery.zip"), b"delivery").unwrap();
    let mut review = NativeReview::open(&root, &journal);
    let (delivery, editable) = handoff_move_ids(&review);
    review.request_renames(&[
        (&editable, "Editable master.docx"),
        (&delivery, "Approved delivery.zip"),
    ]);
    let revised = review.next_message();
    let destinations = serde_json::json!([
        ["Acme", "Approved delivery.zip"],
        ["Acme", "Editable master.docx"]
    ]);
    assert_eq!(revised["proposed_moves"][0]["destination"], destinations[0]);
    assert_eq!(revised["proposed_moves"][1]["destination"], destinations[1]);
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());

    review.approve_renames(&revised["id"], &[&delivery, &editable], &destinations);
    let batch = review.result();
    assert_eq!(batch["steps"].as_array().unwrap().len(), 3);
    assert_eq!(
        fs::read(root.join("Acme/Editable master.docx")).unwrap(),
        b"proposal"
    );
    assert_eq!(
        fs::read(root.join("Acme/Approved delivery.zip")).unwrap(),
        b"delivery"
    );
    assert_eq!(fs::read(root.join("Acme signed.pdf")).unwrap(), b"signed");

    cleaning_history(&journal, batch["id"].as_str());
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
    assert_eq!(
        fs::read(root.join("Acme approved delivery.zip")).unwrap(),
        b"delivery"
    );
    assert!(!root.join("Acme").exists());
}

#[test]
fn returns_a_large_rename_preview_while_the_approval_pipe_stays_open() {
    use std::os::fd::AsRawFd;
    let (_fixture, root, journal) = approval_fixture();
    for index in 0..20 {
        fs::write(root.join(format!("Acme edit {index:02}.docx")), b"editable").unwrap();
    }
    let mut review = NativeReview::open(&root, &journal);
    let filenames: Vec<_> = (0..20)
        .map(|index| format!("{} {index}.docx", "new ".repeat(58)))
        .collect();
    let edits: Vec<_> = review
        .moves()
        .iter()
        .take(20)
        .zip(&filenames)
        .map(|(step, filename)| (step["id"].clone(), filename.as_str()))
        .collect();
    let renames: Vec<_> = edits.iter().map(|(id, filename)| (id, *filename)).collect();
    review.request_renames(&renames);

    let mut output = libc::pollfd {
        fd: review.output.get_ref().as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    assert_eq!(
        unsafe { libc::poll(&mut output, 1, 5_000) },
        1,
        "Timed out while waiting for the revised plan"
    );
    let revised = review.next_message();
    assert_eq!(revised["proposed_moves"].as_array().unwrap().len(), 20);
    drop(review.child.stdin.take());
    assert!(review.child.wait().unwrap().success());
    assert!(!journal.exists());
}

#[test]
fn edited_destinations_require_the_full_live_approval_and_current_files() {
    let (_fixture, root, journal) = approval_fixture();
    let original = root.join("Acme proposal.docx");
    let delivery_file = root.join("Acme approved delivery.zip");
    fs::write(&delivery_file, b"delivery").unwrap();
    for action in ["cancel", "deselect", "change destination", "edit source"] {
        fs::write(&original, b"proposal").unwrap();
        let mut review = NativeReview::open(&root, &journal);
        let (delivery, editable) = handoff_move_ids(&review);
        review.request_renames(&[
            (&delivery, "Approved delivery.zip"),
            (&editable, "Editable master.docx"),
        ]);
        let revised = review.next_message();
        let mut destinations = serde_json::json!([
            ["Acme", "Approved delivery.zip"],
            ["Acme", "Editable master.docx"]
        ]);
        match action {
            "cancel" => drop(review.child.stdin.take()),
            "deselect" => review.approve_renames(&revised["id"], &[&delivery], &destinations),
            "change destination" => {
                destinations[1][1] = "Unreviewed.docx".into();
                review.approve_renames(&revised["id"], &[&delivery, &editable], &destinations);
            }
            _ => {
                fs::write(&original, b"edited source").unwrap();
                review.approve_renames(&revised["id"], &[&delivery, &editable], &destinations);
            }
        }
        assert_eq!(
            review.child.wait().unwrap().success(),
            action == "cancel",
            "{action}"
        );
        assert!(!journal.exists(), "{action}");
        assert!(!root.join("Acme").exists(), "{action}");
        assert!(original.exists());
        assert!(delivery_file.exists());
    }
    assert_eq!(fs::read(original).unwrap(), b"edited source");
}

#[test]
fn refuses_conflicting_or_excluded_destinations_in_a_rename_group() {
    let (_fixture, root, journal) = approval_fixture();
    fs::write(root.join("Acme approved delivery.zip"), b"delivery").unwrap();

    for filename in ["Same file", "same file"] {
        let mut review = NativeReview::open(&root, &journal);
        let (delivery, editable) = handoff_move_ids(&review);
        review.request_renames(&[(&delivery, "Same file"), (&editable, filename)]);
        drop(review.child.stdin.take());
        assert!(!review.child.wait().unwrap().success());
    }

    let mut review =
        NativeReview::open_with_flags(&root, &journal, &["--exclude", "Acme/Editable master.docx"]);
    let (delivery, editable) = handoff_move_ids(&review);
    review.request_renames(&[
        (&delivery, "Approved delivery.zip"),
        (&editable, "Editable master.docx"),
    ]);
    drop(review.child.stdin.take());
    assert!(!review.child.wait().unwrap().success());
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());
}

#[test]
fn dropping_an_edited_review_leaves_everything_in_place() {
    let (_fixture, root, journal) = approval_fixture();
    let mut review = NativeReview::open(&root, &journal);
    let id = review.moves()[0]["id"].clone();
    review.request_rename(&id, "Editable master.docx");
    drop(review.child.stdin.take());
    let revised = review.next_message();
    assert_eq!(
        revised["proposed"]["destination"],
        serde_json::json!(["Acme", "Editable master.docx"])
    );
    assert!(review.child.wait().unwrap().success());
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());
    assert!(root.join("Acme proposal.docx").exists());
}

#[test]
fn rejects_invalid_filenames_and_approval_for_an_unreviewed_destination() {
    let (_fixture, root, journal) = approval_fixture();
    for filename in [
        "",
        "..",
        ".hidden",
        "other/master.docx",
        "other\\master.docx",
        "bad\nname",
    ] {
        let mut review = NativeReview::open(&root, &journal);
        let id = review.moves()[0]["id"].clone();
        review.request_rename(&id, filename);
        drop(review.child.stdin.take());
        assert!(
            !review.child.wait().unwrap().success(),
            "accepted {filename:?}"
        );
    }
    let mut review = NativeReview::open(&root, &journal);
    let id = review.moves()[0]["id"].clone();
    review.approve_rename(
        &serde_json::json!("unknown"),
        &id,
        serde_json::json!(["Acme", "Unreviewed.docx"]),
    );
    assert!(!review.child.wait().unwrap().success());

    let mut review = NativeReview::open(&root, &journal);
    let id = review.moves()[0]["id"].clone();
    review.request_rename(&id, "Editable master.docx");
    let revised = review.next_message();
    review.approve_rename(
        &revised["id"],
        &id,
        serde_json::json!(["Acme", "Unreviewed.docx"]),
    );
    assert!(!review.child.wait().unwrap().success());

    let mut review = NativeReview::open(&root, &journal);
    let id = review.moves()[0]["id"].clone();
    review.request_rename(&id, "Editable master.docx");
    let fresh = review.next_message();
    review.approve_rename(
        &revised["id"],
        &id,
        fresh["proposed"]["destination"].clone(),
    );
    assert!(!review.child.wait().unwrap().success());

    let mut review = NativeReview::open(&root, &journal);
    let id = review.moves()[0]["id"].clone();
    let other_id = review.moves()[1]["id"].clone();
    review.request_rename(&id, "Editable master.docx");
    let revised = review.next_message();
    review.approve_rename(
        &revised["id"],
        &other_id,
        revised["proposed"]["destination"].clone(),
    );
    assert!(!review.child.wait().unwrap().success());
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());
    assert!(root.join("Acme proposal.docx").exists());
}

#[test]
fn rejects_a_source_edited_after_the_rename_review() {
    let (_fixture, root, journal) = approval_fixture();
    let mut review = NativeReview::open(&root, &journal);
    let id = review.moves()[0]["id"].clone();
    review.request_rename(&id, "Editable master.docx");
    let revised = review.next_message();
    let source = root.join("Acme proposal.docx");
    fs::write(&source, b"edited after review").unwrap();
    review.approve_rename(
        &revised["id"],
        &id,
        revised["proposed"]["destination"].clone(),
    );
    assert!(!review.child.wait().unwrap().success());
    assert_eq!(fs::read(source).unwrap(), b"edited after review");
    assert!(!root.join("Acme").exists());
    assert!(!journal.exists());
}

#[test]
fn an_excluded_destination_or_truncated_approval_leaves_no_changes() {
    use std::io::Write;
    let (_fixture, root, journal) = approval_fixture();
    let mut review =
        NativeReview::open_with_flags(&root, &journal, &["--exclude", "Acme/Editable master.docx"]);
    let id = review.moves()[0]["id"].clone();
    review.request_rename(&id, "Editable master.docx");
    drop(review.child.stdin.take());
    assert!(!review.child.wait().unwrap().success());

    let mut review = NativeReview::open(&root, &journal);
    let id = review.moves()[0]["id"].clone();
    review.request_rename(&id, "Editable master.docx");
    let revised = review.next_message();
    let mut approval = serde_json::to_vec(&serde_json::json!({
        "review_id": revised["id"], "selected": [id], "destination": revised["proposed"]["destination"]
    }))
    .unwrap();
    approval.pop();
    let mut input = review.child.stdin.take().unwrap();
    input.write_all(&approval).unwrap();
    drop(input);
    assert!(!review.child.wait().unwrap().success());
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());
    assert!(root.join("Acme proposal.docx").exists());
}

#[test]
fn rejects_rename_collisions_before_and_after_the_revised_review() {
    for occupied_at_preview in [true, false] {
        let (_fixture, root, journal) = approval_fixture();
        fs::create_dir(root.join("Acme")).unwrap();
        let occupied = root.join("Acme/Editable master.docx");
        if occupied_at_preview {
            fs::write(&occupied, b"original destination").unwrap();
        }
        let mut review = NativeReview::open(&root, &journal);
        let id = review.moves()[0]["id"].clone();
        review.request_rename(&id, "Editable master.docx");
        if occupied_at_preview {
            drop(review.child.stdin.take());
        } else {
            let revised = review.next_message();
            fs::write(&occupied, b"original destination").unwrap();
            review.approve_rename(
                &revised["id"],
                &id,
                revised["proposed"]["destination"].clone(),
            );
        }
        assert!(!review.child.wait().unwrap().success());
        assert!(!journal.exists());
        assert_eq!(fs::read(&occupied).unwrap(), b"original destination");
        assert_eq!(
            fs::read(root.join("Acme proposal.docx")).unwrap(),
            b"proposal"
        );
    }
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
#[ignore = "waits for the native review's real five-minute deadline"]
fn expires_an_unfinished_approval_without_writing_to_disk() {
    use std::io::{Read, Write};
    use std::time::{Duration, Instant};

    let (_fixture, root, journal) = approval_fixture();
    let started = Instant::now();
    let mut review = NativeReview::open(&root, &journal);
    let selected = review.moves()[0]["id"].clone();
    // Send a valid selection but keep the pipe open past expiry, without
    // completing the live approval that the worker requires.
    let input = review.child.stdin.as_mut().unwrap();
    writeln!(input, "{}", serde_json::json!({"selected": [selected]})).unwrap();
    let status = loop {
        if let Some(status) = review.child.try_wait().unwrap() {
            break status;
        }
        assert!(started.elapsed() < Duration::from_secs(310));
        std::thread::sleep(Duration::from_millis(100));
    };
    assert!(status.success());
    assert!(started.elapsed() >= Duration::from_secs(299));
    let mut output = String::new();
    review.output.read_to_string(&mut output).unwrap();
    assert!(output.is_empty());
    assert!(!journal.exists());
    assert!(!root.join("Acme").exists());
    assert_eq!(fs::read(root.join("Acme signed.pdf")).unwrap(), b"signed");
    assert_eq!(
        fs::read(root.join("Acme proposal.docx")).unwrap(),
        b"proposal"
    );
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
fn an_approved_move_requires_the_same_review_root() {
    let (fixture, root, journal) = approval_fixture();
    let mut review = NativeReview::open(&root, &journal);
    let selected = review
        .moves()
        .iter()
        .find(|step| step["source"] == serde_json::json!(["Acme proposal.docx"]))
        .unwrap()["id"]
        .clone();

    let original = fixture.path().join("original handoff");
    fs::rename(&root, &original).unwrap();
    fs::create_dir(&root).unwrap();
    let proposal = "Acme proposal.docx";
    fs::write(root.join(proposal), b"new proposal").unwrap();
    review.approval(vec![selected]);
    let result = review.result();

    let moved = result["steps"]
        .as_array()
        .unwrap()
        .iter()
        .find(|step| step["action"]["move"].is_object())
        .unwrap();
    assert_eq!(moved["status"], "skipped");
    assert_eq!(moved["message"], "An item or folder changed after review.");
    assert_eq!(fs::read(original.join(proposal)).unwrap(), b"proposal");
    assert_eq!(fs::read(root.join(proposal)).unwrap(), b"new proposal");
    assert!(!original.join("Acme").exists());
    assert!(!root.join("Acme").exists());
}

#[test]
fn restart_after_interrupt_recovers_completed_moves_and_retains_a_later_edit() {
    use std::time::{Duration, Instant};

    let (_fixture, root, journal) = approval_fixture();
    let mut files = vec![("Acme proposal.docx".to_owned(), b"proposal".to_vec())];
    for index in 0..90 {
        let name = format!("Acme working {index:03}.docx");
        let contents = format!("working copy {index}").into_bytes();
        fs::write(root.join(&name), &contents).unwrap();
        files.push((name, contents));
    }

    let mut review = NativeReview::open(&root, &journal);
    let moves: Vec<_> = files
        .iter()
        .map(|(filename, _)| {
            let proposal = review
                .moves()
                .iter()
                .find(|step| step["source"] == serde_json::json!([filename]))
                .unwrap();
            let destination = serde_json::json!(["Acme", filename]);
            assert_eq!(proposal["destination"], destination);
            serde_json::json!({"id": proposal["id"], "destination": destination})
        })
        .collect();
    let folders = serde_json::json!([["Handoff notes"]]);
    review.request_folders(moves.into(), &folders);
    let revised = review.next_message();
    assert_eq!(revised["proposed_folders"], folders);
    assert!(!root.join("Acme").exists());
    assert!(!root.join("Handoff notes").exists());
    review.approve_folders(&revised, &folders);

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

    let items = cleaning_history(&journal, None);
    assert_eq!(items.as_array().unwrap().len(), 1);
    let batch = &items[0];
    let steps = batch["steps"].as_array().unwrap();
    assert_eq!(steps.len(), files.len() + 2);
    assert!(
        steps
            .iter()
            .filter(|step| step["status"] == "completed" && step["action"]["move"].is_object())
            .count()
            >= 3
    );
    assert!(steps.iter().any(|step| step["status"] == "pending"));
    assert_eq!(fs::read(root.join("Acme signed.pdf")).unwrap(), b"signed");

    let creation_index = |folder| {
        steps
            .iter()
            .position(|step| step["action"]["create"]["path"] == serde_json::json!([folder]))
            .unwrap()
    };
    let acme = creation_index("Acme");
    let handoff_notes = creation_index("Handoff notes");
    for (index, folder) in [(acme, "Acme"), (handoff_notes, "Handoff notes")] {
        assert_eq!(steps[index]["status"], "completed");
        assert!(root.join(folder).is_dir());
    }

    let assert_location = |original: &Path, destination: &Path, contents: &[u8], moved| {
        let (present, absent) = if moved {
            (destination, original)
        } else {
            (original, destination)
        };
        assert_eq!(
            fs::read(present).unwrap(),
            contents,
            "{}",
            present.display()
        );
        assert!(!absent.exists(), "{}", absent.display());
    };
    let moves_on_disk: Vec<_> = files
        .iter()
        .map(|(filename, contents)| {
            let index = steps
                .iter()
                .position(|step| step["action"]["move"]["source"] == serde_json::json!([filename]))
                .unwrap();
            let step = &steps[index];
            assert_eq!(
                step["action"]["move"]["destination"],
                serde_json::json!(["Acme", filename])
            );
            let original = root.join(filename);
            let destination = root.join("Acme").join(filename);
            let moved = destination.exists();
            match step["status"].as_str().unwrap() {
                "completed" => assert!(moved),
                "pending" => assert!(!moved),
                "applying" => {}
                status => panic!("Unexpected status for {filename}: {status}"),
            }
            assert_location(&original, &destination, contents, moved);
            (index, original, destination, contents, moved)
        })
        .collect();

    assert_eq!(steps[moves_on_disk[0].0]["status"], "completed");
    fs::write(&edited, b"later human edit").unwrap();
    let result = cleaning_history(&journal, batch["id"].as_str());
    let restored = result["steps"].as_array().unwrap();
    assert_eq!(restored[handoff_notes]["status"], "undone");
    assert!(!root.join("Handoff notes").exists());
    assert_eq!(restored[acme]["status"], "completed");
    assert_eq!(fs::read(root.join("Acme signed.pdf")).unwrap(), b"signed");

    for (index, original, destination, contents, moved) in moves_on_disk {
        let status = steps[index]["status"].as_str().unwrap();
        let (expected_status, expected_contents, still_moved) = if destination == edited {
            assert!(restored[index]["message"].is_string());
            ("completed", b"later human edit".as_slice(), true)
        } else if status == "completed" {
            ("undone", contents.as_slice(), false)
        } else {
            (status, contents.as_slice(), moved)
        };
        assert_eq!(restored[index]["status"], expected_status);
        assert_location(&original, &destination, expected_contents, still_moved);
    }
    assert_eq!(
        cleaning_history(&journal, None),
        serde_json::json!([result])
    );
}
