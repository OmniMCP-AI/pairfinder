//! Recovery records for explicit, same-volume moves of regular files.
//!
//! Callers authorize canonical paths and keep their parent directories under
//! their control throughout a request. Directory handles pin the parents, but
//! exclusive rename never overwrites a destination. It can still move a
//! different source if an outside writer replaces the entry after the final
//! check. Ambiguous records retain both paths for inspection, and startup
//! does not move user data.

use crate::recovery::{open_dir, private_directory_metadata};
use crate::{candidate_path, CollisionPolicy, MoveOutcome};
use rustix::fs::{
    flock, fstat, mkdirat, openat, renameat, renameat_with, statat, unlinkat, AtFlags, Dir,
    FileType, FlockOperation, Mode, OFlags, RenameFlags, Stat,
};
use rustix::io::Errno;
use serde::{Deserialize, Serialize};
use std::fs::File;
use std::io::{self, Read};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OperationStatus {
    Moving,
    Ready,
    Undoing,
    Undone,
    Damaged,
}

#[derive(Debug)]
pub struct HistoryItem {
    pub id: String,
    pub source: Option<PathBuf>,
    pub destination: Option<PathBuf>,
    pub status: OperationStatus,
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Identity {
    pub(crate) device: u64,
    inode: u64,
}

impl Identity {
    pub(crate) fn of(stat: &Stat) -> Self {
        Self {
            device: stat.st_dev as _,
            inode: stat.st_ino as _,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct FileState {
    pub(crate) identity: Identity,
    size: i64,
    mode: u32,
    uid: u32,
    gid: u32,
    links: u64,
    modified: i128,
    pub(crate) changed: i128,
}

impl FileState {
    pub(crate) fn of(stat: &Stat) -> io::Result<Self> {
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
            return Err(io::Error::other("journaled moves require a regular file"));
        }
        Ok(Self::metadata(stat))
    }

    pub(crate) fn metadata(stat: &Stat) -> Self {
        Self {
            identity: Identity::of(stat),
            size: stat.st_size,
            mode: stat.st_mode as _,
            uid: stat.st_uid,
            gid: stat.st_gid,
            links: stat.st_nlink as _,
            modified: stat.st_mtime as i128 * 1_000_000_000 + stat.st_mtime_nsec as i128,
            changed: stat.st_ctime as i128 * 1_000_000_000 + stat.st_ctime_nsec as i128,
        }
    }
}

#[derive(Serialize, Deserialize)]
struct Record {
    source: Vec<u8>,
    destination: Vec<u8>,
    source_directory: Identity,
    destination_directory: Identity,
    file: FileState,
    status: OperationStatus,
}

impl Record {
    fn paths(&self) -> (PathBuf, PathBuf) {
        let from = std::ffi::OsString::from_vec(self.source.clone());
        let to = std::ffi::OsString::from_vec(self.destination.clone());
        (from.into(), to.into())
    }
}

/// An operation journal in an app-owned private directory.
///
/// The directory lock is held for the lifetime of this handle. Use one short
/// session per explicit manual command. No asset bytes are stored here.
pub struct OperationJournal {
    root: PathBuf,
    pub(crate) dir: File,
    #[cfg(test)]
    fail_after_rename: bool,
}

impl OperationJournal {
    /// Open an existing private directory or create it inside an existing parent.
    pub fn open(path: &Path) -> io::Result<Self> {
        let name = path
            .file_name()
            .ok_or_else(|| io::Error::other("expected a journal directory name"))?;
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."))
            .canonicalize()?;
        let parent_dir = open_dir(&parent)?;
        let root = parent.join(name);
        match mkdirat(&parent_dir, name, Mode::RWXU) {
            Ok(()) | Err(Errno::EXIST) => {}
            Err(error) => return Err(error.into()),
        }
        let dir = File::from(openat(
            &parent_dir,
            name,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )?);
        private_directory_metadata(&dir)?;
        flock(&dir, FlockOperation::LockExclusive)?;
        parent_dir.sync_all()?;
        let journal = Self {
            root,
            dir,
            #[cfg(test)]
            fail_after_rename: false,
        };
        journal.check_root()?;
        Ok(journal)
    }

    fn check_root(&self) -> io::Result<()> {
        private_directory_metadata(&self.dir)?;
        check_directory(&self.root, &Identity::of(&fstat(&self.dir)?))
    }

    /// Protect the state directory from manual operations.
    pub fn protect(&self, path: &Path) -> io::Result<()> {
        protect_journal_path(&self.root, path)
    }

    fn record_name(id: &str) -> io::Result<String> {
        if id.is_empty() || id.len() > 64 || !id.bytes().all(|b| b.is_ascii_digit() || b == b'-') {
            return Err(io::Error::other("invalid operation ID"));
        }
        Ok(format!("{id}.json"))
    }

    fn save(&self, id: &str, record: &Record, replace: bool) -> io::Result<()> {
        self.save_named(&Self::record_name(id)?, record, replace)
    }

    pub(crate) fn save_named(
        &self,
        name: &str,
        record: &impl Serialize,
        replace: bool,
    ) -> io::Result<()> {
        self.check_root()?;
        let mut attempt = 1;
        let (staged, file) = loop {
            let staged = format!("{name}-{}-{attempt}.tmp", std::process::id());
            match openat(
                &self.dir,
                &staged,
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::RUSR | Mode::WUSR,
            ) {
                Ok(file) => break (staged, File::from(file)),
                Err(Errno::EXIST) if attempt < 10_000 => attempt += 1,
                Err(error) => return Err(error.into()),
            }
        };
        let result = (|| -> io::Result<()> {
            serde_json::to_writer(&file, record)?;
            file.sync_all()?;
            if replace {
                renameat(&self.dir, &staged, &self.dir, name)?;
            } else {
                renameat_with(&self.dir, &staged, &self.dir, name, RenameFlags::NOREPLACE)?;
            }
            self.dir.sync_all()
        })();
        if result.is_err() {
            let _ = unlinkat(&self.dir, &staged, AtFlags::empty());
        }
        result
    }

    fn load(&self, id: &str) -> io::Result<Record> {
        self.load_named(&Self::record_name(id)?)
    }

    pub(crate) fn load_named<T: serde::de::DeserializeOwned>(&self, name: &str) -> io::Result<T> {
        let file = File::from(openat(
            &self.dir,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )?);
        let metadata = file.metadata()?;
        if !metadata.is_file() || metadata.len() > 1024 * 1024 {
            return Err(io::Error::other("invalid journal file"));
        }
        Ok(serde_json::from_reader(file.take(1024 * 1024 + 1))?)
    }

    /// List journal records, including interrupted and damaged operations.
    pub fn items(&self) -> io::Result<Vec<HistoryItem>> {
        self.check_root()?;
        let mut items = Vec::new();
        for entry in Dir::read_from(&self.dir)? {
            let entry = entry?;
            let Some(id) = entry
                .file_name()
                .to_str()
                .ok()
                .and_then(|n| n.strip_suffix(".json"))
            else {
                continue;
            };
            items.push(match self.load(id) {
                Ok(record) => {
                    let (source, destination) = record.paths();
                    HistoryItem {
                        id: id.to_owned(),
                        source: Some(source),
                        destination: Some(destination),
                        status: record.status,
                        error: None,
                    }
                }
                Err(error) => HistoryItem {
                    id: id.to_owned(),
                    source: None,
                    destination: None,
                    status: OperationStatus::Damaged,
                    error: Some(error.to_string()),
                },
            });
        }
        items.sort_unstable_by(|left, right| right.id.cmp(&left.id));
        Ok(items)
    }

    /// Move or rename a regular file. A skipped move has no journal entry.
    pub fn move_file(
        &self,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
    ) -> io::Result<MoveOutcome> {
        self.protect(source)?;
        self.protect(destination)?;
        let (source_dir, source_name) = split_open(source)?;
        let (destination_dir, _) = split_open(destination)?;
        let before = file_state(&source_dir, source_name)?;
        if before.identity.device != Identity::of(&fstat(&destination_dir)?).device {
            return Err(io::Error::other("journaled moves require the same volume"));
        }

        for number in 1..=10_000 {
            let candidate = candidate_path(destination, number)?;
            self.protect(&candidate)?;
            let name = candidate.file_name().unwrap();
            match statat(&destination_dir, name, AtFlags::SYMLINK_NOFOLLOW) {
                Ok(existing) if number == 1 && before.identity == Identity::of(&existing) => {
                    return Err(io::Error::other(
                        "source and destination refer to the same item",
                    ));
                }
                Ok(_) if policy == CollisionPolicy::Skip => {
                    return Ok(MoveOutcome::Skipped(candidate));
                }
                Ok(_) => continue,
                Err(Errno::NOENT) => {}
                Err(error) => return Err(error.into()),
            }
            let stamp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(io::Error::other)?;
            let id = format!("{:020}-{}", stamp.as_nanos(), std::process::id());
            let record = Record {
                source: source.as_os_str().as_bytes().to_vec(),
                destination: candidate.as_os_str().as_bytes().to_vec(),
                source_directory: Identity::of(&fstat(&source_dir)?),
                destination_directory: Identity::of(&fstat(&destination_dir)?),
                file: before,
                status: OperationStatus::Moving,
            };
            self.save(&id, &record, false)?;
            self.apply(&id, record, &source_dir, &destination_dir)?;
            return Ok(MoveOutcome::Moved(candidate));
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "no available destination name",
        ))
    }

    /// Undo a completed move after reauthorizing both recorded paths. The reverse
    /// rename cannot overwrite an existing entry at the original location.
    pub fn undo(
        &self,
        id: &str,
        authorize: impl Fn(&Path) -> io::Result<()>,
    ) -> io::Result<PathBuf> {
        self.check_root()?;
        let mut record = self.load(id)?;
        if record.status != OperationStatus::Ready {
            return Err(io::Error::other("only a completed move can be undone"));
        }
        let (source, destination) = record.paths();
        for path in [&source, &destination] {
            self.protect(path)?;
            authorize(path)?;
        }
        let (source_dir, source_name) = split_open(&source)?;
        let (destination_dir, destination_name) = split_open(&destination)?;
        require_directory_identity(&source_dir, &record.source_directory)?;
        require_directory_identity(&destination_dir, &record.destination_directory)?;
        match statat(&source_dir, source_name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => {
                return Err(io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    "original path is occupied",
                ));
            }
            Err(Errno::NOENT) => {}
            Err(error) => return Err(error.into()),
        }
        if file_state(&destination_dir, destination_name)? != record.file {
            return Err(io::Error::other("moved file changed since the operation"));
        }
        record.status = OperationStatus::Undoing;
        self.save(id, &record, true)?;
        self.apply(id, record, &source_dir, &destination_dir)?;
        Ok(source)
    }

