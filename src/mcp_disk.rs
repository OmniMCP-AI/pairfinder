use super::{check, check_directory, open_directory, path_denied, AuthorizedRead, Grant};
use crate::{disk_scan::ScanScope, disk_usage, exact_duplicates, spring_cleaning};
use rustix::{
    fd::OwnedFd,
    fs::{openat, Mode, OFlags, Stat},
};
use serde::Serialize;
use std::{
    cell::{Cell, RefCell},
    collections::HashMap,
    io,
    path::{Path, PathBuf},
};

const MAX_ENTRIES: usize = 10_000;
const MAX_DEPTH: usize = 64;
const MAX_RESULTS: usize = 100;
const MAX_GROUP_PATHS: usize = 8;
const MAX_DETAIL_PATH_BYTES: usize = 16 * 1024;

#[derive(Default)]
pub(super) struct ScanDirectories {
    sources: RefCell<HashMap<PathBuf, (u64, u64)>>,
    rejected: Cell<bool>,
}

impl ScanDirectories {
    fn record(&self, grant: &Grant, relative: PathBuf, stat: &Stat) -> io::Result<()> {
        let id = (stat.st_dev as u64, stat.st_ino as u64);
        let saved = *self
            .sources
            .borrow_mut()
            .entry(relative.clone())
            .or_insert(id);
        if id != saved || check_directory(grant, &relative, Some(id)).is_err() {
            self.rejected.set(true);
            return Err(path_denied());
        }
        Ok(())
    }

    pub(super) fn revalidate(&self, grant: &Grant, cancelled: &dyn Fn() -> bool) -> io::Result<()> {
        if self.rejected.get() {
            return Err(path_denied());
        }
        let sources = self.sources.borrow();
        if sources.is_empty() {
            return Ok(());
        }
        for (path, &id) in sources.iter() {
            grant.check_active()?;
            if cancelled() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
            }
            check_directory(grant, path, Some(id))?;
        }
        check(grant, cancelled)
    }
}

