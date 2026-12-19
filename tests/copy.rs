#![cfg(unix)]

use pairfinder_core::{copy_file, CollisionPolicy, CopyOutcome};
use std::fs;

#[test]
fn failed_publication_cleans_up_staging() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source");
    fs::write(&source, b"contents")?;
    let invalid_destination = tree.path().join("x".repeat(1024));
    assert!(copy_file(&source, invalid_destination, CollisionPolicy::Skip).is_err());
    assert_eq!(fs::read_dir(tree.path())?.count(), 1);
    assert_eq!(fs::read(source)?, b"contents");
    Ok(())
}

#[cfg(unix)]
#[test]
fn staging_is_in_a_private_directory_and_cleaned_up() -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source");
    let destination_dir = tree.path().join("destination");
    fs::create_dir(&destination_dir)?;
    fs::File::create(&source)?.set_len(128 * 1024 * 1024)?;
    let done = Arc::new(AtomicBool::new(false));
    let worker_done = done.clone();
    let worker_destination = destination_dir.join("copy");
    let worker = std::thread::spawn(move || {
        let result = copy_file(source, worker_destination, CollisionPolicy::Skip);
        worker_done.store(true, Ordering::Release);
        result
    });
    let mut observed = false;
    let mut isolated = true;
    while !done.load(Ordering::Acquire) {
        for entry in fs::read_dir(&destination_dir)? {
            let entry = entry?;
            if entry.file_name() == "copy" {
                continue;
            }
            if let Ok(metadata) = entry.metadata() {
                observed = true;
                isolated &= metadata.is_dir() && metadata.permissions().mode() & 0o077 == 0;
            }
        }
        std::thread::yield_now();
    }
    worker.join().unwrap()?;
    assert!(observed, "copy completed before staging could be observed");
    assert!(
        isolated,
        "staging must be inside an owner-private directory"
    );
    assert_eq!(fs::read_dir(destination_dir)?.count(), 1);
    Ok(())
}

#[test]
fn simultaneous_copies_keep_both_without_leaving_staging_files() -> std::io::Result<()> {
    use std::sync::{Arc, Barrier};
    let tree = tempfile::tempdir()?;
    let first_source = tree.path().join("first");
    let second_source = tree.path().join("second");
    let destination = tree.path().join("report.txt");
    fs::write(&first_source, b"first")?;
    fs::write(&second_source, b"second")?;
    fs::write(&destination, b"existing")?;
    let barrier = Arc::new(Barrier::new(3));
    let handles: Vec<_> = [first_source, second_source]
        .into_iter()
        .map(|source| {
            let barrier = barrier.clone();
            let destination = destination.clone();
            std::thread::spawn(move || {
                barrier.wait();
                copy_file(source, destination, CollisionPolicy::KeepBoth)
            })
        })
        .collect();
    barrier.wait();
    let mut contents = Vec::new();
    for handle in handles {
        match handle.join().unwrap()? {
            CopyOutcome::Copied(path) => contents.push(fs::read(path)?),
            CopyOutcome::Skipped(_) => panic!("keep both unexpectedly skipped"),
        }
    }
    contents.sort();
    assert_eq!(contents, vec![b"first".to_vec(), b"second".to_vec()]);
    assert_eq!(fs::read(destination)?, b"existing");
    assert_eq!(fs::read_dir(tree.path())?.count(), 5);
    Ok(())
}

#[test]
fn copies_a_file_without_changing_the_source() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source.txt");
    let destination = tree.path().join("copy.txt");
    fs::write(&source, b"contents")?;
    assert_eq!(
        copy_file(&source, &destination, CollisionPolicy::Skip)?,
        CopyOutcome::Copied(destination.clone())
    );
    assert_eq!(fs::read(&source)?, b"contents");
    assert_eq!(fs::read(destination)?, b"contents");
    Ok(())
}

#[test]
fn collisions_skip_or_keep_both_without_changing_existing_files() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source");
    let destination = tree.path().join("report.txt");
    let second = tree.path().join("report (2).txt");
    fs::write(&source, b"new")?;
    fs::write(&destination, b"old")?;
    fs::write(&second, b"older")?;
    assert_eq!(
        copy_file(&source, &destination, CollisionPolicy::Skip)?,
        CopyOutcome::Skipped(destination.clone())
    );
    let third = tree.path().join("report (3).txt");
    assert_eq!(
        copy_file(&source, &destination, CollisionPolicy::KeepBoth)?,
        CopyOutcome::Copied(third.clone())
    );
    assert_eq!(fs::read(destination)?, b"old");
    assert_eq!(fs::read(second)?, b"older");
    assert_eq!(fs::read(third)?, b"new");
    assert_eq!(fs::read_dir(tree.path())?.count(), 4);
    Ok(())
}

#[cfg(unix)]
#[test]
fn rejects_symlink_sources_and_preserves_dangling_destination_links() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source");
    let link = tree.path().join("link");
    let destination = tree.path().join("destination");
    fs::write(&source, b"source")?;
    symlink(&source, &link)?;
    symlink("missing", &destination)?;
    assert!(copy_file(&link, &destination, CollisionPolicy::KeepBoth).is_err());
    assert_eq!(
        copy_file(&source, &destination, CollisionPolicy::Skip)?,
        CopyOutcome::Skipped(destination.clone())
    );
    assert_eq!(
        fs::read_link(destination)?,
        std::path::PathBuf::from("missing")
    );
    Ok(())
}
