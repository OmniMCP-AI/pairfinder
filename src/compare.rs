use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, Metadata};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// Paths in exclusions are relative to the compared roots. Links are never followed during traversal.
#[derive(Debug, Default)]
pub struct CompareOptions {
    pub recursive: bool,
    pub verify_contents: bool,
    pub timestamp_tolerance: Duration,
    pub exclusions: Vec<PathBuf>,
}

/// Newer and Older describe the left file relative to the right file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompareStatus {
    UniqueLeft,
    UniqueRight,
    Newer,
    Older,
    Differs,
    Unverified,
    Equal,
    Uninspected,
    Scanned,
    Excluded,
    Unavailable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompareSide {
    Left,
    Right,
}

#[derive(Debug)]
pub struct CompareEntry {
    pub path: PathBuf,
    pub status: CompareStatus,
}

#[derive(Debug)]
pub struct CompareError {
    pub path: PathBuf,
    pub side: CompareSide,
    pub error: io::Error,
}

/// A complete result has no cancelled, excluded, uninspected, or unavailable entries.
/// Individual file comparisons can still be unverified when byte checking is disabled.
#[derive(Debug, Default)]
pub struct CompareResult {
    pub entries: Vec<CompareEntry>,
    pub errors: Vec<CompareError>,
    pub cancelled: bool,
    pub complete: bool,
}

/// Compare directory entries without writing. Results reflect a live, non-atomic view of the trees.
pub fn compare_directories(
    left: impl AsRef<Path>,
    right: impl AsRef<Path>,
    options: &CompareOptions,
    cancel: &AtomicBool,
) -> CompareResult {
    let mut result = CompareResult::default();
    scan(
        left.as_ref(),
        right.as_ref(),
        Path::new(""),
        options,
        cancel,
        &mut result,
    );
    result.cancelled = cancel.load(Ordering::Relaxed);
    result.complete = !result.cancelled
        && result.errors.is_empty()
        && !result.entries.iter().any(|entry| {
            matches!(
                entry.status,
                CompareStatus::Excluded | CompareStatus::Uninspected | CompareStatus::Unavailable
            )
        });
    result
}

fn listing(
    root: &Path,
    relative: &Path,
    side: CompareSide,
    cancel: &AtomicBool,
    result: &mut CompareResult,
) -> (BTreeSet<std::ffi::OsString>, bool) {
    let mut names = BTreeSet::new();
    let mut complete = true;
    match fs::read_dir(root.join(relative)) {
        Ok(entries) => {
            for entry in entries {
                if cancel.load(Ordering::Relaxed) {
                    complete = false;
                    break;
                }
                match entry {
                    Ok(entry) => {
                        names.insert(entry.file_name());
                    }
                    Err(error) => {
                        complete = false;
                        result.errors.push(CompareError {
                            path: relative.to_path_buf(),
                            side,
                            error,
                        });
                    }
                }
            }
        }
        Err(error) => {
            complete = false;
            result.errors.push(CompareError {
                path: relative.to_path_buf(),
                side,
                error,
            });
        }
    }
    (names, complete)
}

