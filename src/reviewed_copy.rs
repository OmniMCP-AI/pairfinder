//! Evidence for applying a selected copy after rechecking a comparison.

use rustix::fd::{AsFd, BorrowedFd, OwnedFd};
use rustix::fs::{self, Access, AtFlags, FileType, Mode, OFlags, RenameFlags, Stat};
use rustix::io::Errno;
use serde::{Deserialize, Serialize};
use std::ffi::{OsStr, OsString};
use std::fs::{File, FileTimes};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

#[cfg(target_os = "macos")]
pub mod protected_conversion;
#[cfg(target_os = "macos")]
mod saved_pair;
#[cfg(target_os = "macos")]
pub use saved_pair::SavedCopyPair;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CopyDirection {
    LeftToRight,
    RightToLeft,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
struct Identity {
    device: u64,
    inode: u64,
}

impl From<Stat> for Identity {
    fn from(stat: Stat) -> Self {
        Self {
            device: stat.st_dev as _,
            inode: stat.st_ino as _,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct FileState {
    identity: Identity,
    size: i64,
    mode: u32,
    modified: i128,
    changed: i128,
}

impl From<Stat> for FileState {
    fn from(stat: Stat) -> Self {
        Self {
            identity: stat.into(),
            size: stat.st_size,
            mode: stat.st_mode as _,
            modified: stat.st_mtime as i128 * 1_000_000_000 + stat.st_mtime_nsec as i128,
            changed: stat.st_ctime as i128 * 1_000_000_000 + stat.st_ctime_nsec as i128,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DirectoryPath {
    root: Vec<u8>,
    root_identity: Identity,
    parent_identity: Identity,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ReviewedCopy {
    pub direction: CopyDirection,
    relative: Vec<u8>,
    source: DirectoryPath,
    destination: DirectoryPath,
    file: FileState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    replaced_file: Option<FileState>,
}

pub(crate) struct ReviewRoot {
    canonical: PathBuf,
    identity: Identity,
}

fn open_directory(path: &Path) -> io::Result<OwnedFd> {
    Ok(fs::open(path, directory_flags(), Mode::empty())?)
}

fn directory_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
}

fn identity(fd: impl AsFd) -> io::Result<Identity> {
    Ok(fs::fstat(fd)?.into())
}

impl ReviewRoot {
    pub(crate) fn new(path: &Path, fd: &OwnedFd) -> io::Result<Self> {
        let canonical = path.canonicalize()?;
        let opened = identity(fd)?;
        if opened != identity(open_directory(&canonical)?)? {
            return Err(io::Error::other("folder changed during comparison"));
        }
        Ok(Self {
            canonical,
            identity: opened,
        })
    }
}

fn require_missing(parent: &OwnedFd, name: &OsStr) -> io::Result<()> {
    match fs::statat(parent, name, AtFlags::SYMLINK_NOFOLLOW) {
        Err(Errno::NOENT) => Ok(()),
        Ok(_) => Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "destination already exists",
        )),
        Err(error) => Err(error.into()),
    }
}

impl ReviewedCopy {
    pub(crate) fn capture(
        direction: CopyDirection,
        relative: &Path,
        source: (&ReviewRoot, &OwnedFd),
        destination: (&ReviewRoot, &OwnedFd),
    ) -> io::Result<Self> {
        let name = relative.file_name().unwrap();
        let stat = fs::statat(source.1, name, AtFlags::SYMLINK_NOFOLLOW)?;
        require_missing(destination.1, name)?;
        Self::capture_file(direction, relative, source, destination, stat, None)
    }

    pub(crate) fn capture_replacement(
        direction: CopyDirection,
        relative: &Path,
        source: (&ReviewRoot, &OwnedFd, Stat),
        destination: (&ReviewRoot, &OwnedFd, Stat),
    ) -> io::Result<Self> {
        let original = FileState::from(destination.2);
        if FileType::from_raw_mode(destination.2.st_mode) != FileType::RegularFile
            || destination.2.st_nlink != 1
            || original.identity == Identity::from(source.2)
        {
            return Err(io::Error::other(
                "the counterpart cannot be safely replaced",
            ));
        }
        Self::capture_file(
            direction,
            relative,
            (source.0, source.1),
            (destination.0, destination.1),
            source.2,
            Some(original),
        )
    }

    fn capture_file(
        direction: CopyDirection,
        relative: &Path,
        source: (&ReviewRoot, &OwnedFd),
        destination: (&ReviewRoot, &OwnedFd),
        stat: Stat,
        replaced_file: Option<FileState>,
    ) -> io::Result<Self> {
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
            return Err(io::Error::other("selected copy requires a regular file"));
        }
        fs::accessat(
            source.1,
            relative.file_name().unwrap(),
            Access::READ_OK,
            AtFlags::EACCESS,
        )
        .map_err(|error| {
            let error = io::Error::from(error);
            io::Error::new(
                error.kind(),
                format!("Cannot read the source file: {error}"),
            )
        })?;
        fs::accessat(
            destination.1,
            ".",
            Access::WRITE_OK | Access::EXEC_OK,
            AtFlags::EACCESS,
        )
        .map_err(|error| {
            let error = io::Error::from(error);
            io::Error::new(
                error.kind(),
                format!("Cannot create a file in the destination folder: {error}"),
            )
        })?;
        if source.0.canonical.starts_with(&destination.0.canonical)
            || destination.0.canonical.starts_with(&source.0.canonical)
            || source.0.identity == destination.0.identity
        {
            return Err(io::Error::other("compared folders overlap"));
        }
        let location = |(root, parent): (&ReviewRoot, &OwnedFd)| {
            Ok::<_, io::Error>(DirectoryPath {
                root: root.canonical.as_os_str().as_bytes().to_vec(),
                root_identity: root.identity,
                parent_identity: identity(parent)?,
            })
        };
        Ok(Self {
            direction,
            relative: relative.as_os_str().as_bytes().to_vec(),
            source: location(source)?,
            destination: location(destination)?,
            file: stat.into(),
            replaced_file,
        })
    }

    fn relative_path(&self) -> io::Result<&Path> {
        relative_path(&self.relative)
    }

    pub fn paths(&self) -> io::Result<(PathBuf, PathBuf)> {
        let relative = self.relative_path()?;
        Ok((
            self.source.root_path().join(relative),
            self.destination.root_path().join(relative),
        ))
    }

    pub(crate) fn check_parents(&self) -> io::Result<()> {
        let relative = self.relative_path()?;
        self.source.open_parent(relative)?;
        self.destination.open_parent(relative)?;
        Ok(())
    }

    pub(crate) fn check_replacement(
        &self,
        input: Stat,
        parent: &File,
        original: Stat,
    ) -> io::Result<()> {
        self.check_parents()?;
        if FileState::from(input) != self.file {
            return Err(io::Error::other("source changed since comparison"));
        }
        if identity(parent)? != self.destination.parent_identity
            || self.replaced_file.as_ref() != Some(&FileState::from(original))
        {
            return Err(io::Error::other("destination changed since comparison"));
        }
        Ok(())
    }

    /// Copy without replacing any entry. The caller must authorize both paths.
    /// Returns an inspection status if the copy was published but could not be confirmed.
    pub fn apply(&self) -> io::Result<CopyConfirmation> {
        self.apply_with_cancellation(None)
    }

    /// Copy with cancellation checks up to exclusive publication.
    pub fn apply_with_cancellation(
        &self,
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<CopyConfirmation> {
        crate::check_copy_cancelled(cancelled)?;
        if self.replaced_file.is_some() {
            return Err(io::Error::other(
                "replacement requires separate confirmation",
            ));
        }
        let path = self.relative_path()?;
        let name = path.file_name().unwrap();
        let source = self.source.open_parent(path)?;
        let destination = self.destination.open_parent(path)?;
        require_missing(&destination, name)?;
        self.check_source(&source, name)?;

        let stage = Stage::new(&destination)?;
        let staged = stage.create_data()?;
        let staged_state = self.stage_data(&source, name, &staged, cancelled)?;
        self.source.open_parent(path)?;
        self.destination.open_parent(path)?;
        self.check_source(&source, name)?;
        crate::check_copy_cancelled(cancelled)?;
        fs::renameat_with(
            &stage.directory,
            "data",
            &destination,
            name,
            RenameFlags::NOREPLACE,
        )?;
        Ok(self
            .destination
            .confirm_publication(path, &destination, staged_state))
    }

    /// Publish a confirmed copy with a durable Manual Change History record.
    pub fn apply_recorded(
        &self,
        journal: &crate::operation_journal::OperationJournal,
        check_scope: impl Fn() -> io::Result<()>,
    ) -> io::Result<crate::CopyOutcome> {
        self.apply_recorded_with_cancellation(journal, check_scope, None)
    }

    /// Publish with cancellation checks until publication and record the actual outcome.
    pub fn apply_recorded_with_cancellation(
        &self,
        journal: &crate::operation_journal::OperationJournal,
        check_scope: impl Fn() -> io::Result<()>,
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<crate::CopyOutcome> {
        if self.replaced_file.is_some() {
            return Err(io::Error::other(
                "replacement requires separate confirmation",
            ));
        }
        let relative = self.relative_path()?;
        let name = relative.file_name().unwrap();
        let (source, destination) = self.paths()?;
        journal.write_file_copy_with_cancellation(
            &source,
            &destination,
            |staged| {
                self.stage_data(&self.source.open_parent(relative)?, name, staged, cancelled)
                    .map(drop)
            },
            |parent| {
                check_scope()?;
                self.destination.open_parent(relative)?;
                if identity(parent)? != self.destination.parent_identity {
                    return Err(io::Error::other("destination changed since comparison"));
                }
                self.check_source(&self.source.open_parent(relative)?, name)?;
                crate::check_copy_cancelled(cancelled)
            },
            cancelled,
        )
    }

    fn stage_data(
        &self,
        source: &OwnedFd,
        name: &OsStr,
        staged: &File,
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<FileState> {
        let input = File::from(fs::openat(
            source,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )?);
        if FileState::from(fs::fstat(&input)?) != self.file {
            return Err(io::Error::other("source changed before copying"));
        }
        crate::stage_file_data_with_cancellation(&input, staged, cancelled)?;
        staged.set_times(FileTimes::new().set_modified(input.metadata()?.modified()?))?;
        crate::finish_staged_file(staged, self.file.mode)?;
        let staged_state = FileState::from(fs::fstat(staged)?);
        if staged_state.size != self.file.size {
            return Err(io::Error::other(
                "staged copy size differs from the reviewed source",
            ));
        }
        Ok(staged_state)
    }

    fn check_source(&self, parent: &OwnedFd, name: &OsStr) -> io::Result<()> {
        let stat = fs::statat(parent, name, AtFlags::SYMLINK_NOFOLLOW)?;
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
            || FileState::from(stat) != self.file
        {
            return Err(io::Error::other("source changed since comparison"));
        }
        Ok(())
    }
}

pub enum CopyConfirmation {
    Copied(CompletedCopy),
    NeedsInspection(io::Error),
}

/// Receipt for a confirmed copy. Undo sends only the unchanged copy to Recovery.
#[derive(Debug, Serialize, Deserialize)]
pub struct CompletedCopy {
    relative: Vec<u8>,
    destination: DirectoryPath,
    file: FileState,
}

impl CompletedCopy {
    pub fn path(&self) -> io::Result<PathBuf> {
        let relative = relative_path(&self.relative)?;
        Ok(self.destination.root_path().join(relative))
    }

    /// The caller must reauthorize the copy and the chosen recovery location.
    pub fn undo(&self, recovery: &crate::recovery::Recovery) -> io::Result<String> {
        let relative = relative_path(&self.relative)?;
        recovery.move_file_checked(&self.path()?, |parent, file| {
            self.destination.open_parent(relative)?;
            if identity(parent)? != self.destination.parent_identity {
                return Err(io::Error::other("copy parent changed"));
            }
            if FileState::from(fs::fstat(file)?) != self.file {
                return Err(io::Error::other("copied file changed since publication"));
            }
            Ok(())
        })
    }
}

fn relative_path(bytes: &[u8]) -> io::Result<&Path> {
    let path = Path::new(OsStr::from_bytes(bytes));
    if path.as_os_str().is_empty()
        || path.as_os_str().as_bytes().contains(&0)
        || !path
            .components()
            .all(|part| matches!(part, Component::Normal(_)))
    {
        return Err(io::Error::other("invalid relative path"));
    }
    Ok(path)
}

impl DirectoryPath {
    fn confirm_publication(
        &self,
        path: &Path,
        destination: &OwnedFd,
        mut expected: FileState,
    ) -> CopyConfirmation {
        let confirmed = (|| {
            File::from(destination.try_clone()?).sync_all()?;
            let current = self.open_parent(path)?;
            let published = FileState::from(fs::statat(
                &current,
                path.file_name().unwrap(),
                AtFlags::SYMLINK_NOFOLLOW,
            )?);
            expected.changed = published.changed;
            if published != expected {
                return Err(io::Error::other("destination changed during publication"));
            }
            Ok(CompletedCopy {
                relative: path.as_os_str().as_bytes().to_vec(),
                destination: self.clone(),
                file: published,
            })
        })();
        match confirmed {
            Ok(receipt) => CopyConfirmation::Copied(receipt),
            Err(error) => CopyConfirmation::NeedsInspection(error),
        }
    }

    fn root_path(&self) -> &Path {
        Path::new(OsStr::from_bytes(&self.root))
    }

    fn open_parent(&self, relative: &Path) -> io::Result<OwnedFd> {
        let root = self.root_path();
        if !root.is_absolute() {
            return Err(io::Error::other("expected an absolute folder path"));
        }
        let mut parent = open_directory(root)?;
        if identity(&parent)? != self.root_identity {
            return Err(io::Error::other(format!(
                "folder changed since comparison: {}",
                root.display()
            )));
        }
        for part in relative.parent().unwrap().components() {
            parent = fs::openat(&parent, part.as_os_str(), directory_flags(), Mode::empty())?;
        }
        if identity(&parent)? != self.parent_identity {
            return Err(io::Error::other(format!(
                "parent changed since comparison: {}",
                root.join(relative).display()
            )));
        }
        Ok(parent)
    }
}

pub(crate) struct Stage<'a> {
    parent: BorrowedFd<'a>,
    name: OsString,
    pub(crate) directory: OwnedFd,
}

impl<'a> Stage<'a> {
    pub(crate) fn new(parent: &'a impl AsFd) -> io::Result<Self> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(io::Error::other)?
            .as_nanos();
        let name = OsString::from(format!(
            ".pairfinder-copy-{}-{stamp}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        Self::create(parent, name)
    }

    fn create(parent: &'a impl AsFd, name: OsString) -> io::Result<Self> {
        let parent = parent.as_fd();
        fs::mkdirat(parent, &name, Mode::RWXU)?;
        let directory = match fs::openat(parent, &name, directory_flags(), Mode::empty()) {
            Ok(directory) => directory,
            Err(error) => {
                let _ = fs::unlinkat(parent, &name, AtFlags::REMOVEDIR);
                return Err(error.into());
            }
        };
        Ok(Self {
            parent,
            name,
            directory,
        })
    }

    pub(crate) fn create_data(&self) -> io::Result<File> {
        Ok(File::from(fs::openat(
            &self.directory,
            "data",
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )?))
    }
}

impl Drop for Stage<'_> {
    fn drop(&mut self) {
        let _ = fs::unlinkat(&self.directory, "data", AtFlags::empty());
        let named = fs::statat(self.parent, &self.name, AtFlags::SYMLINK_NOFOLLOW)
            .map(Identity::from)
            .ok();
        if named.is_some() && named == identity(&self.directory).ok() {
            let _ = fs::unlinkat(self.parent, &self.name, AtFlags::REMOVEDIR);
        }
    }
}
