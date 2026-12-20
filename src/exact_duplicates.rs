//! Read-only discovery of byte-identical files in a local directory tree.

use serde::Serialize;
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(Debug, Default)]
pub struct DuplicateReport {
    pub complete: bool,
    pub cancelled: bool,
    pub limit: Option<&'static str>,
    pub entries_scanned: usize,
    pub skipped: SkippedEntries,
    pub errors: Vec<ScanError>,
    /// Extra logical bytes among files with matching sizes and samples.
    pub potential_bytes: u64,
    /// Extra logical bytes in byte-for-byte verified groups.
    pub verified_bytes: u64,
    pub groups: Vec<DuplicateGroup>,
}

#[derive(Debug, Default, Serialize)]
pub struct SkippedEntries {
    pub symlinks: usize,
    pub hard_links: usize,
    pub aliases: usize,
    pub other: usize,
    pub other_volumes: usize,
    pub depth_limit: usize,
    pub unavailable: usize,
}

#[derive(Debug)]
pub struct ScanError {
    pub path: PathBuf,
    pub message: String,
}

#[derive(Debug)]
pub struct DuplicateGroup {
    pub file_bytes: u64,
    pub paths: Vec<PathBuf>,
}

/// Display a scan-relative path, retaining the byte values of non-UTF-8 names.
pub fn display_relative_path(path: &Path) -> String {
    if path.as_os_str().is_empty() {
        return ".".to_owned();
    }
    path.iter()
        .map(|component| match component.to_str() {
            Some(name) => name.to_owned(),
            None => {
                let hex: String = component
                    .as_encoded_bytes()
                    .iter()
                    .map(|byte| format!("{byte:02x}"))
                    .collect();
                format!("[non-UTF-8: {hex}]")
            }
        })
        .collect::<Vec<_>>()
        .join("/")
}

pub fn find_exact_duplicates(root: impl AsRef<Path>, cancel: &AtomicBool) -> DuplicateReport {
    find_duplicates(root.as_ref(), cancel, None)
}

/// Compare only files included in a preview of the same local folder.
pub fn find_review_duplicates(
    root: impl AsRef<Path>,
    cancel: &AtomicBool,
    identity: (u64, u64),
    files: &[PathBuf],
) -> DuplicateReport {
    let paths = ReviewPaths {
        identity,
        directories: files
            .iter()
            .flat_map(|file| file.ancestors().skip(1))
            .collect(),
        files: files.iter().map(PathBuf::as_path).collect(),
    };
    find_duplicates(root.as_ref(), cancel, Some(paths))
}

struct ReviewPaths<'a> {
    identity: (u64, u64),
    directories: BTreeSet<&'a Path>,
    files: BTreeSet<&'a Path>,
}

fn find_duplicates(
    root: &Path,
    cancel: &AtomicBool,
    review: Option<ReviewPaths<'_>>,
) -> DuplicateReport {
    let mut report = DuplicateReport::default();
    if !cancel.load(Ordering::Relaxed) {
        #[cfg(unix)]
        platform::scan(root, cancel, review, &mut report);
        #[cfg(not(unix))]
        {
            let _ = (root, review);
            report.skipped.unavailable = 1;
            report.errors.push(ScanError {
                path: PathBuf::new(),
                message: "Duplicate scanning is unavailable on this platform.".to_owned(),
            });
        }
    }
    finish(&mut report, cancel.load(Ordering::Relaxed));
    report
}

fn finish(report: &mut DuplicateReport, cancelled: bool) {
    report.cancelled = cancelled;
    report.complete = !report.cancelled
        && report.limit.is_none()
        && report.skipped.unavailable == 0
        && report.skipped.depth_limit == 0;
}

#[cfg(all(unix, feature = "experimental-mcp"))]
pub(crate) use platform::scan_pinned;

