use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// Paths in exclusions are relative to the compared roots.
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
    VerificationUnsupported,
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
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub reviewed_copy: Option<Result<crate::reviewed_copy::ReviewedCopy, io::Error>>,
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub reviewed_replacements: Vec<crate::reviewed_copy::ReviewedCopy>,
}

#[derive(Debug)]
pub struct CompareError {
    pub path: PathBuf,
    pub side: CompareSide,
    pub error: io::Error,
}

/// A complete result has no cancelled, excluded, uninspected, unavailable, or unsupported entries.
/// Individual file comparisons can still be unverified when byte checking is disabled.
#[derive(Debug, Default)]
pub struct CompareResult {
    pub entries: Vec<CompareEntry>,
    pub errors: Vec<CompareError>,
    pub cancelled: bool,
    pub complete: bool,
}

/// Compare directory entries without writing. Results reflect a live, non-atomic view of the trees.
/// Child links are never followed. Root path ancestors are resolved by the operating system.
/// Content verification on Unix reads matching regular files opened relative to pinned directories.
/// Use it for trusted filesystem trees. Files that change during the read are reported as unavailable.
pub fn compare_directories(
    left: impl AsRef<Path>,
    right: impl AsRef<Path>,
    options: &CompareOptions,
    cancel: &AtomicBool,
) -> CompareResult {
    platform::compare(left.as_ref(), right.as_ref(), options, cancel, false)
}

/// Compare folders and capture copy evidence for reviewed regular files.
pub fn review_directory_copies(
    left: impl AsRef<Path>,
    right: impl AsRef<Path>,
    options: &CompareOptions,
    cancel: &AtomicBool,
) -> CompareResult {
    platform::compare(left.as_ref(), right.as_ref(), options, cancel, true)
}

#[cfg(target_os = "macos")]
pub fn recheck_saved_pair(
    pair: &crate::reviewed_copy::SavedCopyPair,
    options: &CompareOptions,
    cancel: &AtomicBool,
) -> io::Result<CompareResult> {
    platform::recheck_pair(pair, options, cancel)
}

#[cfg(not(unix))]
mod platform {
    use super::*;
    pub fn compare(
        _: &Path,
        _: &Path,
        _: &CompareOptions,
        cancel: &AtomicBool,
        _: bool,
    ) -> CompareResult {
        CompareResult {
            errors: vec![CompareError {
                path: PathBuf::new(),
                side: CompareSide::Left,
                error: io::Error::new(
                    io::ErrorKind::Unsupported,
                    "safe directory comparison is unavailable on this platform",
                ),
            }],
            cancelled: cancel.load(Ordering::Relaxed),
            ..Default::default()
        }
    }
}

#[cfg(unix)]
mod platform {
    use super::*;
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    use crate::reviewed_copy::{CopyDirection, ReviewRoot, ReviewedCopy};
    use rustix::fd::OwnedFd;
    use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
    use std::collections::{BTreeMap, BTreeSet};
    use std::ffi::{OsStr, OsString};
    use std::fs::File;
    use std::io::Read;
    use std::os::unix::ffi::OsStrExt;

    fn record(
        result: &mut CompareResult,
        path: &Path,
        side: CompareSide,
        error: impl Into<io::Error>,
    ) {
        result.errors.push(CompareError {
            path: path.to_path_buf(),
            side,
            error: error.into(),
        });
    }

    fn root(path: &Path, side: CompareSide, result: &mut CompareResult) -> Option<OwnedFd> {
        match fs::open(
            path,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        ) {
            Ok(fd) => Some(fd),
            Err(error) => {
                record(result, Path::new(""), side, error);
                None
            }
        }
    }

