#![cfg(not(unix))]

use pairfinder_core::{compare_directories, CompareOptions};
use std::sync::atomic::AtomicBool;

#[test]
fn unsupported_platform_reports_an_incomplete_result() -> std::io::Result<()> {
    let left = tempfile::tempdir()?;
    let right = tempfile::tempdir()?;
    let result = compare_directories(
        left.path(),
        right.path(),
        &CompareOptions::default(),
        &AtomicBool::new(false),
    );
    assert!(!result.complete);
    assert!(result.entries.is_empty());
    assert_eq!(result.errors.len(), 1);
    assert_eq!(
        result.errors[0].error.kind(),
        std::io::ErrorKind::Unsupported
    );
    Ok(())
}
