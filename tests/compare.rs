#![cfg(unix)]

use pairfinder_core::{compare_directories, CompareOptions, CompareStatus};
use std::fs::{self, File, FileTimes};
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::time::{Duration, UNIX_EPOCH};

#[test]
fn equal_metadata_does_not_hide_different_bytes() -> std::io::Result<()> {
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    let timestamp = UNIX_EPOCH + Duration::from_secs(1_600_000_000);
    for (root, bytes) in [(left.path(), b"abc"), (right.path(), b"xyz")] {
        let path = root.join("file");
        fs::write(&path, bytes)?;
        File::options()
            .write(true)
            .open(path)?
            .set_times(FileTimes::new().set_modified(timestamp))?;
    }
    let cancel = AtomicBool::new(false);
    let mut options = CompareOptions::default();
    let result = compare_directories(left.path(), right.path(), &options, &cancel);
    assert_eq!(result.entries[0].status, CompareStatus::Unverified);
    options.verify_contents = true;
    let result = compare_directories(left.path(), right.path(), &options, &cancel);
    assert_eq!(result.entries[0].status, CompareStatus::Differs);
    assert!(result.complete);
    Ok(())
}

#[test]
fn verification_checks_content_even_with_different_timestamps() -> std::io::Result<()> {
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    let base = UNIX_EPOCH + Duration::from_secs(1_600_000_000);
    let options = CompareOptions {
        verify_contents: true,
        ..Default::default()
    };
    let cancel = AtomicBool::new(false);
    for right_bytes in [b"abc", b"xyz"] {
        for (left_time, right_time) in [
            (base, base + Duration::from_secs(3)),
            (base + Duration::from_secs(3), base),
        ] {
            for (root, bytes, time) in [
                (left.path(), b"abc", left_time),
                (right.path(), right_bytes, right_time),
            ] {
                let path = root.join("file");
                fs::write(&path, bytes)?;
                File::options()
                    .write(true)
                    .open(path)?
                    .set_times(FileTimes::new().set_modified(time))?;
            }
            let result = compare_directories(left.path(), right.path(), &options, &cancel);
            assert_eq!(
                result.entries[0].status,
                if right_bytes == b"abc" {
                    CompareStatus::Equal
                } else {
                    CompareStatus::Differs
                }
            );
            assert!(result.complete);
            assert_eq!(fs::read(left.path().join("file"))?, b"abc");
            assert_eq!(fs::read(right.path().join("file"))?, right_bytes);
        }
    }
    Ok(())
}

#[test]
fn verifies_data_past_the_first_read_buffer() -> std::io::Result<()> {
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    let data = vec![b'x'; 256 * 1024 + 1];
    fs::write(left.path().join("file"), &data)?;
    fs::write(right.path().join("file"), &data)?;
    let options = CompareOptions {
        verify_contents: true,
        ..Default::default()
    };
    let cancel = AtomicBool::new(false);
    let compare = || compare_directories(left.path(), right.path(), &options, &cancel);
    assert_eq!(compare().entries[0].status, CompareStatus::Equal);
    let mut revised = data;
    *revised.last_mut().unwrap() = b'y';
    fs::write(right.path().join("file"), revised)?;
    assert_eq!(compare().entries[0].status, CompareStatus::Differs);
    Ok(())
}

#[test]
fn recursive_comparison_reports_nested_changes_and_exclusions() -> std::io::Result<()> {
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    for root in [left.path(), right.path()] {
        fs::create_dir(root.join("folder"))?;
    }
    fs::write(left.path().join("folder/only"), b"x")?;
    let cancel = AtomicBool::new(false);
    let mut options = CompareOptions::default();
    let result = compare_directories(left.path(), right.path(), &options, &cancel);
    assert_eq!(result.entries[0].status, CompareStatus::Uninspected);
    assert!(!result.complete);
    options.recursive = true;
    let result = compare_directories(left.path(), right.path(), &options, &cancel);
    assert!(result
        .entries
        .iter()
        .any(|e| e.path == std::path::Path::new("folder/only")
            && e.status == CompareStatus::UniqueLeft));
    options.exclusions.push("folder".into());
    let result = compare_directories(left.path(), right.path(), &options, &cancel);
    assert_eq!(result.entries[0].status, CompareStatus::Excluded);
    assert!(!result.complete);
    Ok(())
}

