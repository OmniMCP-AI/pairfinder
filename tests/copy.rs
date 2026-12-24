#![cfg(unix)]

use pairfinder_core::{
    copy_file, copy_file_with_cancellation, CollisionPolicy, CopyCancelled, CopyOutcome,
};
use std::fs;

#[test]
fn cancelling_during_staging_clears_the_partial_copy() -> std::io::Result<()> {
    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source");
    let target = tree.path().join("destination");
    fs::create_dir(&target)?;
    let contents = vec![42u8; 4 * 1024 * 1024];
    fs::write(&source, &contents)?;
    let destination = target.join("copy");

    let partial_copy_written = || {
        fs::read_dir(&target)
            .unwrap()
            .filter_map(Result::ok)
            .any(|entry| {
                fs::read_dir(entry.path()).is_ok_and(|mut staged| {
                    staged.any(|file| {
                        file.unwrap().metadata().is_ok_and(|metadata| {
                            (1..contents.len() as u64).contains(&metadata.len())
                        })
                    })
                })
            })
    };
    let error = copy_file_with_cancellation(
        &source,
        &destination,
        CollisionPolicy::Skip,
        Some(&partial_copy_written),
    )
    .unwrap_err();
    assert!(error
        .get_ref()
        .is_some_and(|error| error.is::<CopyCancelled>()));
    assert_eq!(fs::read_dir(&target)?.count(), 0);
    assert_eq!(fs::read(&source)?, contents);
    Ok(())
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn cancelling_before_publication_discards_the_pending_undo_record() -> std::io::Result<()> {
    use pairfinder_core::operation_journal::{OperationJournal, OperationStatus};

    let tree = tempfile::tempdir()?;
    let root = tree.path().canonicalize()?;
    let source = root.join("source");
    let destination = root.join("destination");
    fs::write(&source, b"original")?;
    let journal = OperationJournal::open(&root.join("history"))?;

    let pending_record_exists = || !journal.items().unwrap().is_empty();
    let error = journal
        .copy_file_with_cancellation(
            &source,
            &destination,
            CollisionPolicy::Skip,
            Some(&pending_record_exists),
        )
        .unwrap_err();
    assert!(error
        .get_ref()
        .is_some_and(|error| error.is::<CopyCancelled>()));
    assert!(journal.items()?.is_empty());
    assert_eq!(fs::read_dir(&root)?.count(), 2);
    assert_eq!(fs::read(&source)?, b"original");

    let already_published = || destination.exists();
    assert_eq!(
        journal.copy_file_with_cancellation(
            &source,
            &destination,
            CollisionPolicy::Skip,
            Some(&already_published),
        )?,
        CopyOutcome::Copied(destination.clone())
    );
    assert_eq!(fs::read(&destination)?, b"original");
    assert_eq!(journal.items()?[0].status, OperationStatus::Ready);
    Ok(())
}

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

#[cfg(target_os = "macos")]
#[test]
fn copy_keeps_native_extended_attributes() -> std::io::Result<()> {
    use std::os::fd::AsRawFd;

    let tree = tempfile::tempdir()?;
    let source = tree.path().join("source.txt");
    let destination = tree.path().join("copy.txt");
    fs::write(&source, b"contents")?;
    let attributes = [
        (
            c"com.apple.quarantine",
            b"0001;00000000;PairFinderTest;".as_slice(),
        ),
        (c"org.pairfinder.test.note", b"retained".as_slice()),
    ];
    let original = fs::File::open(&source)?;
    for (name, value) in attributes {
        let result = unsafe {
            libc::fsetxattr(
                original.as_raw_fd(),
                name.as_ptr(),
                value.as_ptr().cast(),
                value.len(),
                0,
                0,
            )
        };
        if result < 0 {
            return Err(std::io::Error::last_os_error());
        }
    }

    copy_file_with_cancellation(
        &source,
        &destination,
        CollisionPolicy::Skip,
        Some(&|| false),
    )?;
    let copied = fs::File::open(destination)?;
    for (name, expected) in attributes {
        let mut bytes = [0; 256];
        let size = unsafe {
            libc::fgetxattr(
                copied.as_raw_fd(),
                name.as_ptr(),
                bytes.as_mut_ptr().cast(),
                bytes.len(),
                0,
                0,
            )
        };
        if size < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let value = &bytes[..size as usize];
        if name == c"com.apple.quarantine" {
            let flags = value.split(|&byte| byte == b';').next().unwrap();
            let flags = u16::from_str_radix(std::str::from_utf8(flags).unwrap(), 16).unwrap();
            assert_ne!(flags & 1, 0);
        } else {
            assert_eq!(value, expected);
        }
    }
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
