#![cfg(unix)]

use pairfinder_core::folder_query::{find, inspect};
use std::ffi::OsStr;
use std::fs::{self, FileTimes};
use std::io;
use std::os::unix::fs::symlink;
use std::time::{Duration, UNIX_EPOCH};

#[test]
fn searches_metadata_with_exclusive_date_boundary_and_excludes_links() -> io::Result<()> {
    let fixture = tempfile::tempdir()?;
    let root = fixture.path().join("Selected Files");
    let nested = root.join("Receipts");
    fs::create_dir_all(&nested)?;
    for (name, modified) in [
        ("Invoice beginning.pdf", 100),
        ("Invoice end.pdf", 200),
        ("Notes.txt", 150),
    ] {
        let path = nested.join(name);
        fs::write(&path, name)?;
        fs::File::open(&path)?
            .set_times(FileTimes::new().set_modified(UNIX_EPOCH + Duration::from_secs(modified)))?;
    }
    fs::write(fixture.path().join("Invoice outside.pdf"), "outside")?;
    symlink(fixture.path(), root.join("outside directory"))?;
    symlink(
        nested.join("Invoice beginning.pdf"),
        root.join("Invoice link.pdf"),
    )?;
    let result = find(&root, "invoice", Some(100..200))?;
    assert_eq!(result.files.len(), 1);
    assert_eq!(result.files[0].path, b"Receipts/Invoice beginning.pdf");
    assert_eq!(result.files[0].modified, 100);
    assert_eq!(result.skipped, 2);
    assert!(!result.limited);
    assert_eq!(
        fs::read_to_string(nested.join("Invoice beginning.pdf"))?,
        "Invoice beginning.pdf"
    );
    Ok(())
}

#[test]
fn inspects_only_selected_regular_files_and_caps_results() -> io::Result<()> {
    let root = tempfile::tempdir()?;
    for index in 0..151 {
        fs::write(root.path().join(format!("invoice {index}.pdf")), "invoice")?;
    }
    let result = find(root.path(), "invoice", None)?;
    assert!(result.limited);
    assert_eq!(result.files.len(), 150);
    assert_eq!(
        inspect(root.path(), OsStr::new("invoice 0.pdf"))?.logical_bytes,
        7
    );
    symlink("invoice 0.pdf", root.path().join("link"))?;
    for invalid in [".", "../ungranted", "invoice 0.pdf/", "link"] {
        assert!(inspect(root.path(), OsStr::new(invalid)).is_err());
    }
    Ok(())
}
