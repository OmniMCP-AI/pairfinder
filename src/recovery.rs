//! Same-volume recovery for regular files and directories.
//!
//! Callers must authorize the paths and keep the recovery directory and path
//! ancestors protected from concurrent renames. Another process with the same
//! user privileges can modify these files. A concurrent replacement of the
//! source entry can be moved instead; identity mismatches are reported and the
//! moved entry is retained in recovery for manual inspection. No operation
//! removes an item from recovery except an explicitly requested restore.

use rustix::fs::{unlinkat, AtFlags};
use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString, OsStr};
use std::fs::{File, Metadata};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, IntoRawFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[path = "recovery_mounts.rs"]
pub(crate) mod mounts;

#[derive(Serialize, Deserialize)]
struct Record {
    original: Vec<u8>,
    device: u64,
    inode: u64,
    #[serde(default)]
    kind: ItemKind,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum ItemKind {
    #[default]
    File,
    Directory,
}

impl ItemKind {
    fn from_metadata(metadata: &Metadata) -> io::Result<Self> {
        if metadata.is_file() {
            Ok(Self::File)
        } else if metadata.is_dir() {
            Ok(Self::Directory)
        } else {
            Err(invalid("Recovery accepts regular files and folders"))
        }
    }

    fn check_mounts(self, path: &Path) -> io::Result<()> {
        if self == Self::Directory {
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            mounts::reject_mounts_in(path).map_err(|error| {
                io::Error::new(
                    error.kind(),
                    format!("Recovery can’t move this folder: {error}"),
                )
            })?;
            #[cfg(not(any(target_os = "macos", target_os = "linux")))]
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "mount inspection is unavailable",
            ));
        }
        Ok(())
    }
}

#[derive(Debug)]
pub struct RecoveryItem {
    pub id: String,
    pub status: RecoveryStatus,
}

#[derive(Debug)]
pub enum RecoveryStatus {
    Ready { original_path: PathBuf },
    Damaged { error: String },
}

#[derive(Debug)]
pub struct AmbiguousOutcome {
    pub action: &'static str,
    pub id: String,
    pub last_known_recovery_item: PathBuf,
    pub restore_destination: Option<PathBuf>,
    pub cause: io::Error,
}

impl std::fmt::Display for AmbiguousOutcome {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "ambiguous {} after rename for recovery ID {}; last known recovery location {}",
            self.action,
            self.id,
            self.last_known_recovery_item.display()
        )?;
        if let Some(destination) = &self.restore_destination {
            write!(f, "; restore destination {}", destination.display())?;
        }
        write!(f, ": {}", self.cause)
    }
}

impl std::error::Error for AmbiguousOutcome {}

pub struct Recovery {
    root: PathBuf,
    dir: File,
    #[cfg(test)]
    after_rename: Option<Box<dyn Fn() + Send + Sync>>,
}

/// The filesystem identity of a reviewed item or Recovery folder.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryIdentity {
    device: u64,
    inode: u64,
    kind: u32,
    birth: Option<[i64; 2]>,
}

