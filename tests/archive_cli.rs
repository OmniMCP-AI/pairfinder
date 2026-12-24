#![cfg(any(target_os = "macos", target_os = "linux"))]

use serde_json::Value;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use tempfile::TempDir;

struct Fixture {
    _root: TempDir,
    source: PathBuf,
    archive: PathBuf,
    catalog: PathBuf,
    restore: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let source = root.path().join("source");
        let archive = root.path().join("archive");
        let catalog = root.path().join("catalog");
        let restore = root.path().join("restore");
        for dir in [&source, &archive, &catalog, &restore] {
            fs::create_dir(dir).unwrap();
        }
        fs::create_dir_all(source.join("Project/empty")).unwrap();
        fs::write(source.join("Project/agreement.txt"), b"signed agreement\n").unwrap();
        fs::write(source.join("draft.txt"), b"draft\n").unwrap();
        fs::write(source.join("ignore.txt"), b"outside selection\n").unwrap();
        Self {
            _root: root,
            source,
            archive,
            catalog,
            restore,
        }
    }

    fn plan(&self, action: &str) -> Command {
        let mut command = cli(action);
        command.args([&self.source, &self.archive, &self.catalog]);
        command
    }

    fn preview(&self) -> Value {
        json(
            self.plan("preview")
                .args(["Project", "draft.txt"])
                .output()
                .unwrap(),
        )
    }

    fn archive(&self, preview: &Value) -> Value {
        json(
            self.plan("create")
                .arg(preview["approval"].as_str().unwrap())
                .args(["Project", "draft.txt"])
                .output()
                .unwrap(),
        )
    }

    fn archive_one(&self) -> Value {
        let preview = json(self.plan("preview").arg("draft.txt").output().unwrap());
        json(
            self.plan("create")
                .args([preview["approval"].as_str().unwrap(), "draft.txt"])
                .output()
                .unwrap(),
        )
    }
}

fn cli(action: &str) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_pairfinder-archive"));
    command.arg(action);
    command
}

fn json(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[cfg(target_os = "macos")]
#[test]
fn rejects_an_archive_stage_with_inherited_access_before_copying() {
    let f = Fixture::new();
    assert!(Command::new("/bin/chmod")
        .args([
            "+a",
            "everyone allow list,search,read,file_inherit,directory_inherit"
        ])
        .arg(&f.archive)
        .status()
        .unwrap()
        .success());
    let preview = f.preview();
    let output = f
        .plan("create")
        .arg(preview["approval"].as_str().unwrap())
        .args(["Project", "draft.txt"])
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("extended ACL"));
    assert_eq!(fs::read_dir(&f.archive).unwrap().count(), 0);
    assert_eq!(fs::read_dir(&f.catalog).unwrap().count(), 0);
    assert_eq!(fs::read(f.source.join("draft.txt")).unwrap(), b"draft\n");
}