    pub fn compare(
        left: &Path,
        right: &Path,
        options: &CompareOptions,
        cancel: &AtomicBool,
        _capture_copies: bool,
    ) -> CompareResult {
        let mut result = CompareResult::default();
        if !cancel.load(Ordering::Relaxed) {
            let left_fd = root(left, CompareSide::Left, &mut result);
            let right_fd = root(right, CompareSide::Right, &mut result);
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            let review_roots = (|| {
                if !_capture_copies {
                    return None;
                }
                Some((
                    ReviewRoot::new(left, left_fd.as_ref()?).ok()?,
                    ReviewRoot::new(right, right_fd.as_ref()?).ok()?,
                ))
            })();
            scan(
                left_fd.as_ref(),
                right_fd.as_ref(),
                Path::new(""),
                options,
                cancel,
                &mut result,
                None,
                #[cfg(any(target_os = "macos", target_os = "linux"))]
                review_roots.as_ref(),
            );
        }
        finish(result, cancel)
    }

    #[cfg(target_os = "macos")]
    pub fn recheck_pair(
        pair: &crate::reviewed_copy::SavedCopyPair,
        options: &CompareOptions,
        cancel: &AtomicBool,
    ) -> io::Result<CompareResult> {
        let (left, right) = pair.open()?;
        let (left_path, right_path) = pair.paths();
        let roots = (
            ReviewRoot::new(left_path, &left)?,
            ReviewRoot::new(right_path, &right)?,
        );
        let devices = (fs::fstat(&left)?.st_dev, fs::fstat(&right)?.st_dev);
        let mut result = CompareResult::default();
        scan(
            Some(&left),
            Some(&right),
            Path::new(""),
            options,
            cancel,
            &mut result,
            Some((devices.0 as u64, devices.1 as u64)),
            Some(&roots),
        );
        pair.check_locations()?;
        Ok(finish(result, cancel))
    }

    fn finish(mut result: CompareResult, cancel: &AtomicBool) -> CompareResult {
        result.cancelled = cancel.load(Ordering::Relaxed);
        result.complete = !result.cancelled
            && result.errors.is_empty()
            && !result.entries.iter().any(|e| {
                matches!(
                    e.status,
                    CompareStatus::Excluded
                        | CompareStatus::Uninspected
                        | CompareStatus::Unavailable
                        | CompareStatus::VerificationUnsupported
                )
            });
        result
    }

    fn listing(
        dir: Option<&OwnedFd>,
        path: &Path,
        side: CompareSide,
        cancel: &AtomicBool,
        result: &mut CompareResult,
    ) -> (BTreeSet<OsString>, bool) {
        let mut names = BTreeSet::new();
        let Some(dir) = dir else {
            return (names, false);
        };
        let mut reader = match Dir::read_from(dir) {
            Ok(reader) => reader,
            Err(error) => {
                record(result, path, side, error);
                return (names, false);
            }
        };
        while let Some(entry) = reader.read() {
            if cancel.load(Ordering::Relaxed) {
                return (names, false);
            }
            match entry {
                Ok(entry) => {
                    let name = entry.file_name().to_bytes();
                    if name != b"." && name != b".." {
                        names.insert(OsStr::from_bytes(name).to_os_string());
                    }
                }
                Err(error) => {
                    record(result, path, side, error);
                    return (names, false);
                }
            }
        }
        (names, true)
    }