impl RecoveryIdentity {
    fn verify(&self, file: &File, changed: &'static str) -> io::Result<()> {
        let stat = rustix::fs::fstat(file)?;
        #[cfg(target_os = "macos")]
        let birth = Some([stat.st_birthtime, stat.st_birthtime_nsec]);
        #[cfg(not(target_os = "macos"))]
        let birth = None;
        if self.device != stat.st_dev as u64
            || self.inode != stat.st_ino as u64
            || self.kind != u32::from(stat.st_mode) & u32::from(libc::S_IFMT)
            || self.birth != birth
        {
            return Err(io::Error::other(changed));
        }
        Ok(())
    }
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn cstring(value: &OsStr) -> io::Result<CString> {
    CString::new(value.as_bytes()).map_err(|_| invalid("path contains NUL"))
}

pub(crate) fn open_dir(path: &Path) -> io::Result<File> {
    let path = cstring(path.as_os_str())?;
    let fd = unsafe {
        libc::open(
            path.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { File::from_raw_fd(fd) })
}

fn open_at(dir: &File, name: &OsStr, flags: i32, mode: u32) -> io::Result<File> {
    let name = cstring(name)?;
    let fd = unsafe {
        libc::openat(
            dir.as_raw_fd(),
            name.as_ptr(),
            flags | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            mode,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { File::from_raw_fd(fd) })
}

fn rename_exclusive(from: &File, name: &OsStr, to: &File, target: &OsStr) -> io::Result<()> {
    let name = cstring(name)?;
    let target = cstring(target)?;
    #[cfg(target_os = "macos")]
    let result = unsafe {
        libc::renameatx_np(
            from.as_raw_fd(),
            name.as_ptr(),
            to.as_raw_fd(),
            target.as_ptr(),
            libc::RENAME_EXCL,
        )
    };
    #[cfg(target_os = "linux")]
    let result = unsafe {
        libc::renameat2(
            from.as_raw_fd(),
            name.as_ptr(),
            to.as_raw_fd(),
            target.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    let result = {
        let _ = (from, name, to, target);
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "exclusive rename unavailable",
        ));
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn split(path: &Path) -> io::Result<(&Path, &OsStr)> {
    if !path.is_absolute() {
        return Err(invalid("path must be absolute"));
    }
    let leaf = path
        .as_os_str()
        .as_bytes()
        .rsplit(|byte| *byte == b'/')
        .next();
    if matches!(leaf, Some(b"" | b"." | b"..")) {
        return Err(invalid("path must end in an item name"));
    }
    Ok((
        path.parent().ok_or_else(|| invalid("missing parent"))?,
        path.file_name()
            .ok_or_else(|| invalid("missing filename"))?,
    ))
}

fn valid_id(id: &str) -> bool {
    let parts: Vec<_> = id.split('-').collect();
    parts.len() == 3
        && parts
            .iter()
            .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
}

#[cfg(target_os = "macos")]
unsafe fn errno_ptr() -> *mut libc::c_int {
    libc::__error()
}
#[cfg(target_os = "linux")]
unsafe fn errno_ptr() -> *mut libc::c_int {
    libc::__errno_location()
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn directory_names(dir: &File) -> io::Result<Vec<String>> {
    let fd = open_at(dir, OsStr::new("."), libc::O_RDONLY | libc::O_DIRECTORY, 0)?.into_raw_fd();
    let stream = unsafe { libc::fdopendir(fd) };
    if stream.is_null() {
        let error = io::Error::last_os_error();
        unsafe {
            libc::close(fd);
        }
        return Err(error);
    }
    let mut names = Vec::new();
    let result = loop {
        unsafe {
            *errno_ptr() = 0;
        }
        let entry = unsafe { libc::readdir(stream) };
        if entry.is_null() {
            let error = unsafe { *errno_ptr() };
            break if error == 0 {
                Ok(names)
            } else {
                Err(io::Error::from_raw_os_error(error))
            };
        }
        let name = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) };
        if let Ok(name) = name.to_str() {
            if valid_id(name) {
                names.push(name.to_owned());
            }
        }
    };
    unsafe {
        libc::closedir(stream);
    }
    result
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn directory_names(_: &File) -> io::Result<Vec<String>> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "recovery enumeration unavailable",
    ))
}

/// Check that an open directory is owner-only and has no extended ACL on macOS.
pub fn private_directory_metadata(dir: &File) -> io::Result<Metadata> {
    let metadata = dir.metadata()?;
    if metadata.uid() != unsafe { libc::geteuid() } || metadata.mode() & 0o077 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "recovery directory must be owned by the user and private",
        ));
    }
    // Linux POSIX ACLs reflect the effective group-class mask in the mode bits.
    #[cfg(target_os = "macos")]
    reject_extended_acl(dir)?;
    Ok(metadata)
}

#[cfg(target_os = "macos")]
fn reject_extended_acl(dir: &File) -> io::Result<()> {
    extern "C" {
        fn acl_get_fd(fd: libc::c_int) -> *mut libc::c_void;
        fn acl_free(acl: *mut libc::c_void) -> libc::c_int;
    }

    // On macOS acl_get_fd reads the extended ACL, which can grant access
    // independently of the mode bits. Libc reports ENOENT when no ACL exists.
    let acl = unsafe { acl_get_fd(dir.as_raw_fd()) };
    if acl.is_null() {
        let error = io::Error::last_os_error();
        return if error.raw_os_error() == Some(libc::ENOENT) {
            Ok(())
        } else {
            Err(io::Error::new(
                error.kind(),
                format!("cannot verify recovery directory ACL: {error}"),
            ))
        };
    }

    unsafe { acl_free(acl) };
    Err(io::Error::new(
        io::ErrorKind::PermissionDenied,
        "choose a private recovery directory without an extended ACL",
    ))
}