#[test]
fn previews_the_selected_tree_then_creates_a_new_verified_version() {
    let f = Fixture::new();
    let preview = f.preview();
    assert_eq!(
        preview["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| entry["path"].as_str().unwrap())
            .collect::<Vec<_>>(),
        [
            "Project",
            "Project/agreement.txt",
            "Project/empty",
            "draft.txt"
        ]
    );
    assert_eq!(fs::read_dir(&f.archive).unwrap().count(), 0);
    assert_eq!(fs::read_dir(&f.catalog).unwrap().count(), 0);

    let first = f.archive(&preview);
    let package = Path::new(first["package"].as_str().unwrap());
    assert_eq!(
        fs::read(package.join("files/Project/agreement.txt")).unwrap(),
        b"signed agreement\n"
    );
    assert!(package.join("files/Project/empty").is_dir());
    assert!(!package.join("files/ignore.txt").exists());
    fs::write(f.source.join("draft.txt"), b"next draft\n").unwrap();

    let second = f.archive(&f.preview());
    assert_ne!(first["id"], second["id"]);
    assert_eq!(
        fs::read(package.join("files/draft.txt")).unwrap(),
        b"draft\n"
    );
    assert_eq!(
        fs::read(f.source.join("draft.txt")).unwrap(),
        b"next draft\n"
    );
}

#[test]
fn archive_and_restore_adapters_report_cancellation_without_publication() {
    let f = Fixture::new();
    let preview = f.preview();
    let cancel = |action: &str| {
        let mut command = cli("--cancel-stdin");
        command.arg(action).stdin(Stdio::null());
        command
    };
    let created = cancel("create")
        .args([&f.source, &f.archive, &f.catalog])
        .args([
            preview["approval"].as_str().unwrap(),
            "Project",
            "draft.txt",
        ])
        .output()
        .unwrap();
    assert_eq!(json(created)["status"], "cancelled");
    assert_eq!(fs::read_dir(&f.archive).unwrap().count(), 0);
    assert_eq!(fs::read_dir(&f.catalog).unwrap().count(), 0);

    let archive = f.archive(&preview);
    let restored = cancel("restore")
        .arg(&f.catalog)
        .args([archive["id"].as_str().unwrap(), "Project"])
        .arg(&f.restore)
        .args(["Restored", "skip"])
        .output()
        .unwrap();
    assert_eq!(json(restored)["status"], "cancelled");
    assert_eq!(fs::read_dir(&f.restore).unwrap().count(), 0);
    assert_eq!(
        fs::read(f.source.join("Project/agreement.txt")).unwrap(),
        b"signed agreement\n"
    );
    let package = Path::new(archive["package"].as_str().unwrap());
    assert_eq!(
        fs::read(package.join("files/Project/agreement.txt")).unwrap(),
        b"signed agreement\n"
    );
}

#[test]
fn cancellation_after_staged_bytes_preserves_the_original_and_archive() {
    use pairfinder_core::{archive, CollisionPolicy, CopyCancelled};

    let f = Fixture::new();
    let content = vec![b'x'; 512 * 1024];
    fs::write(f.source.join("Project/agreement.txt"), &content).unwrap();
    let preview = f.preview();
    let has_staged_bytes = |folder: &Path, member: &str| {
        fs::read_dir(folder)
            .unwrap()
            .flatten()
            .any(|entry| fs::metadata(entry.path().join(member)).is_ok_and(|info| info.len() > 0))
    };
    let create = archive::create_with_cancellation(
        &f.source,
        &f.archive,
        &f.catalog,
        preview["approval"].as_str().unwrap(),
        &["Project".into(), "draft.txt".into()],
        Some(&|| has_staged_bytes(&f.archive, "files/Project/agreement.txt")),
    );
    assert!(create
        .unwrap_err()
        .get_ref()
        .is_some_and(|cause| cause.is::<CopyCancelled>()));
    assert_eq!(fs::read_dir(&f.archive).unwrap().count(), 0);
    assert_eq!(fs::read_dir(&f.catalog).unwrap().count(), 0);

    let archive = f.archive(&preview);
    let restore = archive::restore_with_cancellation(
        &f.catalog,
        archive["id"].as_str().unwrap(),
        Path::new("Project"),
        &f.restore,
        Path::new("Restored"),
        CollisionPolicy::Skip,
        Some(&|| has_staged_bytes(&f.restore, "item/agreement.txt")),
    );
    assert!(restore
        .unwrap_err()
        .get_ref()
        .is_some_and(|cause| cause.is::<CopyCancelled>()));
    assert_eq!(fs::read_dir(&f.restore).unwrap().count(), 0);
    assert_eq!(
        fs::read(f.source.join("Project/agreement.txt")).unwrap(),
        content
    );
    let package = Path::new(archive["package"].as_str().unwrap());
    assert_eq!(
        fs::read(package.join("files/Project/agreement.txt")).unwrap(),
        content
    );
}

fn failing(output: Output, message: &str) {
    assert!(
        !output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stdout)
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains(message), "{stderr}");
}