impl AuthorizedRead {
    fn scan<T>(
        &self,
        cancelled: &dyn Fn() -> bool,
        operation: impl FnOnce(OwnedFd, ScanScope<'_>) -> io::Result<T>,
    ) -> io::Result<T> {
        check(&self.grant, cancelled)?;
        let directory = open_directory(&self.grant, &self.relative)?;
        // The capability descriptor can be O_PATH on Linux. Open a readable
        // description of that same pinned directory for the scanner.
        let directory = openat(
            &directory,
            ".",
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        let stopped = || {
            cancelled()
                || self.grant.check_active().is_err()
                || self.scan_directories.rejected.get()
        };
        let directory_check = |path: &Path, stat: &Stat| {
            check(&self.grant, cancelled)?;
            self.scan_directories
                .record(&self.grant, self.relative.join(path), stat)
        };
        let scope = ScanScope {
            cancelled: &stopped,
            directory_check: Some(&directory_check),
            max_entries: MAX_ENTRIES,
            max_depth: MAX_DEPTH,
        };
        operation(directory, scope)
    }

    pub(crate) fn disk_usage(
        &self,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<DiskUsage> {
        self.scan(cancelled, |directory, scope| {
            let mut entries: Vec<disk_usage::Entry> = Vec::new();
            let mut details = DetailBudget::new(limit);
            let summary = disk_usage::scan_pinned(&directory, scope, |event| {
                if let disk_usage::Event::Entry { entry, .. } = event {
                    if let Some(previous) = entries.iter_mut().find(|old| old.name == entry.name) {
                        *previous = entry.clone();
                    } else if details.keep(entries.len(), entry.name.len()) {
                        entries.push(entry.clone());
                    }
                }
                Ok(())
            })?;
            Ok(DiskUsage {
                status: summary.status,
                totals: summary.totals,
                entries,
                truncated: details.truncated,
            })
        })
    }

    pub(crate) fn find_duplicates(
        &self,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<Duplicates> {
        if !self.grant.allow_duplicates {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "duplicate scanning is not enabled for this grant",
            ));
        }
        self.scan(cancelled, |directory, scope| {
            let report = exact_duplicates::scan_pinned(directory, scope)?;
            let mut details = DetailBudget::new(limit);
            let groups = report
                .groups
                .iter()
                .take(details.limit)
                .map(|group| {
                    details.truncated |= group.paths.len() > MAX_GROUP_PATHS;
                    DuplicateGroup {
                        file_bytes: group.file_bytes,
                        file_count: group.paths.len(),
                        paths: group
                            .paths
                            .iter()
                            .take(MAX_GROUP_PATHS)
                            .filter(|path| details.keep_bytes(path.as_os_str().len()))
                            .map(|path| exact_duplicates::display_relative_path(path))
                            .collect(),
                    }
                })
                .collect::<Vec<_>>();
            let truncated = details.truncated || groups.len() < report.groups.len();
            Ok(Duplicates {
                complete: report.complete && report.skipped.other_volumes == 0,
                limit: report.limit,
                entries_scanned: report.entries_scanned,
                potential_bytes: report.potential_bytes,
                verified_bytes: report.verified_bytes,
                group_count: report.groups.len(),
                skipped: report.skipped,
                groups,
                truncated,
            })
        })
    }

    pub(crate) fn spring_cleaning_review_v1(
        &self,
        drafts_with_customers: bool,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<SpringCleaningReview> {
        let review = self.saved_review(drafts_with_customers, cancelled)?;
        let mut details = DetailBudget::new(MAX_RESULTS);
        let mut entries = Vec::new();
        for entry in review.entries {
            let bytes = entry
                .path
                .iter()
                .chain(entry.proposed.iter().flatten())
                .map(String::len)
                .sum();
            if details.keep(entries.len(), bytes) {
                entries.push(SpringCleaningEntry {
                    path: entry.path,
                    status: entry.status,
                    size: entry.size,
                    reason: entry.reason,
                    proposed: entry.proposed,
                });
            }
        }
        Ok(SpringCleaningReview {
            limited: review.limited,
            truncated: details.truncated,
            suggested_purpose: review.suggested_purpose,
            entries,
        })
    }

    pub(super) fn saved_review(
        &self,
        drafts_with_customers: bool,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<spring_cleaning::Review> {
        self.scan(cancelled, |directory, scope| {
            spring_cleaning::review_saved_v1(&directory, scope, drafts_with_customers)
        })
    }
}

struct DetailBudget {
    limit: usize,
    bytes_left: usize,
    truncated: bool,
}

impl DetailBudget {
    fn new(limit: usize) -> Self {
        Self {
            limit: limit.min(MAX_RESULTS),
            bytes_left: MAX_DETAIL_PATH_BYTES,
            truncated: false,
        }
    }

    fn keep(&mut self, count: usize, bytes: usize) -> bool {
        if count >= self.limit {
            self.truncated = true;
            return false;
        }
        self.keep_bytes(bytes)
    }

    fn keep_bytes(&mut self, bytes: usize) -> bool {
        if bytes > self.bytes_left {
            self.truncated = true;
            return false;
        }
        self.bytes_left -= bytes;
        true
    }
}

#[derive(Serialize)]
pub(crate) struct DiskUsage {
    status: disk_usage::ScanStatus,
    totals: disk_usage::Totals,
    entries: Vec<disk_usage::Entry>,
    truncated: bool,
}

#[derive(Serialize)]
pub(crate) struct Duplicates {
    complete: bool,
    limit: Option<&'static str>,
    entries_scanned: usize,
    potential_bytes: u64,
    verified_bytes: u64,
    group_count: usize,
    skipped: exact_duplicates::SkippedEntries,
    groups: Vec<DuplicateGroup>,
    truncated: bool,
}

#[derive(Serialize)]
struct DuplicateGroup {
    file_bytes: u64,
    file_count: usize,
    paths: Vec<String>,
}

#[derive(Serialize)]
pub(crate) struct SpringCleaningReview {
    limited: bool,
    truncated: bool,
    suggested_purpose: Option<&'static str>,
    entries: Vec<SpringCleaningEntry>,
}

#[derive(Serialize)]
struct SpringCleaningEntry {
    path: Vec<String>,
    status: spring_cleaning::Status,
    size: Option<u64>,
    reason: &'static str,
    proposed: Option<Vec<String>>,
}
