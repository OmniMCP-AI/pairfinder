use pairfinder_core::{list_directory, EntryKind};

#[test]
fn streaming_listing_delivers_entries_before_returning() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    std::fs::write(tree.path().join("one"), b"1")?;
    std::fs::write(tree.path().join("two"), b"2")?;
    let mut seen = Vec::new();
    let error = pairfinder_core::visit_directory(tree.path(), |entry| {
        seen.push(entry.path);
        Err(std::io::Error::other("stop"))
    })
    .unwrap_err();
    assert_eq!(error.to_string(), "stop");
    assert_eq!(seen.len(), 1);
    Ok(())
}
use std::fs::{self, File, FileTimes};
use std::time::{Duration, UNIX_EPOCH};

#[test]
fn lists_ordered_paths_and_metadata() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let file = tree.path().join("z.txt");
    fs::write(&file, b"hello")?;
    let modified = UNIX_EPOCH + Duration::from_secs(1_600_000_000);
    File::options()
        .write(true)
        .open(&file)?
        .set_times(FileTimes::new().set_modified(modified))?;
    let directory = tree.path().join("a-folder");
    fs::create_dir(&directory)?;

    let entries = list_directory(tree.path())?;
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0].path, directory);
    assert_eq!(
        entries[0].metadata.as_ref().unwrap().kind,
        EntryKind::Directory
    );
    assert_eq!(entries[1].path, file);
    let metadata = entries[1].metadata.as_ref().unwrap();
    assert_eq!(metadata.kind, EntryKind::File);
    assert_eq!(metadata.size, 5);
    assert_eq!(metadata.modified, modified);
    Ok(())
}

#[test]
fn reports_a_missing_directory() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let error = list_directory(tree.path().join("missing")).unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
    Ok(())
}

#[cfg(unix)]
#[test]
fn reports_an_unreadable_directory() -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;

    struct Restore(std::path::PathBuf, fs::Permissions);
    impl Drop for Restore {
        fn drop(&mut self) {
            let _ = fs::set_permissions(&self.0, self.1.clone());
        }
    }

    let tree = tempfile::tempdir()?;
    let locked = tree.path().join("locked");
    fs::create_dir(&locked)?;
    let permissions = fs::metadata(&locked)?.permissions();
    let _restore = Restore(locked.clone(), permissions);
    fs::set_permissions(&locked, fs::Permissions::from_mode(0))?;
    let result = list_directory(&locked);
    assert_eq!(
        result.unwrap_err().kind(),
        std::io::ErrorKind::PermissionDenied
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn lists_a_dangling_symlink_without_following_it() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;

    let tree = tempfile::tempdir()?;
    let link = tree.path().join("link");
    symlink("missing", &link)?;
    let entries = list_directory(tree.path())?;
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].path, link);
    assert_eq!(
        entries[0].metadata.as_ref().unwrap().kind,
        EntryKind::Symlink
    );
    Ok(())
}