#[test]
fn a_same_volume_archive_cannot_authorize_retirement() {
    let fixture = Fixture::new();
    let receipt = fixture.archive_one();
    assert!(receipt.get("retirement").is_none());
    failing(
        review_retirement(&fixture, &receipt, "draft.txt"),
        "No retirement review is available",
    );
    assert_eq!(
        fs::read(fixture.source.join("draft.txt")).unwrap(),
        b"draft\n"
    );
}

#[test]
fn malformed_retirement_data_leaves_archive_search_and_restore_available() {
    let fixture = Fixture::new();
    let receipt = fixture.archive_one();
    let id = receipt["id"].as_str().unwrap();
    let path = fixture.catalog.join(format!("{id}.json"));
    let mut record: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    record["retirement"] = serde_json::json!("incomplete receipt");
    fs::write(path, serde_json::to_vec(&record).unwrap()).unwrap();

    let report = json(
        cli("search")
            .arg(&fixture.catalog)
            .arg("draft.txt")
            .output()
            .unwrap(),
    );
    assert_eq!(report["matches"][0]["path"], "draft.txt");
    assert_eq!(report["matches"][0]["retirement_available"], false);
    failing(
        review_retirement(&fixture, &receipt, "draft.txt"),
        "No retirement review is available",
    );
    let restored = json(restore(
        &fixture,
        &receipt,
        "draft.txt",
        "draft.txt",
        "skip",
    ));
    assert_eq!(restored["status"], "restored");
    assert_eq!(
        fs::read(fixture.restore.join("draft.txt")).unwrap(),
        b"draft\n"
    );
}

fn external_archive_mount() -> TempDir {
    tempfile::tempdir_in(std::env::var_os("PAIRFINDER_ARCHIVE_TEST_VOLUME").unwrap()).unwrap()
}

fn recovery_root(fixture: &Fixture) -> TempDir {
    tempfile::Builder::new()
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(fixture._root.path())
        .unwrap()
}

fn retire(recovery: &Path, receipt: &Value) -> Command {
    let mut command = cli("retire");
    command
        .arg(recovery)
        .arg(receipt["retirement"].as_str().unwrap());
    command
}

fn review_retirement(fixture: &Fixture, archive: &Value, item: &str) -> Output {
    cli("review-retirement")
        .arg(&fixture.catalog)
        .args([archive["id"].as_str().unwrap(), item])
        .output()
        .unwrap()
}

fn recovery_command(recovery: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_pairfinder-recovery"));
    command.arg(recovery);
    command
}