    fn apply(
        &self,
        id: &str,
        mut record: Record,
        source_dir: &File,
        destination_dir: &File,
    ) -> io::Result<()> {
        let (source, destination) = record.paths();
        let result = (|| -> io::Result<()> {
            let source_parent = source.parent().unwrap();
            let destination_parent = destination.parent().unwrap();
            let check_parents = || -> io::Result<()> {
                check_directory(source_parent, &record.source_directory)?;
                check_directory(destination_parent, &record.destination_directory)
            };
            let reversing = record.status == OperationStatus::Undoing;
            let source_name = source.file_name().unwrap();
            let destination_name = destination.file_name().unwrap();
            let (from, name, to, target) = if reversing {
                (destination_dir, destination_name, source_dir, source_name)
            } else {
                (source_dir, source_name, destination_dir, destination_name)
            };
            self.check_root()?;
            require_directory_identity(source_dir, &record.source_directory)?;
            require_directory_identity(destination_dir, &record.destination_directory)?;
            check_parents()?;
            if file_state(from, name)? != record.file {
                return Err(io::Error::other("source file changed before rename"));
            }
            renameat_with(from, name, to, target, RenameFlags::NOREPLACE)?;
            #[cfg(test)]
            if self.fail_after_rename {
                return Err(io::Error::other(
                    "simulated journal interruption after rename",
                ));
            }
            let after = file_state(to, target)?;
            record.file.changed = after.changed;
            if after != record.file {
                return Err(io::Error::other("source file changed during rename"));
            }
            from.sync_all()?;
            to.sync_all()?;
            check_parents()?;
            if file_state(to, target)? != record.file {
                return Err(io::Error::other("file changed after rename"));
            }
            record.status = if reversing {
                OperationStatus::Undone
            } else {
                OperationStatus::Ready
            };
            self.save(id, &record, true)
        })();
        result.map_err(|error| {
            io::Error::other(format!(
                "operation {id} could not be confirmed; inspect {} and {}: {error}",
                source.display(),
                destination.display()
            ))
        })
    }
}

/// Protect a journal directory and its ancestors even when recording is off.
pub fn protect_journal_path(root: &Path, path: &Path) -> io::Result<()> {
    if !path.is_absolute() || path.as_os_str().as_bytes().contains(&0) {
        return Err(io::Error::other("invalid operation path"));
    }

    let resolved_root = root.ancestors().find_map(|ancestor| {
        let resolved = ancestor.canonicalize().ok()?;
        Some(resolved.join(root.strip_prefix(ancestor).ok()?))
    });
    let resolved_path = path.canonicalize().ok();
    let overlaps = |left: &Path, right: &Path| left.starts_with(right) || right.starts_with(left);
    let roots = [Some(root), resolved_root.as_deref()];
    if roots.into_iter().flatten().any(|root| {
        overlaps(root, path)
            || resolved_path
                .as_ref()
                .is_some_and(|path| overlaps(root, path))
    }) {
        return Err(io::Error::other("protected journal location"));
    }
    Ok(())
}

fn file_state(dir: &File, name: &std::ffi::OsStr) -> io::Result<FileState> {
    FileState::of(&statat(dir, name, AtFlags::SYMLINK_NOFOLLOW)?)
}

fn split_open(path: &Path) -> io::Result<(File, &std::ffi::OsStr)> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("missing file parent"))?;
    let name = path
        .file_name()
        .ok_or_else(|| io::Error::other("missing file name"))?;
    Ok((open_dir(parent)?, name))
}