impl Recovery {
    pub(crate) fn root(&self) -> &Path {
        &self.root
    }

    pub(crate) fn checked_directory(&self) -> io::Result<&File> {
        self.check_root()?;
        Ok(&self.dir)
    }

    fn check_root(&self) -> io::Result<()> {
        let current = open_dir(&self.root).and_then(|dir| dir.metadata());
        let pinned = private_directory_metadata(&self.dir)?;
        match current {
            Ok(current) if (current.dev(), current.ino()) == (pinned.dev(), pinned.ino()) => Ok(()),
            _ => Err(io::Error::other(format!(
                "recovery directory at {} is unavailable or has been relocated",
                self.root.display()
            ))),
        }
    }

    fn ambiguous(
        &self,
        action: &'static str,
        id: &str,
        destination: Option<&Path>,
        error: io::Error,
    ) -> io::Error {
        io::Error::other(AmbiguousOutcome {
            action,
            id: id.to_owned(),
            last_known_recovery_item: self.root.join(id).join("item"),
            restore_destination: destination.map(Path::to_path_buf),
            cause: error,
        })
    }

    /// Open an existing, owner-only recovery directory selected by the user.
    pub fn open(root: impl AsRef<Path>) -> io::Result<Self> {
        let root = root.as_ref();
        if !root.is_absolute() {
            return Err(invalid("recovery path must be absolute"));
        }
        let dir = open_dir(root)?;
        private_directory_metadata(&dir)?;
        Ok(Self {
            root: root.to_path_buf(),
            dir,
            #[cfg(test)]
            after_rename: None,
        })
    }

    pub fn verify_identity(&self, identity: &RecoveryIdentity) -> io::Result<()> {
        identity.verify(
            &self.dir,
            "The Recovery folder has changed. Reconnect the original volume or choose a private Recovery folder.",
        )
    }

    /// Move a regular file on the same volume. Errors after a rename may leave
    /// an item in recovery; inspect records before retrying.
    pub fn move_file(&self, source: impl AsRef<Path>) -> io::Result<String> {
        self.move_file_checked(source.as_ref(), |_, _| Ok(()))
    }

    pub(crate) fn move_file_checked(
        &self,
        source: &Path,
        check: impl Fn(&File, &File) -> io::Result<()>,
    ) -> io::Result<String> {
        self.move_file_recorded(source, check, |_| Ok(()))
    }

    pub(crate) fn move_file_recorded(
        &self,
        source: &Path,
        check: impl Fn(&File, &File) -> io::Result<()>,
        record_receipt: impl FnOnce(&str) -> io::Result<()>,
    ) -> io::Result<String> {
        self.move_entry(source, false, check, record_receipt)
    }

    /// Move a regular file or a folder on the same volume into Recovery.
    /// Folders are moved as entries without traversing the contents.
    pub fn move_item(&self, source: impl AsRef<Path>) -> io::Result<String> {
        self.move_item_checked(source.as_ref(), |_, _| Ok(()))
    }

    /// Move the reviewed file or directory while allowing in-place edits to it.
    pub fn move_reviewed_item(
        &self,
        source: impl AsRef<Path>,
        identity: RecoveryIdentity,
    ) -> io::Result<String> {
        self.move_item_checked(source.as_ref(), |_, file| {
            identity.verify(
                file,
                "the selection changed after review; open Recovery again to review this item",
            )
        })
    }

    pub(crate) fn move_item_checked(
        &self,
        source: &Path,
        check: impl Fn(&File, &File) -> io::Result<()>,
    ) -> io::Result<String> {
        self.move_entry(source, true, check, |_| Ok(()))
    }

    fn checked_location(
        &self,
        parent: &Path,
        identity: &Metadata,
        name: &OsStr,
    ) -> io::Result<PathBuf> {
        let physical = std::fs::canonicalize(parent)?;
        let current = open_dir(&physical)?.metadata()?;
        if (current.dev(), current.ino()) != (identity.dev(), identity.ino()) {
            return Err(io::Error::other("the item’s parent folder moved"));
        }
        let physical = physical.join(name);
        let recovery = std::fs::canonicalize(&self.root)?;
        if recovery.starts_with(&physical) || physical.starts_with(recovery) {
            return Err(invalid("an item cannot overlap the Recovery directory"));
        }
        Ok(physical)
    }