#[test]
#[ignore = "requires PAIRFINDER_ARCHIVE_TEST_VOLUME on a separate writable volume"]
fn an_independent_archive_can_be_retired_to_recovery_and_restored() {
    let mut fixture = Fixture::new();
    let external = external_archive_mount();
    fixture.archive = external.path().canonicalize().unwrap();
    let recovery = recovery_root(&fixture);
    let original = fixture.source.join("draft.txt").canonicalize().unwrap();
    let receipt = fixture.archive_one();
    assert_eq!(fs::read(&original).unwrap(), b"draft\n");
    let package = Path::new(receipt["package"].as_str().unwrap());
    let results = json(
        cli("search")
            .arg(&fixture.catalog)
            .arg("draft.txt")
            .output()
            .unwrap(),
    );
    assert_eq!(results["matches"][0]["retirement_available"], true);
    let reviewed = json(review_retirement(&fixture, &receipt, "draft.txt"));
    assert_eq!(reviewed["retirement_original"], original.to_str().unwrap());
    assert_eq!(reviewed["package"], receipt["package"]);
    assert_eq!(fs::read(&original).unwrap(), b"draft\n");
    assert_eq!(fs::read_dir(recovery.path()).unwrap().count(), 0);
    let cancelled = cli("--cancel-stdin")
        .arg("retire")
        .arg(recovery.path())
        .arg(receipt["retirement"].as_str().unwrap())
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert_eq!(json(cancelled)["status"], "cancelled");
    assert_eq!(fs::read(&original).unwrap(), b"draft\n");
    assert_eq!(fs::read_dir(recovery.path()).unwrap().count(), 0);

    let retired = json(retire(recovery.path(), &reviewed).output().unwrap());
    assert!(!original.exists());
    assert_eq!(
        fs::read(package.join("files/draft.txt")).unwrap(),
        b"draft\n"
    );
    let items = json(
        recovery_command(recovery.path())
            .arg("list")
            .output()
            .unwrap(),
    );
    assert_eq!(items[0]["original_path"], original.to_str().unwrap());
    assert_eq!(items[0]["id"], retired["id"]);
    let restore_original = || {
        recovery_command(recovery.path())
            .arg("restore")
            .arg(retired["id"].as_str().unwrap())
            .arg(&original)
            .output()
            .unwrap()
    };
    fs::write(&original, b"new draft\n").unwrap();
    assert!(!restore_original().status.success());
    assert_eq!(fs::read(&original).unwrap(), b"new draft\n");
    fs::remove_file(&original).unwrap();
    json(restore_original());
    assert_eq!(fs::read(&original).unwrap(), b"draft\n");
}

#[test]
#[ignore = "requires PAIRFINDER_ARCHIVE_TEST_VOLUME on a separate writable volume"]
fn cancellation_during_retirement_reverification_leaves_recovery_empty() {
    use pairfinder_core::{archive::Retirement, recovery::Recovery, CopyCancelled};
    use std::cell::Cell;

    let mut fixture = Fixture::new();
    let external = external_archive_mount();
    fixture.archive = external.path().canonicalize().unwrap();
    let recovery = recovery_root(&fixture);
    let store = Recovery::open(recovery.path()).unwrap();
    let original = fixture.source.join("draft.txt");
    let content = vec![b'x'; 512 * 1024];
    fs::write(&original, &content).unwrap();
    let receipt = fixture.archive_one();
    let archived = Path::new(receipt["package"].as_str().unwrap()).join("files/draft.txt");
    let approval: Retirement =
        serde_json::from_str(receipt["retirement"].as_str().unwrap()).unwrap();

    let checks_after_receipt = Cell::new(0);
    let error = approval
        .retire_with_cancellation(
            &store,
            Some(&|| {
                if fs::read_dir(recovery.path()).unwrap().next().is_none() {
                    return false;
                }
                // Let reverification begin after Recovery writes its receipt.
                checks_after_receipt.set(checks_after_receipt.get() + 1);
                checks_after_receipt.get() >= 3
            }),
        )
        .unwrap_err();
    assert!(error
        .get_ref()
        .is_some_and(|cause| cause.is::<CopyCancelled>()));
    assert_eq!(fs::read(&original).unwrap(), content);
    assert_eq!(fs::read(&archived).unwrap(), content);
    assert_eq!(fs::read_dir(recovery.path()).unwrap().count(), 0);
}

