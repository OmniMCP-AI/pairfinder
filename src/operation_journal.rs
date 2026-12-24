//! Recovery records for local creates, copies and same-volume moves of regular files and folders.
//!
//! Callers authorize canonical paths and keep their parent directories under
//! their control throughout a request. Directory handles pin the parents, but
//! exclusive rename never overwrites a destination. It can still move a
//! different entry if an outside writer replaces the name after the final
//! check. Undo of a creation or copy uses a private Recovery folder on the same
//! volume, so even a concurrent change moved in that window stays in Recovery.
//! Ambiguous records retain their paths for inspection.

mod folder_copy;
mod rename_review;
mod replacement;

pub use folder_copy::{copy_folder, copy_folder_with_cancellation};
pub use rename_review::{capture_rename_source, review_rename};
pub use replacement::ReplacementConfirmation;

use crate::recovery::{open_dir, private_directory_metadata, AmbiguousOutcome, Recovery};
use crate::reviewed_copy::Stage;
use crate::{
    candidate_path, check_copy_cancelled, finish_staged_file, open_copy_input,
    stage_copy_with_progress, CollisionPolicy, CopyOutcome, CopyProgress, CreateOutcome,
    MoveOutcome,
};
use rustix::fs::{
    flock, fstat, fsync, lstat, mkdirat, openat, renameat, renameat_with, statat, unlinkat,
    AtFlags, Dir, FileType, FlockOperation, Mode, OFlags, RenameFlags, Stat,
};
use rustix::io::Errno;
use serde::{Deserialize, Serialize};
use std::fs::File;
use std::io::{self, Read};
use std::os::fd::{AsFd, BorrowedFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OperationStatus {
    Copying,
    Replacing,
    Creating,
    Moving,
    Ready,
    Undoing,
    Undone,
    Damaged,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BatchStep {
    pub id: String,
    pub step: u64,
}

#[derive(Debug)]
pub struct HistoryItem {
    pub id: String,
    pub batch: Option<BatchStep>,
    pub source: Option<PathBuf>,
    pub destination: Option<PathBuf>,
    pub recovery_root: Option<PathBuf>,
    pub requires_recovery: bool,
    pub replacement: bool,
    pub original_recovery_id: Option<String>,
    pub replacement_recovery_id: Option<String>,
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

#[derive(PartialEq, Eq, Serialize, Deserialize)]
struct CopyIdentity {
    entry: Identity,
    #[cfg(target_os = "macos")]
    birth_time: (i64, i64),
    #[cfg(target_os = "macos")]
    volume: Option<[u32; 4]>,
}

impl CopyIdentity {
    fn of(_file: &File, stat: &Stat) -> Self {
        Self {
            entry: Identity::of(stat),
            #[cfg(target_os = "macos")]
            birth_time: (stat.st_birthtime, stat.st_birthtime_nsec),
            #[cfg(target_os = "macos")]
            volume: crate::local_volume::uuid(_file).ok(),
        }
    }

    fn check(&self, file: &File, stat: &Stat, kind: FileType, item: &str) -> io::Result<()> {
        if FileType::from_raw_mode(stat.st_mode) != kind || Self::of(file, stat) != *self {
            return Err(io::Error::other(format!(
                "The {item} was replaced since the copy review opened. Open a new review."
            )));
        }
        Ok(())
    }
}

/// Filesystem identities shown in a single-file copy review. In-place edits are allowed
/// before confirmation. The copy still checks for edits while staging the file.
#[derive(Serialize, Deserialize)]
pub struct ManualCopyReview {
    source: CopyIdentity,
    destination_folder: CopyIdentity,
}

impl ManualCopyReview {
    pub fn capture(source: &Path, destination_folder: &Path) -> io::Result<Self> {
        let (input, source) = open_review_copy_input(source)?;
        let directory = open_dir(&destination_folder.canonicalize()?)?;
        let destination_folder = fstat(&directory)?;
        Ok(Self {
            source: CopyIdentity::of(&input, &source),
            destination_folder: CopyIdentity::of(&directory, &destination_folder),
        })
    }

    pub fn copy(
        &self,
        journal: Option<&OperationJournal>,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
        cancelled: Option<&dyn Fn() -> bool>,
        progress: Option<&CopyProgress<'_>>,
    ) -> io::Result<CopyOutcome> {
        copy_regular_file(
            journal,
            source,
            destination,
            policy,
            cancelled,
            progress,
            Some(self),
        )
    }
}

fn open_review_copy_input(source: &Path) -> io::Result<(File, Stat)> {
    let expected = lstat(source)?;
    if FileType::from_raw_mode(expected.st_mode) != FileType::RegularFile {
        return Err(io::Error::other("Choose an accessible regular file."));
    }
    let input = open_copy_input(source)?;
    let opened = fstat(&input)?;
    if FileType::from_raw_mode(opened.st_mode) != FileType::RegularFile
        || Identity::of(&opened) != Identity::of(&expected)
    {
        return Err(io::Error::other(
            "The source file changed. Open a new copy review.",
        ));
    }
    Ok((input, opened))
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
            return Err(io::Error::other("operation requires a regular file"));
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

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum CreationKind {
    File,
    Folder,
}

impl CreationKind {
    fn create(self, parent: &File, name: &std::ffi::OsStr) -> Result<Option<File>, Errno> {
        match self {
            Self::File => openat(
                parent,
                name,
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::from_raw_mode(0o666),
            )
            .map(|fd| Some(File::from(fd))),
            Self::Folder => mkdirat(parent, name, Mode::from_raw_mode(0o777)).map(|()| None),
        }
    }

    fn check_empty(self, item: &File, state: &FileState) -> io::Result<()> {
        match (self, FileType::from_raw_mode(state.mode as _)) {
            (Self::File, FileType::RegularFile) if state.size == 0 => Ok(()),
            (Self::Folder, FileType::Directory) => {
                for entry in Dir::read_from(item)? {
                    if !matches!(entry?.file_name().to_bytes(), b"." | b"..") {
                        return Err(io::Error::other("created folder is no longer empty"));
                    }
                }
                Ok(())
            }
            _ => Err(io::Error::other("created item changed since the operation")),
        }
    }
}

#[derive(Serialize, Deserialize)]
struct Record {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    batch: Option<BatchStep>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    creation: Option<CreationKind>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    copy: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    copy_tree: Option<[u8; 32]>,
    source: Option<Vec<u8>>,
    destination: Vec<u8>,
    source_directory: Option<Identity>,
    destination_directory: Identity,
    file: Option<FileState>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    recovery_root: Option<Vec<u8>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    replacement: Option<replacement::Original>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    replacement_recovery_id: Option<String>,
    status: OperationStatus,
}

impl Record {
    fn requires_recovery(&self) -> bool {
        self.copy || self.creation.is_some()
    }

    fn paths(&self) -> (Option<PathBuf>, PathBuf) {
        let source = self.source.clone().map(std::ffi::OsString::from_vec);
        let destination = std::ffi::OsString::from_vec(self.destination.clone());
        (source.map(PathBuf::from), destination.into())
    }
}

/// An operation journal in an app-owned private directory.
///
/// The directory lock is held for the lifetime of this handle. Use one short
/// session per explicit manual command. No asset bytes are stored here.
pub struct OperationJournal {
    root: PathBuf,
    pub(crate) dir: File,
    batch: Option<BatchStep>,
    #[cfg(test)]
    interrupt_after_change: bool,
    #[cfg(test)]
    interrupt_after_replacement_publication: bool,
}

impl OperationJournal {
    /// Open an existing private directory or create it inside an existing parent.
    pub fn open(path: &Path) -> io::Result<Self> {
        Self::open_with_cancellation(path, None)
    }

    /// Open the journal, allowing a queued copy to cancel while waiting for its lock.
    pub fn open_with_cancellation(
        path: &Path,
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<Self> {
        check_copy_cancelled(cancelled)?;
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
        if cancelled.is_some() {
            loop {
                check_copy_cancelled(cancelled)?;
                match flock(&dir, FlockOperation::NonBlockingLockExclusive) {
                    Ok(()) => break,
                    Err(Errno::WOULDBLOCK) => {
                        std::thread::sleep(std::time::Duration::from_millis(25))
                    }
                    Err(Errno::INTR) => continue,
                    Err(error) => return Err(error.into()),
                }
            }
        } else {
            flock(&dir, FlockOperation::LockExclusive)?;
        }
        parent_dir.sync_all()?;
        let journal = Self {
            root,
            dir,
            batch: None,
            #[cfg(test)]
            interrupt_after_change: false,
            #[cfg(test)]
            interrupt_after_replacement_publication: false,
        };
        journal.check_root()?;
        Ok(journal)
    }

    /// Associate records created by this command with a confirmed manual batch.
    pub fn with_batch_step(mut self, id: &str, step: u64) -> io::Result<Self> {
        if id.is_empty()
            || id.len() > 64
            || !id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        {
            return Err(io::Error::other("invalid manual batch ID"));
        }
        self.batch = Some(BatchStep {
            id: id.to_owned(),
            step,
        });
        Ok(self)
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

    fn discard(&self, id: &str) -> io::Result<()> {
        unlinkat(&self.dir, Self::record_name(id)?, AtFlags::empty())?;
        self.dir.sync_all()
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
                        source,
                        destination: Some(destination),
                        requires_recovery: record.requires_recovery(),
                        batch: record.batch,
                        replacement: record.replacement.is_some(),
                        original_recovery_id: record.replacement.map(|item| item.id),
                        replacement_recovery_id: record.replacement_recovery_id,
                        recovery_root: record
                            .recovery_root
                            .map(|root| std::ffi::OsString::from_vec(root).into()),
                        status: record.status,
                        error: None,
                    }
                }
                Err(error) => HistoryItem {
                    id: id.to_owned(),
                    batch: None,
                    source: None,
                    destination: None,
                    recovery_root: None,
                    requires_recovery: false,
                    replacement: false,
                    original_recovery_id: None,
                    replacement_recovery_id: None,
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
        self.move_entry(source, destination, policy, FileType::RegularFile, None)
    }

    /// Move or rename a folder on the same volume and record undo.
    /// Edits inside the moved folder travel with it if the user undoes the move.
    pub fn move_folder(
        &self,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
    ) -> io::Result<MoveOutcome> {
        self.move_entry(source, destination, policy, FileType::Directory, None)
    }

    fn move_entry(
        &self,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
        kind: FileType,
        reviewed: Option<&str>,
    ) -> io::Result<MoveOutcome> {
        self.protect(source)?;
        self.protect(destination)?;
        let (source_dir, source_name) = split_open(source)?;
        let (destination_dir, _) = split_open(destination)?;
        let before = entry_state(&source_dir, source_name)?;
        if FileType::from_raw_mode(before.mode as _) != kind {
            return Err(io::Error::other("source entry type changed"));
        }
        if let Some(reviewed) = reviewed {
            let original = rename_review::source_stamp(source, &source_dir, &before)?;
            if rename_review::review_stamp(&original, destination) != reviewed {
                return Err(io::Error::other(
                    "The reviewed rename changed. Review it again.",
                ));
            }
        }
        if before.identity.device != Identity::of(&fstat(&destination_dir)?).device {
            return Err(io::Error::other("journaled moves require the same volume"));
        }
        if kind == FileType::Directory {
            crate::recovery::mounts::reject_mounts_in(source)?;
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
            let id = operation_id()?;
            let record = Record {
                batch: self.batch.clone(),
                creation: None,
                copy: false,
                copy_tree: None,
                source: Some(source.as_os_str().as_bytes().to_vec()),
                destination: candidate.as_os_str().as_bytes().to_vec(),
                source_directory: Some(Identity::of(&fstat(&source_dir)?)),
                destination_directory: Identity::of(&fstat(&destination_dir)?),
                file: Some(before),
                recovery_root: None,
                replacement: None,
                replacement_recovery_id: None,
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

    /// Copy a regular file without replacing entries and record its destination for Undo.
    pub fn copy_file(
        &self,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
    ) -> io::Result<CopyOutcome> {
        self.copy_file_with_cancellation(source, destination, policy, None)
    }

    /// Copy a regular file with cooperative cancellation up to its exclusive publication.
    /// Once published, finish recording Undo and report the actual result.
    pub fn copy_file_with_cancellation(
        &self,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<CopyOutcome> {
        self.copy_file_with_progress(source, destination, policy, cancelled, None)
    }

    /// Report staged data bytes and their expected total before publication and Undo recording.
    pub fn copy_file_with_progress(
        &self,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
        cancelled: Option<&dyn Fn() -> bool>,
        progress: Option<&CopyProgress<'_>>,
    ) -> io::Result<CopyOutcome> {
        copy_regular_file(
            Some(self),
            source,
            destination,
            policy,
            cancelled,
            progress,
            None,
        )
    }

    /// Write a regular-file copy into a private stage and publish it without replacement.
    /// Revalidate the reviewed source and the opened destination folder before publication.
    pub fn write_file_copy(
        &self,
        source: &Path,
        destination: &Path,
        write: impl FnOnce(&mut File) -> io::Result<()>,
        revalidate: impl Fn(&File) -> io::Result<()>,
    ) -> io::Result<CopyOutcome> {
        self.write_file_copy_with_cancellation(source, destination, write, revalidate, None)
    }

    pub(crate) fn write_file_copy_with_cancellation(
        &self,
        source: &Path,
        destination: &Path,
        write: impl FnOnce(&mut File) -> io::Result<()>,
        revalidate: impl Fn(&File) -> io::Result<()>,
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<CopyOutcome> {
        check_copy_cancelled(cancelled)?;
        self.protect(source)?;
        self.protect(destination)?;
        let (parent, name) = split_open(destination)?;
        revalidate(&parent)?;
        match statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => return Ok(CopyOutcome::Skipped(destination.to_path_buf())),
            Err(Errno::NOENT) => {}
            Err(error) => return Err(error.into()),
        }
        let stage = Stage::new(&parent)?;
        let mut staged = stage.create_data()?;
        write(&mut staged)?;
        staged.sync_all()?;
        publish_copy(
            Some(self),
            source,
            destination,
            CollisionPolicy::Skip,
            &parent,
            StagedCopy {
                directory: stage.directory.as_fd(),
                entry: FileState::of(&fstat(&staged)?)?,
                tree: None,
                revalidate: Some(&revalidate),
            },
            cancelled,
        )
    }

    /// Create an empty file, recording the actual destination for Undo.
    pub fn create_empty_file(
        &self,
        destination: &Path,
        policy: CollisionPolicy,
    ) -> io::Result<CreateOutcome> {
        self.create(destination, policy, CreationKind::File)
    }

    /// Create an empty folder, recording the actual destination for Undo.
    pub fn create_folder(
        &self,
        destination: &Path,
        policy: CollisionPolicy,
    ) -> io::Result<CreateOutcome> {
        self.create(destination, policy, CreationKind::Folder)
    }

    fn create(
        &self,
        destination: &Path,
        policy: CollisionPolicy,
        kind: CreationKind,
    ) -> io::Result<CreateOutcome> {
        self.protect(destination)?;
        let (parent, _) = split_open(destination)?;
        let parent_path = destination.parent().unwrap();
        let parent_identity = Identity::of(&fstat(&parent)?);

        for number in 1..=10_000 {
            let candidate = candidate_path(destination, number)?;
            self.protect(&candidate)?;
            let name = candidate.file_name().unwrap();
            match statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW) {
                Ok(_) if policy == CollisionPolicy::Skip => {
                    return Ok(CreateOutcome::Skipped(candidate));
                }
                Ok(_) => continue,
                Err(Errno::NOENT) => {}
                Err(error) => return Err(error.into()),
            }
            let id = operation_id()?;
            let mut record = Record {
                batch: self.batch.clone(),
                creation: Some(kind),
                copy: false,
                copy_tree: None,
                source: None,
                destination: candidate.as_os_str().as_bytes().to_vec(),
                source_directory: None,
                destination_directory: parent_identity.clone(),
                file: None,
                recovery_root: None,
                replacement: None,
                replacement_recovery_id: None,
                status: OperationStatus::Creating,
            };
            self.save(&id, &record, false)?;
            check_directory(parent_path, &parent_identity)?;
            let created_file = match kind.create(&parent, name) {
                Ok(file) => file,
                Err(error) => {
                    self.discard(&id)?;
                    if error == Errno::EXIST {
                        if policy == CollisionPolicy::Skip {
                            return Ok(CreateOutcome::Skipped(candidate));
                        }
                        continue;
                    }
                    return Err(error.into());
                }
            };
            let confirmed = (|| -> io::Result<()> {
                #[cfg(test)]
                if self.interrupt_after_change {
                    return Err(io::Error::other("simulated interruption after creation"));
                }
                let item = match created_file {
                    Some(file) => file,
                    None => File::from(openat(
                        &parent,
                        name,
                        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                        Mode::empty(),
                    )?),
                };
                let state = FileState::metadata(&fstat(&item)?);
                kind.check_empty(&item, &state)?;
                item.sync_all()?;
                parent.sync_all()?;
                check_directory(parent_path, &parent_identity)?;
                if entry_state(&parent, name)? != state {
                    return Err(io::Error::other("new item changed during creation"));
                }
                record.file = Some(state);
                record.status = OperationStatus::Ready;
                self.save(&id, &record, true)
            })();
            confirmed.map_err(|error| uncertain(&id, &candidate, error))?;
            return Ok(CreateOutcome::Created(candidate));
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "no available destination name",
        ))
    }

    /// Undo a completed file or folder move or rename after reauthorizing its paths.
    pub fn undo(
        &self,
        id: &str,
        authorize: impl Fn(&Path) -> io::Result<()>,
    ) -> io::Result<PathBuf> {
        self.undo_record(id, None, authorize)
    }

    /// Undo a completed creation or copy by moving the unchanged item into Recovery.
    /// A move or rename can also be undone with this method.
    pub fn undo_with_recovery(
        &self,
        id: &str,
        recovery: &Recovery,
        authorize: impl Fn(&Path) -> io::Result<()>,
    ) -> io::Result<PathBuf> {
        self.undo_record(id, Some(recovery), authorize)
    }

    fn undo_record(
        &self,
        id: &str,
        recovery: Option<&Recovery>,
        authorize: impl Fn(&Path) -> io::Result<()>,
    ) -> io::Result<PathBuf> {
        self.check_root()?;
        let mut record = self.load(id)?;
        if record.status != OperationStatus::Ready {
            return Err(io::Error::other("only a completed operation can be undone"));
        }
        let (source, destination) = record.paths();
        self.protect(&destination)?;
        authorize(&destination)?;
        if record.replacement.is_some() {
            return self.undo_replacement(id, record, &destination, authorize);
        }
        if record.requires_recovery() {
            if record.source_directory.is_some()
                || record.copy != source.is_some()
                || (record.copy && record.creation.is_some())
            {
                return Err(io::Error::other("invalid copy or creation record"));
            }
            let recovery = recovery.ok_or_else(|| {
                io::Error::other("choose a same-volume Recovery folder to undo this operation")
            })?;
            return self.undo_to_recovery(id, record, destination, recovery);
        }
        let source = source.ok_or_else(|| io::Error::other("missing move source"))?;
        self.protect(&source)?;
        authorize(&source)?;
        let (source_dir, source_name) = split_open(&source)?;
        let (destination_dir, destination_name) = split_open(&destination)?;
        let source_directory = record
            .source_directory
            .as_ref()
            .ok_or_else(|| io::Error::other("missing source directory"))?;
        require_directory_identity(&source_dir, source_directory)?;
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
        let expected = record
            .file
            .as_ref()
            .ok_or_else(|| io::Error::other("missing recorded file state"))?;
        if &entry_state(&destination_dir, destination_name)? != expected {
            return Err(io::Error::other(
                if FileType::from_raw_mode(expected.mode as _) == FileType::Directory {
                    "moved folder changed since the operation"
                } else {
                    "moved file changed since the operation"
                },
            ));
        }
        record.status = OperationStatus::Undoing;
        self.save(id, &record, true)?;
        self.apply(id, record, &source_dir, &destination_dir)?;
        Ok(source)
    }

    fn undo_to_recovery(
        &self,
        id: &str,
        mut record: Record,
        destination: PathBuf,
        recovery: &Recovery,
    ) -> io::Result<PathBuf> {
        self.protect(recovery.root())?;
        let (parent, name) = split_open(&destination)?;
        let expected = record
            .file
            .as_ref()
            .ok_or_else(|| io::Error::other("missing recorded file state"))?;
        let changed = || {
            io::Error::other(match (record.copy, record.copy_tree) {
                (true, Some(_)) => "copied folder changed since the operation",
                (true, None) => "copied file changed since the operation",
                (false, _) => "created item changed since the operation",
            })
        };
        require_directory_identity(&parent, &record.destination_directory)?;
        if &entry_state(&parent, name)? != expected {
            return Err(changed());
        }
        record.status = OperationStatus::Undoing;
        record.recovery_root = Some(recovery.root().as_os_str().as_bytes().to_vec());
        self.save(id, &record, true)?;
        match recovery.move_item_checked(&destination, |parent, item| {
            require_directory_identity(parent, &record.destination_directory)?;
            let stat = fstat(item)?;
            let state = FileState::metadata(&stat);
            if &state != expected {
                return Err(changed());
            }
            match (record.creation, record.copy_tree) {
                (Some(kind), None) => kind.check_empty(item, &state),
                (None, Some(tree)) if folder_copy::tree_state(item)? == tree => Ok(()),
                (None, Some(_)) => Err(changed()),
                (None, None) => FileState::of(&stat).map(|_| ()),
                (Some(_), Some(_)) => Err(io::Error::other("invalid folder copy record")),
            }
        }) {
            Ok(_) => {
                #[cfg(test)]
                if self.interrupt_after_change {
                    return Err(uncertain(
                        id,
                        &destination,
                        io::Error::other("simulated interruption after moving to Recovery"),
                    ));
                }
                record.status = OperationStatus::Undone;
            }
            Err(error)
                if error
                    .get_ref()
                    .is_some_and(|cause| cause.is::<AmbiguousOutcome>()) =>
            {
                return Err(uncertain(id, &destination, error));
            }
            Err(error) => {
                record.status = OperationStatus::Ready;
                record.recovery_root = None;
                self.save(id, &record, true)?;
                return Err(error);
            }
        }
        self.save(id, &record, true)
            .map_err(|error| uncertain(id, &destination, error))?;
        Ok(destination)
    }

    fn apply(
        &self,
        id: &str,
        mut record: Record,
        source_dir: &File,
        destination_dir: &File,
    ) -> io::Result<()> {
        let (source, destination) = record.paths();
        let source = source.ok_or_else(|| io::Error::other("missing move source"))?;
        let source_directory = record
            .source_directory
            .as_ref()
            .ok_or_else(|| io::Error::other("missing source directory"))?;
        let result = (|| -> io::Result<()> {
            let source_parent = source.parent().unwrap();
            let destination_parent = destination.parent().unwrap();
            let check_parents = || -> io::Result<()> {
                check_directory(source_parent, source_directory)?;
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
            require_directory_identity(source_dir, source_directory)?;
            require_directory_identity(destination_dir, &record.destination_directory)?;
            check_parents()?;
            let expected = record
                .file
                .as_mut()
                .ok_or_else(|| io::Error::other("missing recorded file state"))?;
            if FileType::from_raw_mode(expected.mode as _) == FileType::Directory {
                let path = if reversing { &destination } else { &source };
                crate::recovery::mounts::reject_mounts_in(path)?;
            } else if FileType::from_raw_mode(expected.mode as _) != FileType::RegularFile {
                return Err(io::Error::other("invalid move record"));
            }
            if &entry_state(from, name)? != expected {
                return Err(io::Error::other("source item changed before rename"));
            }
            renameat_with(from, name, to, target, RenameFlags::NOREPLACE)?;
            #[cfg(test)]
            if self.interrupt_after_change {
                return Err(io::Error::other(
                    "simulated journal interruption after rename",
                ));
            }
            let after = entry_state(to, target)?;
            expected.changed = after.changed;
            if &after != expected {
                return Err(io::Error::other("source item changed during rename"));
            }
            from.sync_all()?;
            to.sync_all()?;
            check_parents()?;
            if &entry_state(to, target)? != expected {
                return Err(io::Error::other("item changed after rename"));
            }
            record.status = if reversing {
                OperationStatus::Undone
            } else {
                OperationStatus::Ready
            };
            Ok(())
        })();
        result
            .and_then(|()| self.save(id, &record, true))
            .map_err(|error| {
                io::Error::other(format!(
                    "operation {id} could not be confirmed; inspect {} and {}: {error}",
                    source.display(),
                    destination.display()
                ))
            })
    }
}

struct StagedCopy<'a> {
    directory: BorrowedFd<'a>,
    entry: FileState,
    tree: Option<[u8; 32]>,
    revalidate: Option<&'a dyn Fn(&File) -> io::Result<()>>,
}

fn copy_regular_file(
    journal: Option<&OperationJournal>,
    source: &Path,
    destination: &Path,
    policy: CollisionPolicy,
    cancelled: Option<&dyn Fn() -> bool>,
    progress: Option<&CopyProgress<'_>>,
    review: Option<&ManualCopyReview>,
) -> io::Result<CopyOutcome> {
    check_copy_cancelled(cancelled)?;
    if let Some(journal) = journal {
        journal.protect(source)?;
        journal.protect(destination)?;
    }
    let input = open_copy_input(source)?;
    let input_stat = fstat(&input)?;
    let (parent, name) = split_open(destination)?;
    if let Some(review) = review {
        review
            .source
            .check(&input, &input_stat, FileType::RegularFile, "source file")?;
        review.destination_folder.check(
            &parent,
            &fstat(&parent)?,
            FileType::Directory,
            "destination folder",
        )?;
    }
    let before = FileState::of(&input_stat)?;
    if policy == CollisionPolicy::Skip {
        match statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => return Ok(CopyOutcome::Skipped(destination.to_path_buf())),
            Err(Errno::NOENT) => {}
            Err(error) => return Err(error.into()),
        }
    }
    let stage = Stage::new(&parent)?;
    let staged = stage.create_data()?;
    stage_copy_with_progress(&input, &staged, before.size as u64, cancelled, progress)?;
    let after = FileState::of(&fstat(&input)?)?;
    if before != after {
        return Err(io::Error::other("source changed while copying"));
    }
    finish_staged_file(&staged, before.mode)?;
    let revalidate_review = |_: &File| {
        if let Some(review) = review {
            let (selected, selected_state) = open_review_copy_input(source)?;
            review.source.check(
                &selected,
                &selected_state,
                FileType::RegularFile,
                "source file",
            )?;
            let directory = open_dir(destination.parent().unwrap())?;
            review.destination_folder.check(
                &directory,
                &fstat(&directory)?,
                FileType::Directory,
                "destination folder",
            )?;
        }
        Ok(())
    };
    publish_copy(
        journal,
        source,
        destination,
        policy,
        &parent,
        StagedCopy {
            directory: stage.directory.as_fd(),
            entry: FileState::of(&fstat(&staged)?)?,
            tree: None,
            revalidate: review.map(|_| &revalidate_review as _),
        },
        cancelled,
    )
}

fn publish_copy(
    journal: Option<&OperationJournal>,
    source: &Path,
    destination: &Path,
    policy: CollisionPolicy,
    parent: &File,
    staged: StagedCopy<'_>,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<CopyOutcome> {
    let parent_path = destination.parent().unwrap();
    let parent_identity = Identity::of(&fstat(parent)?);
    for number in 1..=10_000 {
        check_copy_cancelled(cancelled)?;
        let candidate = candidate_path(destination, number)?;
        if let Some(journal) = journal {
            journal.protect(&candidate)?;
        }
        let name = candidate.file_name().unwrap();
        match statat(parent, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) if policy == CollisionPolicy::Skip => return Ok(CopyOutcome::Skipped(candidate)),
            Ok(_) => continue,
            Err(Errno::NOENT) => {}
            Err(error) => return Err(error.into()),
        }
        let pending = if let Some(journal) = journal {
            let id = operation_id()?;
            let record = Record {
                batch: journal.batch.clone(),
                creation: None,
                copy: true,
                copy_tree: staged.tree,
                source: Some(source.as_os_str().as_bytes().to_vec()),
                destination: candidate.as_os_str().as_bytes().to_vec(),
                source_directory: None,
                destination_directory: parent_identity.clone(),
                file: Some(staged.entry.clone()),
                recovery_root: None,
                replacement: None,
                replacement_recovery_id: None,
                status: OperationStatus::Copying,
            };
            journal.save(&id, &record, false)?;
            Some((journal, id, record))
        } else {
            None
        };
        let publish = check_directory(parent_path, &parent_identity).and_then(|()| {
            check_copy_cancelled(cancelled)?;
            if let Some(revalidate) = staged.revalidate {
                revalidate(parent)?;
            }
            renameat_with(
                staged.directory,
                "data",
                parent,
                name,
                RenameFlags::NOREPLACE,
            )
            .map_err(io::Error::from)
        });
        if let Err(error) = publish {
            if let Some((journal, id, _)) = pending {
                journal.discard(&id)?;
            }
            if error.kind() == io::ErrorKind::AlreadyExists {
                if policy == CollisionPolicy::Skip {
                    return Ok(CopyOutcome::Skipped(candidate));
                }
                continue;
            }
            return Err(error);
        }
        if let Some((journal, id, mut record)) = pending {
            let confirmed = (|| -> io::Result<()> {
                #[cfg(test)]
                if journal.interrupt_after_change {
                    return Err(io::Error::other("simulated interruption after copy"));
                }
                let published = entry_state(parent, name)?;
                let mut expected = staged.entry.clone();
                expected.changed = published.changed;
                if published != expected {
                    return Err(io::Error::other("copied item changed during publication"));
                }
                fsync(staged.directory)?;
                parent.sync_all()?;
                check_directory(parent_path, &parent_identity)?;
                if entry_state(parent, name)? != published {
                    return Err(io::Error::other("copied item changed after publication"));
                }
                record.file = Some(published);
                record.status = OperationStatus::Ready;
                journal.save(&id, &record, true)
            })();
            confirmed.map_err(|error| uncertain(&id, &candidate, error))?;
        }
        return Ok(CopyOutcome::Copied(candidate));
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "no available destination name",
    ))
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

fn operation_id() -> io::Result<String> {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(io::Error::other)?;
    Ok(format!("{:020}-{}", stamp.as_nanos(), std::process::id()))
}

#[derive(Debug)]
pub struct UnconfirmedOperation(String);

impl std::fmt::Display for UnconfirmedOperation {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(formatter)
    }
}

impl std::error::Error for UnconfirmedOperation {}

fn uncertain(id: &str, path: &Path, error: io::Error) -> io::Error {
    io::Error::other(UnconfirmedOperation(format!(
        "operation {id} could not be confirmed; inspect {}: {error}",
        path.display()
    )))
}

fn entry_state(dir: &File, name: &std::ffi::OsStr) -> io::Result<FileState> {
    Ok(FileState::metadata(&statat(
        dir,
        name,
        AtFlags::SYMLINK_NOFOLLOW,
    )?))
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
    use std::os::unix::fs::DirBuilderExt;

    #[test]
    fn interrupted_replacement_leaves_original_restorable_after_restart() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let recovery_path = root.join("recovery");
        fs::DirBuilder::new().mode(0o700).create(&recovery_path)?;
        let recovery = Recovery::open(&recovery_path)?;
        let source = root.join("draft");
        let destination = root.join("report");
        fs::write(&source, b"draft")?;
        fs::write(&destination, b"original")?;

        let mut journal = OperationJournal::open(&journal_path)?;
        let review = journal.review_replacement(&source, &destination, &recovery)?;
        journal.interrupt_after_change = true;
        assert!(journal
            .replace_copy(&source, &destination, &recovery, &review)
            .is_err());
        drop(journal);

        let journal = OperationJournal::open(&journal_path)?;
        let record = journal.items()?.remove(0);
        assert_eq!(record.status, OperationStatus::Replacing);
        assert_eq!(record.recovery_root.as_ref(), Some(&recovery_path));
        assert!(!destination.exists());
        assert_eq!(fs::read(&source)?, b"draft");
        assert!(journal.undo(&record.id, |_| Ok(())).is_err());
        recovery.restore(&record.original_recovery_id.unwrap(), &destination)?;
        assert_eq!(fs::read(destination)?, b"original");
        Ok(())
    }

    #[test]
    fn interrupted_publication_preserves_the_copy_and_original_at_restart() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let recovery_path = root.join("recovery");
        fs::DirBuilder::new().mode(0o700).create(&recovery_path)?;
        let recovery = Recovery::open(&recovery_path)?;
        let source = root.join("draft");
        let destination = root.join("report");
        fs::write(&source, b"draft")?;
        fs::write(&destination, b"original")?;

        let mut journal = OperationJournal::open(&journal_path)?;
        let review = journal.review_replacement(&source, &destination, &recovery)?;
        journal.interrupt_after_replacement_publication = true;
        assert!(journal
            .replace_copy(&source, &destination, &recovery, &review)
            .is_err());
        drop(journal);

        let journal = OperationJournal::open(&journal_path)?;
        let record = journal.items()?.remove(0);
        assert_eq!(record.status, OperationStatus::Replacing);
        assert!(journal.undo(&record.id, |_| Ok(())).is_err());
        let original_id = record.original_recovery_id.unwrap();
        assert!(recovery.restore(&original_id, &destination).is_err());
        let alternate = root.join("saved original");
        recovery.restore(&original_id, &alternate)?;
        assert_eq!(fs::read(&destination)?, b"draft");
        assert_eq!(fs::read(alternate)?, b"original");
        Ok(())
    }

    #[test]
    fn interrupted_replacement_undo_preserves_both_versions_after_restart() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let recovery_path = root.join("recovery");
        fs::DirBuilder::new().mode(0o700).create(&recovery_path)?;
        let recovery = Recovery::open(&recovery_path)?;
        let source = root.join("draft");
        let destination = root.join("report");
        fs::write(&source, b"draft")?;
        fs::write(&destination, b"original")?;

        let mut journal = OperationJournal::open(&journal_path)?;
        let review = journal.review_replacement(&source, &destination, &recovery)?;
        journal.replace_copy(&source, &destination, &recovery, &review)?;
        let id = journal.items()?.remove(0).id;
        journal.interrupt_after_change = true;
        assert!(journal.undo(&id, |_| Ok(())).is_err());
        drop(journal);

        let journal = OperationJournal::open(&journal_path)?;
        let record = journal.items()?.remove(0);
        assert_eq!(record.status, OperationStatus::Undoing);
        assert!(journal.undo(&id, |_| Ok(())).is_err());
        assert!(!destination.exists());
        let original_id = record.original_recovery_id.unwrap();
        let items = recovery.items()?;
        assert_eq!(items.len(), 2);
        recovery.restore(&original_id, &destination)?;
        let copy_id = record.replacement_recovery_id.unwrap();
        assert_ne!(copy_id, original_id);
        let alternate = root.join("saved copy");
        recovery.restore(&copy_id, &alternate)?;
        assert_eq!(fs::read(destination)?, b"original");
        assert_eq!(fs::read(alternate)?, b"draft");
        Ok(())
    }

    #[test]
    fn copy_interrupted_after_publication_requires_inspection_after_reopen() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let source = root.join("draft");
        let destination = root.join("report");
        fs::write(&source, b"draft")?;
        let mut journal = OperationJournal::open(&journal_path)?;
        journal.interrupt_after_change = true;
        let error = journal
            .copy_file(&source, &destination, CollisionPolicy::Skip)
            .unwrap_err();
        assert!(error.to_string().contains("could not be confirmed"));
        drop(journal);

        let reopened = OperationJournal::open(&journal_path)?;
        let items = reopened.items()?;
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].status, OperationStatus::Copying);
        assert_eq!(items[0].source.as_ref(), Some(&source));
        assert_eq!(items[0].destination.as_ref(), Some(&destination));
        let recovery_path = root.join("recovery");
        fs::DirBuilder::new().mode(0o700).create(&recovery_path)?;
        let recovery = Recovery::open(&recovery_path)?;
        assert!(reopened
            .undo_with_recovery(&items[0].id, &recovery, |_| Ok(()))
            .is_err());
        assert!(recovery.items()?.is_empty());
        assert_eq!(fs::read(source)?, b"draft");
        assert_eq!(fs::read(destination)?, b"draft");
        Ok(())
    }

    #[test]
    fn a_batch_can_undo_completed_folder_copies_after_a_later_copy_is_interrupted() -> io::Result<()>
    {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let recovery_path = root.join("recovery");
        fs::DirBuilder::new().mode(0o700).create(&recovery_path)?;
        let source = root.join("source");
        let completed = root.join("completed");
        let interrupted = root.join("interrupted");
        fs::create_dir(&source)?;
        fs::write(source.join("report"), b"kept")?;
        let mut journal = OperationJournal::open(&journal_path)?;
        journal.copy_folder(&source, &completed, CollisionPolicy::Skip)?;
        journal.interrupt_after_change = true;
        assert!(journal
            .copy_folder(&source, &interrupted, CollisionPolicy::Skip)
            .is_err());
        drop(journal);

        let journal = OperationJournal::open(&journal_path)?;
        let recovery = Recovery::open(&recovery_path)?;
        let items = journal.items()?;
        let complete = items
            .iter()
            .find(|item| item.status == OperationStatus::Ready)
            .unwrap();
        let inspect = items
            .iter()
            .find(|item| item.status == OperationStatus::Copying)
            .unwrap();
        assert_eq!(inspect.destination.as_ref(), Some(&interrupted));
        assert!(journal
            .undo_with_recovery(&inspect.id, &recovery, |_| Ok(()))
            .is_err());
        journal.undo_with_recovery(&complete.id, &recovery, |_| Ok(()))?;
        assert!(!completed.exists());
        assert_eq!(fs::read(interrupted.join("report"))?, b"kept");
        assert_eq!(fs::read(source.join("report"))?, b"kept");
        Ok(())
    }

    #[test]
    fn creation_interrupted_before_completion_requires_inspection_after_reopen() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let destination = root.join("notes");
        let mut journal = OperationJournal::open(&journal_path)?;
        journal.interrupt_after_change = true;
        let error = journal
            .create_empty_file(&destination, CollisionPolicy::Skip)
            .unwrap_err();
        assert!(error.to_string().contains("could not be confirmed"));
        drop(journal);

        let reopened = OperationJournal::open(&journal_path)?;
        let items = reopened.items()?;
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].status, OperationStatus::Creating);
        assert_eq!(items[0].destination.as_ref(), Some(&destination));
        assert!(reopened.undo(&items[0].id, |_| Ok(())).is_err());
        assert_eq!(fs::read(&destination)?, b"");
        Ok(())
    }

    #[test]
    fn interrupted_creation_undo_remembers_recovery_after_reopen() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let destination = root.join("notes");
        let recovery_path = root.join("recovery");
        fs::DirBuilder::new().mode(0o700).create(&recovery_path)?;
        let recovery = Recovery::open(&recovery_path)?;
        let mut journal = OperationJournal::open(&journal_path)?;
        journal.create_empty_file(&destination, CollisionPolicy::Skip)?;
        let id = journal.items()?.remove(0).id;
        journal.interrupt_after_change = true;
        assert!(journal
            .undo_with_recovery(&id, &recovery, |_| Ok(()))
            .is_err());
        drop(journal);
        drop(recovery);

        let reopened = OperationJournal::open(&journal_path)?;
        let record = reopened.items()?.remove(0);
        assert_eq!(record.status, OperationStatus::Undoing);
        assert_eq!(record.destination.as_ref(), Some(&destination));
        assert_eq!(record.recovery_root.as_ref(), Some(&recovery_path));
        let recovery = Recovery::open(record.recovery_root.unwrap())?;
        assert!(reopened
            .undo_with_recovery(&id, &recovery, |_| Ok(()))
            .is_err());
        let items = recovery.items()?;
        assert_eq!(items.len(), 1);
        assert!(!destination.exists());
        recovery.restore(&items[0].id, &destination)?;
        assert_eq!(fs::read(destination)?, b"");
        Ok(())
    }

    #[test]
    fn a_rename_interrupted_before_completion_requires_inspection_after_reopen() -> io::Result<()> {
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let journal_path = root.join("history");
        let source = root.join("draft");
        let destination = root.join("report");
        fs::write(&source, b"draft")?;
        let mut journal = OperationJournal::open(&journal_path)?;
        journal.interrupt_after_change = true;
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
        journal.interrupt_after_change = true;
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