#[cfg(unix)]
mod platform {
    use super::*;
    use crate::disk_scan::ScanScope;
    use rustix::fd::{AsFd, OwnedFd};
    use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags, Stat};
    use std::collections::hash_map::DefaultHasher;
    use std::collections::BTreeMap;
    use std::ffi::OsStr;
    use std::fs::File;
    use std::hash::Hasher;
    use std::io::{self, Read};
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::FileExt;
    use std::path::Component;

    const MAX_ENTRIES: usize = 250_000;
    const MAX_DEPTH: usize = 64;
    const MAX_READ_BYTES: u64 = 32 * 1024 * 1024 * 1024;
    const MAX_ERRORS: usize = 20;
    const SAMPLE_BYTES: usize = 128;
    const CHUNK_BYTES: usize = 64 * 1024;

    struct Candidate {
        path: PathBuf,
        stat: Stat,
    }

    enum ComparisonError {
        Representative(io::Error),
        Candidate(io::Error),
    }

    struct Scanner<'a> {
        root: OwnedFd,
        root_stat: Stat,
        review: Option<ReviewPaths<'a>>,
        scope: ScanScope<'a>,
        read_limit: &'static str,
        entry_limit: &'static str,
        report: &'a mut DuplicateReport,
        bytes_left: u64,
        read_limit_reached: bool,
    }

    pub fn scan(
        root: &Path,
        cancel: &AtomicBool,
        review: Option<ReviewPaths<'_>>,
        report: &mut DuplicateReport,
    ) {
        let root = match open_root(root) {
            Ok(root) => root,
            Err(error) => {
                record_error(report, Path::new(""), error);
                return;
            }
        };
        if let Err(error) = scan_directory(
            root,
            review,
            ScanScope {
                cancelled: &|| cancel.load(Ordering::Relaxed),
                directory_check: None,
                max_entries: MAX_ENTRIES,
                max_depth: MAX_DEPTH,
            },
            MAX_READ_BYTES,
            "content read limit (32 GiB)",
            "entry limit (250,000)",
            report,
        ) {
            record_error(report, Path::new(""), error);
        }
    }

    #[cfg(feature = "experimental-mcp")]
    pub(crate) fn scan_pinned(root: OwnedFd, scope: ScanScope<'_>) -> io::Result<DuplicateReport> {
        let mut report = DuplicateReport::default();
        let cancelled = scope.cancelled;
        scan_directory(
            root,
            None,
            scope,
            256 * 1024 * 1024,
            "content read limit (256 MiB)",
            "entry limit",
            &mut report,
        )?;
        finish(&mut report, cancelled());
        Ok(report)
    }

    fn scan_directory(
        root: OwnedFd,
        review: Option<ReviewPaths<'_>>,
        scope: ScanScope<'_>,
        bytes_left: u64,
        read_limit: &'static str,
        entry_limit: &'static str,
        report: &mut DuplicateReport,
    ) -> io::Result<()> {
        let root_stat = fs::fstat(&root)?;
        scope.check_directory(Path::new(""), &root_stat)?;
        if review.as_ref().is_some_and(|paths| {
            paths.identity != (root_stat.st_dev as u64, root_stat.st_ino as u64)
        }) {
            return Err(changed());
        }
        let mut scanner = Scanner {
            root,
            root_stat,
            review,
            scope,
            report,
            bytes_left,
            read_limit,
            entry_limit,
            read_limit_reached: false,
        };
        let mut sizes = BTreeMap::new();
        match fs::openat(&scanner.root, ".", directory_flags(), Mode::empty()) {
            Ok(dir) => scanner.walk(dir, Path::new(""), 0, &mut sizes),
            Err(error) => record_error(scanner.report, Path::new(""), error.into()),
        }
        if !scanner.stopped()
            && scanner.report.limit.is_none()
            && scanner.report.skipped.unavailable == 0
            && scanner.review.as_ref().is_some_and(|paths| {
                sizes.values().map(Vec::len).sum::<usize>() < paths.files.len()
            })
        {
            record_error(
                scanner.report,
                Path::new(""),
                io::Error::other("Some reviewed paths are missing or no longer eligible"),
            );
        }
        let mut sampled = BTreeMap::new();
        for (size, candidates) in sizes.into_iter().filter(|(_, files)| files.len() > 1) {
            if scanner.cancelled() {
                return Ok(());
            }
            for candidate in candidates {
                let key = match scanner.sample(&candidate) {
                    Ok(key) => key,
                    Err(error) => {
                        if scanner.stopped() {
                            break;
                        }
                        record_error(scanner.report, &candidate.path, error);
                        continue;
                    }
                };
                sampled
                    .entry((size, key))
                    .or_insert_with(Vec::new)
                    .push(candidate);
            }
            if scanner.stopped() {
                break;
            }
        }
        for ((size, _), candidates) in sampled.into_iter().filter(|(_, files)| files.len() > 1) {
            scanner.report.potential_bytes = scanner
                .report
                .potential_bytes
                .saturating_add(extra_bytes(size, candidates.len()));
            if !scanner.stopped() {
                scanner.verify(size, candidates);
            }
        }
        scanner.report.groups.sort_unstable_by(|left, right| {
            extra_bytes(right.file_bytes, right.paths.len())
                .cmp(&extra_bytes(left.file_bytes, left.paths.len()))
                .then_with(|| left.paths[0].cmp(&right.paths[0]))
        });
        Ok(())
    }

    impl Scanner<'_> {
        fn cancelled(&self) -> bool {
            (self.scope.cancelled)()
        }

        fn stopped(&self) -> bool {
            self.cancelled() || self.read_limit_reached
        }

        fn account_read(&mut self, bytes: u64) -> io::Result<()> {
            if self.cancelled() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, "scan cancelled"));
            }
            if bytes > self.bytes_left {
                self.read_limit_reached = true;
                self.report.limit = Some(self.read_limit);
                return Err(io::Error::other("content read limit"));
            }
            self.bytes_left -= bytes;
            Ok(())
        }

        fn walk(
            &mut self,
            dir: OwnedFd,
            parent: &Path,
            depth: usize,
            sizes: &mut BTreeMap<u64, Vec<Candidate>>,
        ) {
            let mut reader = match Dir::read_from(&dir) {
                Ok(reader) => reader,
                Err(error) => {
                    record_error(self.report, parent, error.into());
                    return;
                }
            };
            while !self.cancelled() && self.report.limit.is_none() {
                let name = match reader.read() {
                    Some(Ok(entry)) => {
                        let name = entry.file_name().to_bytes();
                        if name == b"." || name == b".." {
                            continue;
                        }
                        OsStr::from_bytes(name).to_owned()
                    }
                    Some(Err(error)) => {
                        record_error(self.report, parent, error.into());
                        break;
                    }
                    None => break,
                };
                if self.report.entries_scanned == self.scope.max_entries {
                    self.report.limit = Some(self.entry_limit);
                    break;
                }
                self.report.entries_scanned += 1;
                let path = parent.join(&name);
                if self.review.as_ref().is_some_and(|paths| {
                    !paths.files.contains(path.as_path())
                        && !paths.directories.contains(path.as_path())
                }) {
                    continue;
                }
                let result = self.visit(&dir, &name, &path, depth, sizes);
                if let Err(error) = result {
                    record_error(self.report, &path, error);
                }
            }
        }

        fn visit(
            &mut self,
            dir: &OwnedFd,
            name: &OsStr,
            path: &Path,
            depth: usize,
            sizes: &mut BTreeMap<u64, Vec<Candidate>>,
        ) -> io::Result<()> {
            let stat = fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW)?;
            if stat.st_dev != self.root_stat.st_dev {
                self.report.skipped.other_volumes += 1;
                return Ok(());
            }
            let kind = FileType::from_raw_mode(stat.st_mode);
            if let Some(review) = &self.review {
                let allowed = if kind == FileType::Directory {
                    review.directories.contains(path)
                } else {
                    review.files.contains(path)
                };
                if !allowed {
                    return Err(changed());
                }
            }
            #[cfg(target_os = "macos")]
            if self.review.is_some() && crate::cleaning_plan::has_protected_flags(&stat) {
                return Err(changed());
            }
            match kind {
                FileType::Directory if depth == self.scope.max_depth => {
                    self.report.skipped.depth_limit += 1
                }
                FileType::Directory => {
                    let child = open_directory(dir, name, self.root_stat.st_dev as u64)?;
                    let opened = fs::fstat(&child)?;
                    if opened.st_ino != stat.st_ino {
                        return Err(changed());
                    }
                    self.scope.check_directory(path, &opened)?;
                    self.walk(child, path, depth + 1, sizes);
                }
                FileType::Symlink => self.report.skipped.symlinks += 1,
                FileType::RegularFile if stat.st_nlink != 1 => self.report.skipped.hard_links += 1,
                FileType::RegularFile => {
                    let file = open_regular(dir, name, &stat)?;
                    if crate::is_finder_alias(&file)? {
                        self.report.skipped.aliases += 1;
                    } else {
                        sizes
                            .entry(stat.st_size as u64)
                            .or_default()
                            .push(Candidate {
                                path: path.to_path_buf(),
                                stat,
                            });
                    }
                }
                _ => self.report.skipped.other += 1,
            }
            Ok(())
        }

        fn open(&self, candidate: &Candidate) -> io::Result<File> {
            let mut parent = None;
            let mut components = candidate.path.iter().peekable();
            while let Some(part) = components.next() {
                let dir = parent.as_ref().unwrap_or(&self.root);
                if components.peek().is_none() {
                    if let Some(check) = self.scope.directory_check {
                        let directory = candidate.path.parent().unwrap_or(Path::new(""));
                        check(directory, &fs::fstat(dir)?)?;
                    }
                    return open_regular(dir, part, &candidate.stat);
                }
                parent = Some(open_directory(dir, part, self.root_stat.st_dev as u64)?);
            }
            Err(changed())
        }

        fn sample(&mut self, candidate: &Candidate) -> io::Result<u64> {
            let file = self.open(candidate)?;
            let size = candidate.stat.st_size as u64;
            let mut bytes = [0; SAMPLE_BYTES * 3];
            let mut hasher = DefaultHasher::new();
            if size <= bytes.len() as u64 {
                self.account_read(size)?;
                file.read_exact_at(&mut bytes[..size as usize], 0)?;
                hasher.write(&bytes[..size as usize]);
            } else {
                for (chunk, offset) in bytes.chunks_exact_mut(SAMPLE_BYTES).zip([
                    0,
                    (size - SAMPLE_BYTES as u64) / 2,
                    size - SAMPLE_BYTES as u64,
                ]) {
                    self.account_read(chunk.len() as u64)?;
                    file.read_exact_at(chunk, offset)?;
                }
                hasher.write(&bytes);
            }
            validate(&file, &candidate.stat)?;
            Ok(hasher.finish())
        }

        fn fingerprint(&mut self, candidate: &Candidate) -> io::Result<u64> {
            let mut file = self.open(candidate)?;
            let mut hasher = DefaultHasher::new();
            let mut buffer = [0; CHUNK_BYTES];
            let mut remaining = candidate.stat.st_size as u64;
            while remaining > 0 {
                let count = remaining.min(CHUNK_BYTES as u64) as usize;
                self.account_read(count as u64)?;
                file.read_exact(&mut buffer[..count])?;
                hasher.write(&buffer[..count]);
                remaining -= count as u64;
            }
            verify_eof(&mut file, &candidate.stat)?;
            Ok(hasher.finish())
        }

        fn equal_contents(
            &mut self,
            representative: &Candidate,
            candidate: &Candidate,
        ) -> Result<bool, ComparisonError> {
            let mut left = self
                .open(representative)
                .map_err(ComparisonError::Representative)?;
            let mut right = self.open(candidate).map_err(ComparisonError::Candidate)?;
            let mut left_buf = [0; CHUNK_BYTES];
            let mut right_buf = [0; CHUNK_BYTES];
            let mut remaining = representative.stat.st_size as u64;
            while remaining > 0 {
                let count = remaining.min(CHUNK_BYTES as u64) as usize;
                self.account_read(2 * count as u64)
                    .map_err(ComparisonError::Candidate)?;
                left.read_exact(&mut left_buf[..count])
                    .map_err(ComparisonError::Representative)?;
                right
                    .read_exact(&mut right_buf[..count])
                    .map_err(ComparisonError::Candidate)?;
                if left_buf[..count] != right_buf[..count] {
                    return Ok(false);
                }
                remaining -= count as u64;
            }
            verify_eof(&mut left, &representative.stat).map_err(ComparisonError::Representative)?;
            verify_eof(&mut right, &candidate.stat).map_err(ComparisonError::Candidate)?;
            Ok(true)
        }

        fn verify(&mut self, size: u64, mut candidates: Vec<Candidate>) {
            candidates.sort_unstable_by(|left, right| left.path.cmp(&right.path));
            let mut fingerprints = BTreeMap::<u64, Vec<Vec<Candidate>>>::new();
            'candidates: for candidate in candidates {
                if self.stopped() {
                    break;
                }
                let fingerprint = match self.fingerprint(&candidate) {
                    Ok(fingerprint) => fingerprint,
                    Err(error) => {
                        if !self.stopped() {
                            record_error(self.report, &candidate.path, error);
                        }
                        continue;
                    }
                };
                let groups = fingerprints.entry(fingerprint).or_default();
                let mut matching_group = None;
                for (index, group) in groups.iter_mut().enumerate() {
                    // A representative can disappear. Keep already verified members and
                    // try a surviving member before discarding new comparisons.
                    while let Some(representative) = group.last() {
                        match self.equal_contents(representative, &candidate) {
                            Ok(true) => matching_group = Some(index),
                            Ok(false) => {}
                            Err(_) if self.stopped() => break 'candidates,
                            Err(ComparisonError::Representative(error)) => {
                                record_error(self.report, &representative.path, error);
                                group.pop();
                                continue;
                            }
                            Err(ComparisonError::Candidate(error)) => {
                                record_error(self.report, &candidate.path, error);
                                continue 'candidates;
                            }
                        }
                        break;
                    }
                    if matching_group.is_some() || self.stopped() {
                        break;
                    }
                }
                if let Some(index) = matching_group {
                    groups[index].push(candidate);
                } else if !self.stopped() {
                    groups.push(vec![candidate]);
                }
            }
            for mut group in fingerprints
                .into_values()
                .flatten()
                .filter(|group| group.len() > 1)
            {
                if self.cancelled() {
                    break;
                }
                group.retain(|member| match self.open(member) {
                    Ok(_) => true,
                    Err(error) => {
                        record_error(self.report, &member.path, error);
                        false
                    }
                });
                if group.len() > 1 {
                    self.report.verified_bytes = self
                        .report
                        .verified_bytes
                        .saturating_add(extra_bytes(size, group.len()));
                    self.report.groups.push(DuplicateGroup {
                        file_bytes: size,
                        paths: group.into_iter().map(|member| member.path).collect(),
                    });
                }
            }
        }
    }

    fn extra_bytes(size: u64, count: usize) -> u64 {
        size.saturating_mul(count.saturating_sub(1) as u64)
    }

    fn record_error(report: &mut DuplicateReport, path: &Path, error: io::Error) {
        report.skipped.unavailable += 1;
        if report.errors.len() < MAX_ERRORS {
            report.errors.push(ScanError {
                path: path.to_path_buf(),
                message: error.to_string(),
            });
        }
    }

    fn directory_flags() -> OFlags {
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
    }

    fn open_root(path: &Path) -> io::Result<OwnedFd> {
        if path.as_os_str().is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "empty scan path",
            ));
        }
        let base = if path.is_absolute() { "/" } else { "." };
        let mut dir = fs::open(base, directory_flags(), Mode::empty())?;
        for component in path.components() {
            if !matches!(component, Component::RootDir | Component::CurDir) {
                dir = fs::openat(
                    &dir,
                    component.as_os_str(),
                    directory_flags(),
                    Mode::empty(),
                )?;
            }
        }
        Ok(dir)
    }

    fn open_directory(dir: &OwnedFd, path: &OsStr, device: u64) -> io::Result<OwnedFd> {
        let child = fs::openat(dir, path, directory_flags(), Mode::empty())?;
        if fs::fstat(&child)?.st_dev as u64 != device {
            return Err(changed());
        }
        Ok(child)
    }

    fn open_regular(dir: &OwnedFd, name: &OsStr, expected: &Stat) -> io::Result<File> {
        let fd = fs::openat(
            dir,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        validate(&fd, expected)?;
        Ok(File::from(fd))
    }

    fn validate(fd: impl AsFd, expected: &Stat) -> io::Result<()> {
        let current = fs::fstat(fd)?;
        if FileType::from_raw_mode(current.st_mode) != FileType::RegularFile
            || current.st_dev != expected.st_dev
            || current.st_ino != expected.st_ino
            || current.st_mode != expected.st_mode
            || current.st_size != expected.st_size
            || current.st_nlink != 1
            || current.st_mtime != expected.st_mtime
            || current.st_mtime_nsec != expected.st_mtime_nsec
            || current.st_ctime != expected.st_ctime
            || current.st_ctime_nsec != expected.st_ctime_nsec
        {
            return Err(changed());
        }
        Ok(())
    }

    fn verify_eof(file: &mut File, expected: &Stat) -> io::Result<()> {
        if file.read(&mut [0; 1])? != 0 {
            return Err(changed());
        }
        validate(file, expected)
    }

    fn changed() -> io::Error {
        io::Error::other("Entry changed during the scan")
    }
}