#[test]
#[ignore = "requires PAIRFINDER_ARCHIVE_TEST_VOLUME on a separate writable volume"]
fn retirement_preserves_the_original_after_verification_or_permission_failures() {
    let external = external_archive_mount();
    for failure in [
        "disconnected",
        "missing catalog",
        "missing manifest",
        "corrupt copy",
        "replaced copy",
        "changed original",
        "replaced original",
        "nonprivate Recovery",
    ] {
        let mut fixture = Fixture::new();
        let recovery = recovery_root(&fixture);
        let archive_folder = tempfile::tempdir_in(external.path()).unwrap();
        fixture.archive = archive_folder.path().canonicalize().unwrap();
        let original = fixture.source.join("draft.txt");
        let receipt = fixture.archive_one();
        let reviewed = json(review_retirement(&fixture, &receipt, "draft.txt"));
        let package = Path::new(receipt["package"].as_str().unwrap());
        let copy = package.join("files/draft.txt");
        let mut expected = &b"draft\n"[..];
        match failure {
            "disconnected" => {
                fs::rename(&fixture.archive, external.path().join("offline")).unwrap()
            }
            "missing catalog" => {
                let id = receipt["id"].as_str().unwrap();
                fs::remove_file(fixture.catalog.join(format!("{id}.json"))).unwrap();
            }
            "missing manifest" => fs::remove_file(package.join("manifest.json")).unwrap(),
            "corrupt copy" => fs::write(&copy, b"wrong\n").unwrap(),
            "replaced copy" => {
                fs::rename(&copy, copy.with_extension("previous")).unwrap();
                fs::write(&copy, expected).unwrap();
            }
            "changed original" => {
                expected = b"newer\n";
                fs::write(&original, expected).unwrap();
            }
            "replaced original" => {
                fs::rename(&original, original.with_extension("previous")).unwrap();
                fs::write(&original, expected).unwrap();
            }
            "nonprivate Recovery" => {
                fs::set_permissions(recovery.path(), fs::Permissions::from_mode(0o755)).unwrap();
            }
            _ => unreachable!(),
        }
        let output = retire(recovery.path(), &reviewed).output().unwrap();
        assert!(
            !output.status.success(),
            "retirement was allowed after {failure}"
        );
        assert_eq!(fs::read(&original).unwrap(), expected, "{failure}");
        assert_eq!(
            fs::read_dir(recovery.path()).unwrap().count(),
            0,
            "{failure}"
        );
    }
}

#[test]
fn archives_only_the_file_from_the_cleaning_review_and_its_parent_paths() {
    let f = Fixture::new();
    let name = "Project/draft v1.pdf";
    let original = f.source.join(name);
    fs::write(&original, b"older draft\n").unwrap();
    fs::write(f.source.join("Project signed.pdf"), b"signed record\n").unwrap();
    fs::write(f.source.join("Project proposal.docx"), b"editable master\n").unwrap();
    let report = json(
        Command::new(env!("CARGO_BIN_EXE_pairfinder-cleaning"))
            .arg(&f.source)
            .output()
            .unwrap(),
    );
    let candidate = report["entries"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["path"] == serde_json::json!(["Project", "draft v1.pdf"]))
        .unwrap();
    assert_eq!(candidate["status"], "archive_candidate");
    let checked = serde_json::json!({
        "root_identity": report["root_identity"],
        "preview_stamp": candidate["preview_stamp"],
        "size": candidate["size"],
    })
    .to_string();

    let preview = json(
        f.plan("preview-file")
            .args([name, &checked])
            .output()
            .unwrap(),
    );
    assert_eq!(preview["entries"].as_array().unwrap().len(), 2);
    assert_eq!(preview["entries"][0]["path"], "Project");
    assert_eq!(preview["entries"][1]["path"], name);
    assert_eq!(fs::read_dir(&f.archive).unwrap().count(), 0);
    assert_eq!(fs::read_dir(&f.catalog).unwrap().count(), 0);

    let create = || {
        f.plan("create-file")
            .args([preview["approval"].as_str().unwrap(), name, &checked])
            .output()
            .unwrap()
    };
    let archive = json(create());
    let package = Path::new(archive["package"].as_str().unwrap());
    assert_eq!(
        fs::read(package.join("files").join(name)).unwrap(),
        b"older draft\n"
    );
    assert!(!package.join("files/Project/agreement.txt").exists());
    assert!(!package.join("files/Project/empty").exists());
    assert_eq!(fs::read(&original).unwrap(), b"older draft\n");

    let moved = f.source.with_file_name("former source");
    fs::rename(&f.source, &moved).unwrap();
    std::os::unix::fs::symlink(&moved, &f.source).unwrap();
    failing(create(), "Review the folder again");
    fs::remove_file(&f.source).unwrap();
    fs::rename(moved, &f.source).unwrap();

    fs::rename(&original, f.source.join("Project/former draft.pdf")).unwrap();
    fs::write(&original, b"older draft\n").unwrap();
    failing(create(), "Review the folder again");
    failing(
        f.plan("preview-file")
            .args([name, &checked])
            .output()
            .unwrap(),
        "Review the folder again",
    );
    assert_eq!(fs::read_dir(&f.archive).unwrap().count(), 1);
    assert_eq!(fs::read_dir(&f.catalog).unwrap().count(), 1);
}