#[test]
fn incomplete_listing_does_not_claim_uniqueness_and_cancellation_is_explicit() -> std::io::Result<()>
{
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    fs::write(left.path().join("only"), b"x")?;
    let cancel = AtomicBool::new(false);
    let result = compare_directories(
        left.path(),
        right.path().join("missing"),
        &CompareOptions::default(),
        &cancel,
    );
    assert_eq!(result.entries[0].status, CompareStatus::Unavailable);
    assert!(!result.errors.is_empty());
    assert!(!result.complete);
    cancel.store(true, Ordering::Relaxed);
    let result = compare_directories(
        left.path(),
        right.path(),
        &CompareOptions::default(),
        &cancel,
    );
    assert!(result.cancelled);
    assert!(!result.complete);
    assert!(result.entries.is_empty());
    Ok(())
}

#[test]
fn timestamp_tolerance_and_size_mismatch_are_explicit() -> std::io::Result<()> {
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    let base = UNIX_EPOCH + Duration::from_secs(1_600_000_000);
    for (root, timestamp) in [
        (left.path(), base + Duration::from_secs(3)),
        (right.path(), base),
    ] {
        let path = root.join("file");
        fs::write(&path, b"abc")?;
        File::options()
            .write(true)
            .open(path)?
            .set_times(FileTimes::new().set_modified(timestamp))?;
    }
    let cancel = AtomicBool::new(false);
    let mut options = CompareOptions::default();
    assert_eq!(
        compare_directories(left.path(), right.path(), &options, &cancel).entries[0].status,
        CompareStatus::Newer
    );
    options.timestamp_tolerance = Duration::from_secs(3);
    assert_eq!(
        compare_directories(left.path(), right.path(), &options, &cancel).entries[0].status,
        CompareStatus::Unverified
    );
    fs::write(right.path().join("file"), b"longer")?;
    assert_eq!(
        compare_directories(left.path(), right.path(), &options, &cancel).entries[0].status,
        CompareStatus::Differs
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn dangling_links_are_uninspected_without_following_them() -> std::io::Result<()> {
    use std::os::unix::fs::symlink;
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    symlink("missing", left.path().join("link"))?;
    symlink("missing", right.path().join("link"))?;
    let options = CompareOptions {
        recursive: true,
        verify_contents: true,
        ..Default::default()
    };
    let result = compare_directories(left.path(), right.path(), &options, &AtomicBool::new(false));
    assert_eq!(result.entries[0].status, CompareStatus::Uninspected);
    assert!(!result.complete);
    assert!(result.errors.is_empty());
    Ok(())
}

#[cfg(unix)]
#[test]
fn inaccessible_subtree_reports_error_and_partial_results() -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    struct Restore(std::path::PathBuf, fs::Permissions);
    impl Drop for Restore {
        fn drop(&mut self) {
            let _ = fs::set_permissions(&self.0, self.1.clone());
        }
    }
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    for root in [left.path(), right.path()] {
        fs::create_dir(root.join("locked"))?;
    }
    fs::write(left.path().join("locked/only"), b"x")?;
    let locked = right.path().join("locked");
    let _restore = Restore(locked.clone(), fs::metadata(&locked)?.permissions());
    fs::set_permissions(&locked, fs::Permissions::from_mode(0))?;
    let options = CompareOptions {
        recursive: true,
        ..Default::default()
    };
    let result = compare_directories(left.path(), right.path(), &options, &AtomicBool::new(false));
    assert_eq!(result.entries[0].status, CompareStatus::Unavailable);
    assert_eq!(result.entries[1].status, CompareStatus::Unavailable);
    assert!(!result.errors.is_empty());
    assert!(!result.complete);
    Ok(())
}