fn scan(
    left: &Path,
    right: &Path,
    relative: &Path,
    options: &CompareOptions,
    cancel: &AtomicBool,
    result: &mut CompareResult,
) {
    if cancel.load(Ordering::Relaxed) {
        return;
    }
    let (left_names, left_complete) = listing(left, relative, CompareSide::Left, cancel, result);
    let (right_names, right_complete) =
        listing(right, relative, CompareSide::Right, cancel, result);
    let mut names = BTreeMap::new();
    for name in left_names {
        names.entry(name).or_insert((false, false)).0 = true;
    }
    for name in right_names {
        names.entry(name).or_insert((false, false)).1 = true;
    }
    for (name, (has_left, has_right)) in names {
        if cancel.load(Ordering::Relaxed) {
            break;
        }
        let path = relative.join(name);
        let mut descend = false;
        let status = if options
            .exclusions
            .iter()
            .any(|excluded| path.starts_with(excluded))
        {
            CompareStatus::Excluded
        } else if !has_right {
            if right_complete {
                CompareStatus::UniqueLeft
            } else {
                CompareStatus::Unavailable
            }
        } else if !has_left {
            if left_complete {
                CompareStatus::UniqueRight
            } else {
                CompareStatus::Unavailable
            }
        } else {
            let l = metadata(left, &path, CompareSide::Left, result);
            let r = metadata(right, &path, CompareSide::Right, result);
            match (l, r) {
                (Some(l), Some(r)) => {
                    if l.file_type() != r.file_type() {
                        CompareStatus::Differs
                    } else if l.is_dir() {
                        descend = options.recursive;
                        if descend {
                            CompareStatus::Scanned
                        } else {
                            CompareStatus::Uninspected
                        }
                    } else if !l.is_file() {
                        CompareStatus::Uninspected
                    } else if l.len() != r.len() {
                        CompareStatus::Differs
                    } else {
                        match (l.modified(), r.modified()) {
                            (Ok(lm), Ok(rm)) => {
                                if lm
                                    .duration_since(rm)
                                    .is_ok_and(|d| d > options.timestamp_tolerance)
                                {
                                    CompareStatus::Newer
                                } else if rm
                                    .duration_since(lm)
                                    .is_ok_and(|d| d > options.timestamp_tolerance)
                                {
                                    CompareStatus::Older
                                } else if options.verify_contents {
                                    match equal_bytes(&left.join(&path), &right.join(&path), cancel)
                                    {
                                        Ok(Some(true)) => CompareStatus::Equal,
                                        Ok(Some(false)) => CompareStatus::Differs,
                                        Ok(None) => CompareStatus::Unverified,
                                        Err((side, error)) => {
                                            result.errors.push(CompareError {
                                                path: path.clone(),
                                                side,
                                                error,
                                            });
                                            CompareStatus::Unavailable
                                        }
                                    }
                                } else {
                                    CompareStatus::Unverified
                                }
                            }
                            (l, r) => {
                                for (side, item) in
                                    [(CompareSide::Left, l), (CompareSide::Right, r)]
                                {
                                    if let Err(error) = item {
                                        result.errors.push(CompareError {
                                            path: path.clone(),
                                            side,
                                            error,
                                        });
                                    }
                                }
                                CompareStatus::Unavailable
                            }
                        }
                    }
                }
                _ => CompareStatus::Unavailable,
            }
        };
        let index = result.entries.len();
        result.entries.push(CompareEntry {
            path: path.clone(),
            status,
        });
        if descend {
            let previous_errors = result.errors.len();
            scan(left, right, &path, options, cancel, result);
            if result.errors.len() != previous_errors || cancel.load(Ordering::Relaxed) {
                result.entries[index].status = CompareStatus::Unavailable;
            }
        }
    }
}

fn metadata(
    root: &Path,
    path: &Path,
    side: CompareSide,
    result: &mut CompareResult,
) -> Option<Metadata> {
    match fs::symlink_metadata(root.join(path)) {
        Ok(metadata) => Some(metadata),
        Err(error) => {
            result.errors.push(CompareError {
                path: path.to_path_buf(),
                side,
                error,
            });
            None
        }
    }
}

fn equal_bytes(
    left: &Path,
    right: &Path,
    cancel: &AtomicBool,
) -> Result<Option<bool>, (CompareSide, io::Error)> {
    let mut l = File::open(left).map_err(|e| (CompareSide::Left, e))?;
    let mut r = File::open(right).map_err(|e| (CompareSide::Right, e))?;
    let mut a = [0; 65536];
    let mut b = [0; 65536];
    loop {
        if cancel.load(Ordering::Relaxed) {
            return Ok(None);
        }
        let n = l.read(&mut a).map_err(|e| (CompareSide::Left, e))?;
        let mut used = 0;
        while used < n {
            let count = r
                .read(&mut b[used..n])
                .map_err(|e| (CompareSide::Right, e))?;
            if count == 0 {
                return Ok(Some(false));
            }
            used += count;
        }
        if a[..n] != b[..n] {
            return Ok(Some(false));
        }
        if n == 0 {
            return Ok(Some(
                r.read(&mut b[..1]).map_err(|e| (CompareSide::Right, e))? == 0,
            ));
        }
    }
}