fn restore(f: &Fixture, archive: &Value, path: &str, name: &str, policy: &str) -> Output {
    cli("restore")
        .arg(&f.catalog)
        .arg(archive["id"].as_str().unwrap())
        .arg(path)
        .arg(&f.restore)
        .args([name, policy])
        .output()
        .unwrap()
}

#[test]
fn searches_offline_and_restores_files_and_subtrees_without_replacement() {
    let f = Fixture::new();
    let archive = f.archive(&f.preview());
    let offline = f.archive.with_file_name("disconnected");
    fs::rename(&f.archive, &offline).unwrap();

    let search = json(
        cli("search")
            .arg(&f.catalog)
            .arg("AGREEMENT")
            .output()
            .unwrap(),
    );
    let matches = search["matches"].as_array().unwrap();
    assert_eq!(matches.len(), 1);
    assert_eq!(matches[0]["id"], archive["id"]);
    assert_eq!(matches[0]["path"], "Project/agreement.txt");
    failing(
        restore(&f, &archive, "Project", "Project", "skip"),
        "Reconnect the archive",
    );
    assert_eq!(fs::read_dir(&f.restore).unwrap().count(), 0);

    fs::rename(offline, &f.archive).unwrap();
    fs::write(f.restore.join("agreement.txt"), b"newer local agreement").unwrap();
    let conflict = json(restore(
        &f,
        &archive,
        "Project/agreement.txt",
        "agreement.txt",
        "skip",
    ));
    assert_eq!(conflict["status"], "conflict");
    let file = json(restore(
        &f,
        &archive,
        "Project/agreement.txt",
        "agreement.txt",
        "keep-both",
    ));
    assert_eq!(file["status"], "restored");
    assert!(file["path"]
        .as_str()
        .unwrap()
        .ends_with("/agreement (2).txt"));
    assert_eq!(
        fs::read(f.restore.join("agreement.txt")).unwrap(),
        b"newer local agreement"
    );
    assert_eq!(
        fs::read(f.restore.join("agreement (2).txt")).unwrap(),
        b"signed agreement\n"
    );

    let subtree = json(restore(&f, &archive, "Project", "Project", "skip"));
    assert_eq!(subtree["status"], "restored");
    assert_eq!(
        fs::read(f.restore.join("Project/agreement.txt")).unwrap(),
        b"signed agreement\n"
    );
    assert!(f.restore.join("Project/empty").is_dir());
}

