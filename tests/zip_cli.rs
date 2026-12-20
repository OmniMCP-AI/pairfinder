use serde_json::Value;
use std::fs::{self, File};
use std::io::Write;
use std::path::Path;
use std::process::{Command, Output};
use zip::{write::SimpleFileOptions, CompressionMethod, DateTime, ZipWriter};

fn run(path: &Path, command: &str, extra: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_pairfinder-zip"))
        .arg(command)
        .arg(path)
        .args(extra)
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

fn fixture(path: &Path) {
    let mut archive = ZipWriter::new(File::create(path).unwrap());
    let options = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .last_modified_time(DateTime::from_date_and_time(2025, 3, 8, 9, 30, 22).unwrap());
    archive.add_directory("folder/", options).unwrap();
    archive.start_file("folder/notes.txt", options).unwrap();
    archive.write_all(b"delivery notes\n").unwrap();
    archive.start_file("reference.bin", options).unwrap();
    archive.write_all(&[0xff, 0x00]).unwrap();
    archive.finish().unwrap();
}

#[test]
fn lists_zip_members_with_metadata_without_writing_files() {
    let dir = tempfile::tempdir().unwrap();
    let archive = dir.path().join("delivery.zip");
    fixture(&archive);
    let original = fs::read(&archive).unwrap();

    let listing = json(run(&archive, "list", &[]));
    let entries = listing["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 3);
    assert_eq!(entries[0]["name"], "folder/");
    assert_eq!(entries[0]["kind"], "folder");
    assert_eq!(entries[1]["name"], "folder/notes.txt");
    assert_eq!(entries[1]["size"], 15);
    assert_eq!(entries[1]["modified"], "2025-03-08 09:30:22");
    assert_eq!(fs::read(&archive).unwrap(), original);
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[test]
fn previews_only_the_selected_text_member_in_memory() {
    let dir = tempfile::tempdir().unwrap();
    let archive = dir.path().join("delivery.zip");
    fixture(&archive);
    let listing = json(run(&archive, "list", &[]));
    let revision = listing["revision"].as_str().unwrap();
    let id = listing["entries"][1]["id"].as_u64().unwrap().to_string();

    assert_eq!(
        json(run(&archive, "preview", &[revision, &id])),
        "delivery notes\n"
    );
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[test]
fn declines_a_binary_preview_and_a_stale_selection() {
    let dir = tempfile::tempdir().unwrap();
    let archive = dir.path().join("delivery.zip");
    fixture(&archive);
    let listing = json(run(&archive, "list", &[]));
    let revision = listing["revision"].as_str().unwrap();
    let id = listing["entries"][2]["id"].as_u64().unwrap().to_string();
    let binary = run(&archive, "preview", &[revision, &id]);
    assert!(!binary.status.success());
    assert!(binary.stdout.is_empty());
    assert!(String::from_utf8_lossy(&binary.stderr).contains("UTF-8 plain text"));

    let replacement = dir.path().join("replacement.zip");
    fixture(&replacement);
    fs::remove_file(&archive).unwrap();
    fs::rename(&replacement, &archive).unwrap();
    let stale = run(&archive, "preview", &[revision, "1"]);
    assert!(!stale.status.success());
    assert!(stale.stdout.is_empty());
    assert!(String::from_utf8_lossy(&stale.stderr).contains("ZIP file changed"));
}

#[test]
fn reports_a_corrupt_zip_and_emits_no_listing() {
    let dir = tempfile::tempdir().unwrap();
    let archive = dir.path().join("damaged.zip");
    fixture(&archive);
    let file = fs::OpenOptions::new().write(true).open(&archive).unwrap();
    file.set_len(file.metadata().unwrap().len() - 16).unwrap();

    let output = run(&archive, "list", &[]);
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8_lossy(&output.stderr).contains("Invalid or corrupt ZIP"));
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn export(archive: &Path, revision: &str, id: &str, destination: &Path, journal: &Path) -> Output {
    use std::os::unix::fs::MetadataExt;
    let folder = fs::metadata(destination.parent().unwrap()).unwrap();
    let folder_id = format!("{}:{}", folder.dev(), folder.ino());
    run(
        archive,
        "export",
        &[
            revision,
            id,
            destination.to_str().unwrap(),
            &folder_id,
            journal.to_str().unwrap(),
        ],
    )
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn history_command(journal: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_pairfinder-fileops"))
        .arg("--journal")
        .arg(journal)
        .args(args)
        .output()
        .unwrap()
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn exports_only_the_reviewed_binary_member_and_can_undo_it_without_the_archive() {
    use std::os::unix::fs::DirBuilderExt;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let archive = root.join("delivery.zip");
    fixture(&archive);
    let original = fs::read(&archive).unwrap();
    let output = root.join("output");
    fs::create_dir(&output).unwrap();
    let journal = root.join("history");
    let destination = output.join("chosen.bin");
    let listing = json(run(&archive, "list", &[]));
    let revision = listing["revision"].as_str().unwrap();

    assert_eq!(
        json(export(&archive, revision, "2", &destination, &journal))["status"],
        "exported"
    );
    assert_eq!(fs::read(&destination).unwrap(), [0xff, 0x00]);
    assert_eq!(fs::read_dir(&output).unwrap().count(), 1);
    assert_eq!(fs::read(&archive).unwrap(), original);

    let history = json(history_command(&journal, &["history"]));
    let items = history.as_array().unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["status"], "ready");
    assert_eq!(items[0]["source"], archive.to_str().unwrap());
    assert_eq!(items[0]["requires_recovery"], true);
    fs::rename(&archive, root.join("moved.zip")).unwrap();
    let recovery = root.join("recovery");
    fs::DirBuilder::new().mode(0o700).create(&recovery).unwrap();
    let undo = json(history_command(
        &journal,
        &[
            "undo",
            items[0]["id"].as_str().unwrap(),
            recovery.to_str().unwrap(),
        ],
    ));
    assert_eq!(undo["status"], "undone");
    assert!(!destination.exists());
    assert_eq!(fs::read(root.join("moved.zip")).unwrap(), original);
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn refuses_overwrite_and_stale_archive_or_folder_review() {
    use std::os::unix::fs::{symlink, MetadataExt};
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let archive = root.join("delivery.zip");
    fixture(&archive);
    let original = fs::read(&archive).unwrap();
    let output = root.join("output");
    fs::create_dir(&output).unwrap();
    let journal = root.join("history");
    let destination = output.join("notes.txt");
    let listing = json(run(&archive, "list", &[]));
    let revision = listing["revision"].as_str().unwrap();

    fs::write(&destination, b"existing").unwrap();
    let occupied = export(&archive, revision, "1", &destination, &journal);
    assert!(!occupied.status.success());
    assert!(String::from_utf8_lossy(&occupied.stderr).contains("already exists"));
    assert_eq!(fs::read(&destination).unwrap(), b"existing");
    fs::remove_file(&destination).unwrap();
    symlink(&archive, &destination).unwrap();
    assert!(!export(&archive, revision, "1", &destination, &journal)
        .status
        .success());
    assert_eq!(fs::read_link(&destination).unwrap(), archive);
    assert_eq!(fs::read(&archive).unwrap(), original);
    fs::remove_file(&destination).unwrap();

    let folder = fs::metadata(&output).unwrap();
    let folder_id = format!("{}:{}", folder.dev(), folder.ino());
    fs::rename(&output, root.join("old-output")).unwrap();
    fs::create_dir(&output).unwrap();
    let moved = run(
        &archive,
        "export",
        &[
            revision,
            "1",
            destination.to_str().unwrap(),
            &folder_id,
            journal.to_str().unwrap(),
        ],
    );
    assert!(!moved.status.success());
    assert!(String::from_utf8_lossy(&moved.stderr).contains("destination folder changed"));

    let replacement = root.join("replacement.zip");
    fixture(&replacement);
    fs::rename(&replacement, &archive).unwrap();
    let stale = export(&archive, revision, "1", &destination, &journal);
    assert!(!stale.status.success());
    assert!(String::from_utf8_lossy(&stale.stderr).contains("ZIP file changed"));
    assert_eq!(fs::read_dir(output).unwrap().count(), 0);
    assert_eq!(fs::read_dir(root.join("old-output")).unwrap().count(), 0);
    assert_eq!(
        json(history_command(&journal, &["history"])),
        serde_json::json!([])
    );
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn refuses_ambiguous_unsafe_oversized_and_corrupt_members() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let archive = root.join("delivery.zip");
    let mut zip = ZipWriter::new(File::create(&archive).unwrap());
    let options = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
    zip.start_file("first.txt", options).unwrap();
    zip.write_all(b"first").unwrap();
    zip.start_file("other.txt", options).unwrap();
    zip.write_all(b"other").unwrap();
    zip.start_file("../escape.txt", options).unwrap();
    zip.write_all(b"outside").unwrap();
    zip.add_symlink("shortcut", "first.txt", options).unwrap();
    zip.start_file("damaged.bin", options).unwrap();
    zip.write_all(b"original member data").unwrap();
    let deflated = options.compression_method(CompressionMethod::Deflated);
    zip.start_file("large.bin", deflated).unwrap();
    let mut bytes = std::io::Read::take(std::io::repeat(0), 16 * 1024 * 1024 + 1);
    std::io::copy(&mut bytes, &mut zip).unwrap();
    zip.finish().unwrap();
    let mut bytes = fs::read(&archive).unwrap();
    // Give two distinct central and local entries the same name, without changing offsets.
    for offset in 0..bytes.len() - b"other.txt".len() {
        if bytes[offset..].starts_with(b"other.txt") {
            bytes[offset..offset + b"other.txt".len()].copy_from_slice(b"first.txt");
        }
    }
    let damaged = bytes
        .windows(b"original member data".len())
        .position(|window| window == b"original member data")
        .unwrap();
    bytes[damaged] ^= 1;
    fs::write(&archive, bytes).unwrap();
    let output = root.join("output");
    fs::create_dir(&output).unwrap();
    let journal = root.join("history");
    let destination = output.join("copy");
    let listing = json(run(&archive, "list", &[]));
    let revision = listing["revision"].as_str().unwrap();

    for (id, issue) in [
        (0, "Duplicate"),
        (1, "Duplicate"),
        (2, "unsafe path"),
        (3, "regular ZIP members"),
        (5, "16 MiB"),
    ] {
        assert!(listing["entries"][id]["export_unavailable"]
            .as_str()
            .unwrap()
            .contains(issue));
        let refusal = export(&archive, revision, &id.to_string(), &destination, &journal);
        assert!(!refusal.status.success());
        assert!(String::from_utf8_lossy(&refusal.stderr).contains(issue));
    }
    let corrupt = export(&archive, revision, "4", &destination, &journal);
    assert!(!corrupt.status.success());
    assert!(String::from_utf8_lossy(&corrupt.stderr).contains("Invalid checksum"));
    assert_eq!(fs::read_dir(output).unwrap().count(), 0);
    assert!(!root.join("escape.txt").exists());
    assert_eq!(
        json(history_command(&journal, &["history"])),
        serde_json::json!([])
    );
}