    fn stat(
        dir: &OwnedFd,
        name: &OsStr,
        path: &Path,
        side: CompareSide,
        result: &mut CompareResult,
    ) -> Option<fs::Stat> {
        match fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(stat) => Some(stat),
            Err(error) => {
                record(result, path, side, error);
                None
            }
        }
    }

    fn child(
        dir: &OwnedFd,
        name: &OsStr,
        path: &Path,
        side: CompareSide,
        result: &mut CompareResult,
    ) -> Option<OwnedFd> {
        match fs::openat(
            dir,
            name,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        ) {
            Ok(fd) => Some(fd),
            Err(error) => {
                record(result, path, side, error);
                None
            }
        }
    }

    fn same_file_state(first: &fs::Stat, second: &fs::Stat) -> bool {
        first.st_dev == second.st_dev
            && first.st_ino == second.st_ino
            && first.st_mode == second.st_mode
            && first.st_size == second.st_size
            && first.st_mtime == second.st_mtime
            && first.st_mtime_nsec == second.st_mtime_nsec
            && first.st_ctime == second.st_ctime
            && first.st_ctime_nsec == second.st_ctime_nsec
    }

    fn open_regular(dir: &OwnedFd, name: &OsStr, expected: &fs::Stat) -> io::Result<File> {
        let current = fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW)?;
        if FileType::from_raw_mode(current.st_mode) != FileType::RegularFile
            || !same_file_state(expected, &current)
        {
            return Err(io::Error::other("file changed before verification"));
        }
        let fd = fs::openat(
            dir,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        let actual = fs::fstat(&fd)?;
        if FileType::from_raw_mode(actual.st_mode) != FileType::RegularFile
            || !same_file_state(expected, &actual)
        {
            return Err(io::Error::other("file changed before verification"));
        }
        Ok(File::from(fd))
    }

    struct FilePair<'a> {
        left: (&'a OwnedFd, &'a fs::Stat),
        right: (&'a OwnedFd, &'a fs::Stat),
        name: &'a OsStr,
    }

    fn verify_contents(
        pair: FilePair<'_>,
        cancel: &AtomicBool,
    ) -> Result<CompareStatus, (CompareSide, io::Error)> {
        let (left_dir, left_stat) = pair.left;
        let (right_dir, right_stat) = pair.right;
        let mut left = open_regular(left_dir, pair.name, left_stat)
            .map_err(|error| (CompareSide::Left, error))?;
        let mut right = open_regular(right_dir, pair.name, right_stat)
            .map_err(|error| (CompareSide::Right, error))?;
        let mut left_buf = [0u8; 64 * 1024];
        let mut right_buf = [0u8; 64 * 1024];
        let mut remaining = left_stat.st_size as u64;
        let mut matched = true;
        while remaining > 0 {
            if cancel.load(Ordering::Relaxed) {
                return Ok(CompareStatus::Unavailable);
            }
            let take = remaining.min(left_buf.len() as u64) as usize;
            left.read_exact(&mut left_buf[..take])
                .map_err(|error| (CompareSide::Left, error))?;
            if cancel.load(Ordering::Relaxed) {
                return Ok(CompareStatus::Unavailable);
            }
            right
                .read_exact(&mut right_buf[..take])
                .map_err(|error| (CompareSide::Right, error))?;
            if left_buf[..take] != right_buf[..take] {
                matched = false;
                break;
            }
            remaining -= take as u64;
        }
        for (dir, expected, side) in [
            (left_dir, left_stat, CompareSide::Left),
            (right_dir, right_stat, CompareSide::Right),
        ] {
            let current = fs::statat(dir, pair.name, AtFlags::SYMLINK_NOFOLLOW)
                .map_err(|error| (side, error.into()))?;
            if !same_file_state(expected, &current) {
                return Err((side, io::Error::other("file changed during verification")));
            }
        }
        Ok(if matched {
            CompareStatus::Equal
        } else {
            CompareStatus::Differs
        })
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::os::unix::fs::symlink;

        #[test]
        fn verification_rejects_a_replaced_file() -> io::Result<()> {
            let tree = tempfile::tempdir()?;
            let path = tree.path().join("file");
            std::fs::write(&path, b"original")?;
            let mut result = CompareResult::default();
            let directory = root(tree.path(), CompareSide::Left, &mut result).unwrap();
            let name = OsStr::new("file");
            let initial = fs::statat(&directory, name, AtFlags::SYMLINK_NOFOLLOW)?;
            std::fs::rename(&path, tree.path().join("kept"))?;
            std::fs::write(&path, b"replaced")?;
            assert!(open_regular(&directory, name, &initial).is_err());
            Ok(())
        }

        #[test]
        fn replacement_with_symlink_cannot_be_opened_after_classification() -> io::Result<()> {
            let tree = tempfile::tempdir()?;
            let outside = tempfile::tempdir()?;
            std::fs::create_dir(tree.path().join("child"))?;
            let mut result = CompareResult::default();
            let parent = root(tree.path(), CompareSide::Left, &mut result).unwrap();
            let name = OsStr::new("child");
            let path = Path::new("child");
            let before = stat(&parent, name, path, CompareSide::Left, &mut result).unwrap();
            assert_eq!(FileType::from_raw_mode(before.st_mode), FileType::Directory);
            std::fs::rename(tree.path().join("child"), tree.path().join("moved"))?;
            symlink(outside.path(), tree.path().join("child"))?;
            assert!(child(&parent, name, path, CompareSide::Left, &mut result).is_none());
            assert_eq!(result.errors.len(), 1);
            Ok(())
        }

        #[test]
        fn opened_directory_stays_pinned_after_path_replacement() -> io::Result<()> {
            let tree = tempfile::tempdir()?;
            let outside = tempfile::tempdir()?;
            std::fs::create_dir(tree.path().join("child"))?;
            std::fs::write(tree.path().join("child/inside"), b"")?;
            std::fs::write(outside.path().join("outside"), b"")?;
            let mut result = CompareResult::default();
            let parent = root(tree.path(), CompareSide::Left, &mut result).unwrap();
            let fd = child(
                &parent,
                OsStr::new("child"),
                Path::new("child"),
                CompareSide::Left,
                &mut result,
            )
            .unwrap();
            std::fs::rename(tree.path().join("child"), tree.path().join("moved"))?;
            symlink(outside.path(), tree.path().join("child"))?;
            let (names, complete) = listing(
                Some(&fd),
                Path::new("child"),
                CompareSide::Left,
                &AtomicBool::new(false),
                &mut result,
            );
            assert!(complete);
            assert!(names.contains(OsStr::new("inside")));
            assert!(!names.contains(OsStr::new("outside")));
            Ok(())
        }
    }

    fn scan(
        left: Option<&OwnedFd>,
        right: Option<&OwnedFd>,
        relative: &Path,
        options: &CompareOptions,
        cancel: &AtomicBool,
        result: &mut CompareResult,
        devices: Option<(u64, u64)>,
        #[cfg(any(target_os = "macos", target_os = "linux"))] review_roots: Option<&(
            ReviewRoot,
            ReviewRoot,
        )>,
    ) {
        if cancel.load(Ordering::Relaxed) {
            return;
        }
        if let Some((ld, rd)) = devices {
            for (folder, device, side) in [
                (left, ld, CompareSide::Left),
                (right, rd, CompareSide::Right),
            ] {
                if let Some(folder) = folder {
                    match fs::fstat(folder) {
                        Ok(stat) if stat.st_dev as u64 == device => {}
                        Ok(_) => {
                            record(
                                result,
                                relative,
                                side,
                                io::Error::other("folder is on another volume"),
                            );
                            return;
                        }
                        Err(error) => {
                            record(result, relative, side, error);
                            return;
                        }
                    }
                }
            }
        }
        let (ln, lc) = listing(left, relative, CompareSide::Left, cancel, result);
        let (rn, rc) = listing(right, relative, CompareSide::Right, cancel, result);
        let mut names = BTreeMap::new();
        for name in ln {
            names.entry(name).or_insert((false, false)).0 = true;
        }
        for name in rn {
            names.entry(name).or_insert((false, false)).1 = true;
        }
        for (name, (has_l, has_r)) in names {
            if cancel.load(Ordering::Relaxed) {
                break;
            }
            let path = relative.join(&name);
            let mut descend = false;
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            let mut regular_files = None;
            let status = if options
                .exclusions
                .iter()
                .any(|excluded| path.starts_with(excluded))
            {
                CompareStatus::Excluded
            } else if !has_r {
                if rc {
                    CompareStatus::UniqueLeft
                } else {
                    CompareStatus::Unavailable
                }
            } else if !has_l {
                if lc {
                    CompareStatus::UniqueRight
                } else {
                    CompareStatus::Unavailable
                }
            } else {
                let l = stat(left.unwrap(), &name, &path, CompareSide::Left, result);
                let r = stat(right.unwrap(), &name, &path, CompareSide::Right, result);
                match (l, r) {
                    (Some(l), Some(r)) => {
                        let lt = FileType::from_raw_mode(l.st_mode);
                        let rt = FileType::from_raw_mode(r.st_mode);
                        #[cfg(any(target_os = "macos", target_os = "linux"))]
                        if lt == FileType::RegularFile && rt == FileType::RegularFile {
                            regular_files = Some((l, r));
                        }
                        if lt != rt {
                            CompareStatus::Differs
                        } else if lt == FileType::Directory {
                            descend = options.recursive;
                            if descend {
                                CompareStatus::Scanned
                            } else {
                                CompareStatus::Uninspected
                            }
                        } else if lt != FileType::RegularFile {
                            CompareStatus::Uninspected
                        } else if l.st_size != r.st_size {
                            CompareStatus::Differs
                        } else if options.verify_contents {
                            let pair = FilePair {
                                left: (left.unwrap(), &l),
                                right: (right.unwrap(), &r),
                                name: &name,
                            };
                            match verify_contents(pair, cancel) {
                                Ok(status) => status,
                                Err((side, error)) => {
                                    record(result, &path, side, error);
                                    CompareStatus::Unavailable
                                }
                            }
                        } else {
                            let lm = (l.st_mtime as i128) * 1_000_000_000 + l.st_mtime_nsec as i128;
                            let rm = (r.st_mtime as i128) * 1_000_000_000 + r.st_mtime_nsec as i128;
                            let tolerance = options
                                .timestamp_tolerance
                                .as_nanos()
                                .min(i128::MAX as u128)
                                as i128;
                            if lm - rm > tolerance {
                                CompareStatus::Newer
                            } else if rm - lm > tolerance {
                                CompareStatus::Older
                            } else {
                                CompareStatus::Unverified
                            }
                        }
                    }
                    _ => CompareStatus::Unavailable,
                }
            };
            let index = result.entries.len();
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            let reviewed_copy = (|| {
                if !lc || !rc {
                    return None;
                }
                let (left_root, right_root) = review_roots?;
                let left = (left_root, left?);
                let right = (right_root, right?);
                let (direction, source, destination) = match status {
                    CompareStatus::UniqueLeft => (CopyDirection::LeftToRight, left, right),
                    CompareStatus::UniqueRight => (CopyDirection::RightToLeft, right, left),
                    _ => return None,
                };
                Some(ReviewedCopy::capture(direction, &path, source, destination))
            })();
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            let reviewed_replacements = (|| {
                if !lc
                    || !rc
                    || !matches!(
                        status,
                        CompareStatus::Differs | CompareStatus::Newer | CompareStatus::Older
                    )
                {
                    return None;
                }
                let (left_root, right_root) = review_roots?;
                let (left_stat, right_stat) = regular_files?;
                let left = (left_root, left?, left_stat);
                let right = (right_root, right?, right_stat);
                Some(
                    [
                        ReviewedCopy::capture_replacement(
                            CopyDirection::LeftToRight,
                            &path,
                            left,
                            right,
                        ),
                        ReviewedCopy::capture_replacement(
                            CopyDirection::RightToLeft,
                            &path,
                            right,
                            left,
                        ),
                    ]
                    .into_iter()
                    .filter_map(Result::ok)
                    .collect(),
                )
            })()
            .unwrap_or_default();
            result.entries.push(CompareEntry {
                path: path.clone(),
                status,
                #[cfg(any(target_os = "macos", target_os = "linux"))]
                reviewed_copy,
                #[cfg(any(target_os = "macos", target_os = "linux"))]
                reviewed_replacements,
            });
            if descend {
                let errors = result.errors.len();
                let l = child(left.unwrap(), &name, &path, CompareSide::Left, result);
                let r = child(right.unwrap(), &name, &path, CompareSide::Right, result);
                scan(
                    l.as_ref(),
                    r.as_ref(),
                    &path,
                    options,
                    cancel,
                    result,
                    devices,
                    #[cfg(any(target_os = "macos", target_os = "linux"))]
                    review_roots,
                );
                if result.errors.len() != errors || cancel.load(Ordering::Relaxed) {
                    result.entries[index].status = CompareStatus::Unavailable;
                }
            }
        }
    }
}
