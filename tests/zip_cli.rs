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