fn check_directory(path: &Path, expected: &Identity) -> io::Result<()> {
    require_directory_identity(&open_dir(path)?, expected)
        .map_err(|error| io::Error::other(format!("{}: {error}", path.display())))
}

fn require_directory_identity(dir: &File, expected: &Identity) -> io::Result<()> {
    if &Identity::of(&fstat(dir)?) != expected {
        return Err(io::Error::other("directory identity has changed"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn a_rename_interrupted_before_completion_requires_inspection_after_reopen() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let source = root.join("draft");
        let destination = root.join("report");
        fs::write(&source, b"draft")?;
        let mut journal = OperationJournal::open(&journal_path)?;
        journal.fail_after_rename = true;
        let error = journal
            .move_file(&source, &destination, CollisionPolicy::Skip)
            .unwrap_err();
        assert!(error.to_string().contains("could not be confirmed"));
        drop(journal);

        let reopened = OperationJournal::open(&journal_path)?;
        let items = reopened.items()?;
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].status, OperationStatus::Moving);
        assert_eq!(items[0].source.as_ref(), Some(&source));
        assert_eq!(items[0].destination.as_ref(), Some(&destination));
        assert!(reopened.undo(&items[0].id, |_| Ok(())).is_err());
        assert!(!source.exists());
        assert_eq!(fs::read(&destination)?, b"draft");
        Ok(())
    }

    #[test]
    fn an_undo_interrupted_after_reverse_rename_cannot_run_twice() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let source = root.join("draft");
        let destination = root.join("report");
        fs::write(&source, b"draft")?;
        let mut journal = OperationJournal::open(&journal_path)?;
        journal.move_file(&source, &destination, CollisionPolicy::Skip)?;
        let id = journal.items()?.remove(0).id;
        journal.fail_after_rename = true;
        assert!(journal.undo(&id, |_| Ok(())).is_err());
        drop(journal);

        let reopened = OperationJournal::open(&journal_path)?;
        assert_eq!(reopened.items()?[0].status, OperationStatus::Undoing);
        assert!(reopened.undo(&id, |_| Ok(())).is_err());
        assert_eq!(fs::read(&source)?, b"draft");
        assert!(!destination.exists());
        Ok(())
    }

    #[test]
    fn undo_retries_when_an_interrupted_write_left_a_staged_file() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let source = root.join("draft");
        let destination = root.join("report");
        fs::write(&source, b"draft")?;
        let journal = OperationJournal::open(&journal_path)?;
        journal.move_file(&source, &destination, CollisionPolicy::Skip)?;
        let id = journal.items()?.remove(0).id;
        drop(journal);

        let staged = journal_path.join(format!("{id}-{}-1.tmp", std::process::id()));
        fs::write(&staged, b"incomplete record")?;
        fs::write(journal_path.join(format!("{id}.tmp")), b"old stage")?;

        let reopened = OperationJournal::open(&journal_path)?;
        assert_eq!(reopened.items()?[0].status, OperationStatus::Ready);
        assert_eq!(reopened.undo(&id, |_| Ok(()))?, source);
        assert_eq!(reopened.items()?[0].status, OperationStatus::Undone);
        assert_eq!(fs::read(source)?, b"draft");
        assert_eq!(fs::read(staged)?, b"incomplete record");
        assert!(!destination.exists());
        Ok(())
    }
}
