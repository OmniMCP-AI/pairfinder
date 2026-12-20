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