    fn move_entry(
        &self,
        source: &Path,
        allow_directory: bool,
        check: impl Fn(&File, &File) -> io::Result<()>,
        record_receipt: impl FnOnce(&str) -> io::Result<()>,
    ) -> io::Result<String> {
        self.check_root()?;
        let (parent_path, name) = split(source)?;
        let parent = open_dir(parent_path)?;
        let parent_meta = parent.metadata()?;
        let file = open_at(&parent, name, libc::O_RDONLY | libc::O_NONBLOCK, 0)?;
        let meta = file.metadata()?;
        let kind = ItemKind::from_metadata(&meta)?;
        if kind == ItemKind::Directory && !allow_directory {
            return Err(invalid("source is not a regular file"));
        }
        check(&parent, &file)?;
        if meta.dev() != self.dir.metadata()?.dev() {
            return Err(invalid("recovery must be on the same volume"));
        }
        let physical = self.checked_location(parent_path, &parent_meta, name)?;
        kind.check_mounts(&physical)?;
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| invalid("clock before epoch"))?
            .as_nanos();
        let mut allocated = None;
        for n in 0..1000 {
            let id = format!("{}-{stamp}-{n}", std::process::id());
            let c = cstring(OsStr::new(&id))?;
            if unsafe { libc::mkdirat(self.dir.as_raw_fd(), c.as_ptr(), 0o700) } == 0 {
                allocated = Some(id);
                break;
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::AlreadyExists {
                return Err(error);
            }
        }
        let id = allocated.ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::AlreadyExists,
                "cannot allocate recovery record",
            )
        })?;
        let entry = open_at(
            &self.dir,
            OsStr::new(&id),
            libc::O_RDONLY | libc::O_DIRECTORY,
            0,
        )?;
        private_directory_metadata(&entry)?;
        let record = Record {
            original: source.as_os_str().as_bytes().to_vec(),
            device: meta.dev(),
            inode: meta.ino(),
            kind,
        };
        let mut journal = open_at(
            &entry,
            OsStr::new("record.json"),
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL,
            0o600,
        )?;
        serde_json::to_writer(&mut journal, &record)?;
        journal.flush()?;
        journal.sync_all()?;
        entry.sync_all()?;
        self.dir.sync_all()?;
        record_receipt(&id)?;
        self.check_root()?;
        let current = open_at(&parent, name, libc::O_RDONLY | libc::O_NONBLOCK, 0)?;
        let current_meta = current.metadata()?;
        if (current_meta.dev(), current_meta.ino()) != (meta.dev(), meta.ino()) {
            return Err(io::Error::other("source changed before the move"));
        }
        let physical = self.checked_location(parent_path, &parent_meta, name)?;
        kind.check_mounts(&physical)?;
        if let Err(error) = check(&parent, &current) {
            if error
                .get_ref()
                .is_some_and(|cause| cause.is::<crate::CopyCancelled>())
            {
                // The exclusive rename has not run. Discard only the receipt.
                let discard = || -> io::Result<()> {
                    unlinkat(&entry, "record.json", AtFlags::empty())?;
                    unlinkat(&self.dir, id.as_str(), AtFlags::REMOVEDIR)?;
                    self.dir.sync_all()
                };
                discard().map_err(|cleanup| {
                    io::Error::other(format!(
                        "Cancelled, but could not confirm removal of Recovery receipt {id}: {cleanup}"
                    ))
                })?;
            }
            return Err(error);
        }
        rename_exclusive(&parent, name, &entry, OsStr::new("item"))?;
        #[cfg(test)]
        if let Some(after_rename) = &self.after_rename {
            after_rename();
        }
        let result = (|| -> io::Result<()> {
            let moved = open_at(
                &entry,
                OsStr::new("item"),
                libc::O_RDONLY | libc::O_NONBLOCK,
                0,
            )?
            .metadata()?;
            if (moved.dev(), moved.ino()) != (meta.dev(), meta.ino()) {
                return Err(io::Error::other("source changed during move"));
            }
            entry.sync_all()?;
            parent.sync_all()?;
            self.check_root()?;
            Ok(())
        })();
        result.map_err(|error| self.ambiguous("move", &id, None, error))?;
        Ok(id)
    }

    fn entry(&self, id: &str) -> io::Result<File> {
        if !valid_id(id) {
            return Err(invalid("invalid recovery id"));
        }
        open_at(
            &self.dir,
            OsStr::new(id),
            libc::O_RDONLY | libc::O_DIRECTORY,
            0,
        )
    }

    fn record(entry: &File) -> io::Result<Record> {
        let mut file = open_at(
            entry,
            OsStr::new("record.json"),
            libc::O_RDONLY | libc::O_NONBLOCK,
            0,
        )?;
        if !file.metadata()?.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "recovery journal is not a regular file",
            ));
        }
        const MAX_RECORD_BYTES: u64 = 1024 * 1024;
        let mut data = Vec::new();
        Read::by_ref(&mut file)
            .take(MAX_RECORD_BYTES + 1)
            .read_to_end(&mut data)?;
        if data.len() as u64 > MAX_RECORD_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "recovery journal exceeds the size limit",
            ));
        }
        let record: Record = serde_json::from_slice(&data)?;
        let original = Path::new(OsStr::from_bytes(&record.original));
        if !original.is_absolute() || record.original.contains(&0) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "recovery journal has an invalid original path",
            ));
        }
        Ok(record)
    }

    /// List records whose item is still in recovery.
    pub fn items(&self) -> io::Result<Vec<RecoveryItem>> {
        self.check_root()?;
        let mut items = Vec::new();
        for id in directory_names(&self.dir)? {
            let status = (|| -> io::Result<Option<RecoveryStatus>> {
                let entry = self.entry(&id)?;
                let record = Self::record(&entry)?;
                let file = match open_at(
                    &entry,
                    OsStr::new("item"),
                    libc::O_RDONLY | libc::O_NONBLOCK,
                    0,
                ) {
                    Ok(file) => file,
                    Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
                    Err(error) => return Err(error),
                };
                let meta = file.metadata()?;
                if ItemKind::from_metadata(&meta)? != record.kind
                    || (meta.dev(), meta.ino()) != (record.device, record.inode)
                {
                    return Err(io::Error::other("recovery item identity changed"));
                }
                Ok(Some(RecoveryStatus::Ready {
                    original_path: PathBuf::from(std::ffi::OsString::from_vec(record.original)),
                }))
            })();
            match status {
                Ok(Some(status)) => items.push(RecoveryItem { id, status }),
                Ok(None) => {}
                Err(error) => items.push(RecoveryItem {
                    id,
                    status: RecoveryStatus::Damaged {
                        error: error.to_string(),
                    },
                }),
            }
        }
        self.check_root()?;
        Ok(items)
    }

    pub(crate) fn recovered_file(&self, id: &str) -> io::Result<File> {
        self.check_root()?;
        let (_, record, file) = self.restore_entry(id)?;
        if record.kind != ItemKind::File {
            return Err(invalid("recovery item is not a regular file"));
        }
        Ok(file)
    }

    fn restore_entry(&self, id: &str) -> io::Result<(File, Record, File)> {
        let entry = self.entry(id)?;
        let record = Self::record(&entry)?;
        let file = open_at(
            &entry,
            OsStr::new("item"),
            libc::O_RDONLY | libc::O_NONBLOCK,
            0,
        )?;
        let meta = file.metadata()?;
        if ItemKind::from_metadata(&meta)? != record.kind
            || (meta.dev(), meta.ino()) != (record.device, record.inode)
        {
            return Err(io::Error::other(
                "recovery item changed; inspect it manually",
            ));
        }
        Ok((entry, record, file))
    }

    /// Restore to a caller-selected unoccupied destination on the same volume.
    pub fn restore(&self, id: &str, destination: impl AsRef<Path>) -> io::Result<()> {
        self.restore_checked(id, destination.as_ref(), |_, _| Ok(()))
    }

    pub(crate) fn restore_checked(
        &self,
        id: &str,
        destination: &Path,
        check: impl FnOnce(&File, &File) -> io::Result<()>,
    ) -> io::Result<()> {
        self.check_root()?;
        let (entry, record, file) = self.restore_entry(id)?;
        let (parent_path, name) = split(destination)?;
        let parent = open_dir(parent_path)?;
        self.checked_location(parent_path, &parent.metadata()?, name)?;
        self.check_root()?;
        if record.kind == ItemKind::Directory {
            let item = std::fs::canonicalize(&self.root)?.join(id).join("item");
            record.kind.check_mounts(&item)?;
        }
        check(&parent, &file)?;
        rename_exclusive(&entry, OsStr::new("item"), &parent, name)?;
        #[cfg(test)]
        if let Some(after_rename) = &self.after_rename {
            after_rename();
        }
        let result = (|| -> io::Result<()> {
            let restored =
                open_at(&parent, name, libc::O_RDONLY | libc::O_NONBLOCK, 0)?.metadata()?;
            if (restored.dev(), restored.ino()) != (record.device, record.inode) {
                return Err(io::Error::other(
                    "recovery item changed during restore; inspect destination",
                ));
            }
            entry.sync_all()?;
            parent.sync_all()?;
            self.check_root()?;
            Ok(())
        })();
        result.map_err(|error| self.ambiguous("restore", id, Some(destination), error))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    fn recovery_fixture() -> (tempfile::TempDir, Recovery) {
        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path().join("recovery");
        fs::create_dir(&root).unwrap();
        fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
        let recovery = Recovery::open(&root).unwrap();
        (fixture, recovery)
    }

    fn outcome(error: &io::Error) -> &AmbiguousOutcome {
        error
            .get_ref()
            .unwrap()
            .downcast_ref::<AmbiguousOutcome>()
            .unwrap()
    }

    #[test]
    fn checked_move_revalidates_open_file_before_rename() {
        let (fixture, recovery) = recovery_fixture();
        let source = fixture.path().join("source");
        fs::write(&source, b"original").unwrap();
        let parent_inode = fs::metadata(fixture.path()).unwrap().ino();

        let error = recovery
            .move_file_checked(&source, |parent, file| {
                assert_eq!(parent.metadata()?.ino(), parent_inode);
                if file.metadata()?.len() != b"original".len() as u64 {
                    return Err(io::Error::other("source was edited"));
                }
                assert!(fs::read_dir(&recovery.root)?.next().is_none());
                fs::write(&source, b"edited")
            })
            .unwrap_err();

        assert_eq!(error.to_string(), "source was edited");
        assert_eq!(fs::read(&source).unwrap(), b"edited");
    }

    #[test]
    fn move_reports_ambiguous_outcome_if_root_relocates_after_rename() {
        let (fixture, mut recovery) = recovery_fixture();
        let source = fixture.path().join("source");
        fs::write(&source, b"contents").unwrap();
        let relocated = fixture.path().join("relocated");
        recovery.after_rename = Some(Box::new({
            let root = recovery.root.clone();
            let relocated = relocated.clone();
            move || fs::rename(&root, &relocated).unwrap()
        }));
        let error = recovery.move_file(&source).unwrap_err();
        let outcome = outcome(&error);
        let relative_item = Path::new(&outcome.id).join("item");
        assert_eq!(outcome.action, "move");
        assert_eq!(
            outcome.last_known_recovery_item,
            recovery.root.join(&relative_item)
        );
        assert_eq!(outcome.restore_destination, None);
        assert!(error.to_string().contains("ambiguous move after rename"));
        assert!(!source.exists());
        assert_eq!(
            fs::read(relocated.join(relative_item)).unwrap(),
            b"contents"
        );
        let reopened = Recovery::open(&relocated).unwrap();
        reopened.restore(&outcome.id, &source).unwrap();
        assert_eq!(fs::read(&source).unwrap(), b"contents");
    }

    #[test]
    fn restore_reports_ambiguous_outcome_if_root_relocates_after_rename() {
        let (fixture, mut recovery) = recovery_fixture();
        let source = fixture.path().join("source");
        fs::write(&source, b"contents").unwrap();
        let id = recovery.move_file(&source).unwrap();
        let destination = fixture.path().join("alternate");
        let relocated = fixture.path().join("relocated");
        recovery.after_rename = Some(Box::new({
            let root = recovery.root.clone();
            let relocated = relocated.clone();
            move || fs::rename(&root, &relocated).unwrap()
        }));
        let error = recovery.restore(&id, &destination).unwrap_err();
        let outcome = outcome(&error);
        assert_eq!(outcome.action, "restore");
        assert_eq!(outcome.id, id);
        assert_eq!(
            outcome.last_known_recovery_item,
            recovery.root.join(&id).join("item")
        );
        assert_eq!(outcome.restore_destination.as_ref(), Some(&destination));
        let message = error.to_string();
        assert!(message.contains("ambiguous restore after rename"));
        assert!(message.contains(&id));
        assert!(message.contains(recovery.root.to_str().unwrap()));
        assert!(message.contains(destination.to_str().unwrap()));
        assert!(message.contains("relocated"));
        assert_eq!(fs::read(&destination).unwrap(), b"contents");
        assert!(!source.exists());
        assert!(Recovery::open(&relocated)
            .unwrap()
            .items()
            .unwrap()
            .is_empty());
    }
}