#[test]
fn restores_a_subtree_to_a_folder_containing_the_catalog_and_archive() {
    let mut f = Fixture::new();
    let archive = f.archive(&f.preview());
    // Like Home on macOS, this destination contains the catalog below it.
    f.restore = f._root.path().to_owned();
    let existing = f.restore.join("Project");
    fs::create_dir(&existing).unwrap();
    fs::write(existing.join("agreement.txt"), b"newer local agreement").unwrap();

    let conflict = json(restore(&f, &archive, "Project", "Project", "skip"));
    assert_eq!(conflict["status"], "conflict");
    let restored = json(restore(&f, &archive, "Project", "Project", "keep-both"));
    assert_eq!(restored["status"], "restored");
    assert!(restored["path"].as_str().unwrap().ends_with("/Project (2)"));
    assert!(f.restore.join("Project (2)/empty").is_dir());
    assert_eq!(
        fs::read(f.restore.join("Project (2)/agreement.txt")).unwrap(),
        b"signed agreement\n"
    );
    assert_eq!(
        fs::read(existing.join("agreement.txt")).unwrap(),
        b"newer local agreement"
    );
    assert_eq!(
        fs::read(f.source.join("Project/agreement.txt")).unwrap(),
        b"signed agreement\n"
    );

    let package = Path::new(archive["package"].as_str().unwrap());
    for protected in [f.catalog.clone(), package.to_owned()] {
        f.restore = protected;
        failing(
            restore(&f, &archive, "Project", "Project", "keep-both"),
            "Choose a restore folder outside the archive package and local catalog",
        );
        assert!(!f.restore.join("Project").exists());
    }
}

#[test]
fn missing_verification_data_and_corrupt_content_fail_closed() {
    let f = Fixture::new();
    let archive = f.archive(&f.preview());
    let package = Path::new(archive["package"].as_str().unwrap());
    let manifest = package.join("manifest.json");
    let bytes = fs::read(&manifest).unwrap();
    fs::remove_file(&manifest).unwrap();
    failing(
        restore(&f, &archive, "Project", "Project", "skip"),
        "Archive verification data unavailable",
    );

    fs::write(manifest, bytes).unwrap();
    fs::write(
        package.join("files/Project/agreement.txt"),
        b"broken agreement\n",
    )
    .unwrap();
    failing(
        restore(&f, &archive, "Project", "Project", "skip"),
        "Content verification failed",
    );
    assert_eq!(fs::read_dir(&f.restore).unwrap().count(), 0);
    assert_eq!(
        fs::read(f.source.join("Project/agreement.txt")).unwrap(),
        b"signed agreement\n"
    );
    assert_eq!(fs::read(f.source.join("draft.txt")).unwrap(), b"draft\n");
}

#[test]
fn changed_content_or_destination_requires_a_new_preview() {
    let f = Fixture::new();
    let preview = f.preview();
    let approval = preview["approval"].as_str().unwrap();
    fs::write(f.source.join("draft.txt"), b"v2!!!\n").unwrap();
    failing(
        f.plan("create")
            .arg(approval)
            .args(["Project", "draft.txt"])
            .output()
            .unwrap(),
        "Review a new preview",
    );
    assert_eq!(fs::read_dir(&f.archive).unwrap().count(), 0);

    let approval = f.preview();
    let approval = approval["approval"].as_str().unwrap();
    fs::rename(&f.archive, f.archive.with_file_name("original disk")).unwrap();
    fs::create_dir(&f.archive).unwrap();
    failing(
        f.plan("create")
            .arg(approval)
            .args(["Project", "draft.txt"])
            .output()
            .unwrap(),
        "Review a new preview",
    );
    assert_eq!(fs::read_dir(&f.archive).unwrap().count(), 0);
    assert_eq!(fs::read_dir(&f.catalog).unwrap().count(), 0);
}

#[test]
fn rejects_overlapping_destinations_and_links() {
    let f = Fixture::new();
    let nested = f.source.join("Project/empty");
    let alias = f.archive.join("alias");
    std::os::unix::fs::symlink(nested, &alias).unwrap();
    failing(
        cli("preview")
            .arg(&f.source)
            .arg(alias)
            .arg(&f.catalog)
            .arg("Project")
            .output()
            .unwrap(),
        "overlaps",
    );
    std::os::unix::fs::symlink(f.archive.join("elsewhere"), f.source.join("Project/link")).unwrap();
    failing(
        f.plan("preview").arg("Project").output().unwrap(),
        "Links and special files",
    );
    assert_eq!(fs::read_dir(&f.catalog).unwrap().count(), 0);
}
