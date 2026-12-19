//! Same-volume recovery for regular files.
//!
//! Callers must authorize the paths and keep the recovery directory and path
//! ancestors protected from concurrent renames. Another process with the same
//! user privileges can modify these files. A concurrent replacement of the
//! source entry can be moved instead; identity mismatches are reported and the
//! moved entry is retained in recovery for manual inspection. No operation
//! removes an item from recovery except an explicitly requested restore.

use serde::{Deserialize, Serialize};
use std::ffi::{CString, OsStr};
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Serialize, Deserialize)]
struct Record {
    original: Vec<u8>,
    device: u64,
    inode: u64,
}

#[derive(Debug)]
pub struct RecoveryItem {
    pub id: String,
    pub original_path: PathBuf,
}

pub struct Recovery {
    root: PathBuf,
    dir: File,
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn cstring(value: &OsStr) -> io::Result<CString> {
    CString::new(value.as_bytes()).map_err(|_| invalid("path contains NUL"))
}

fn open_dir(path: &Path) -> io::Result<File> {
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
    Ok((
        path.parent().ok_or_else(|| invalid("missing parent"))?,
        path.file_name()
            .ok_or_else(|| invalid("missing filename"))?,
    ))
}

impl Recovery {
    /// Open an existing, owner-only recovery directory selected by the user.
    pub fn open(root: impl AsRef<Path>) -> io::Result<Self> {
        let root = root.as_ref();
        if !root.is_absolute() {
            return Err(invalid("recovery path must be absolute"));
        }
        let dir = open_dir(root)?;
        let metadata = dir.metadata()?;
        if metadata.uid() != unsafe { libc::geteuid() } || metadata.mode() & 0o077 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "recovery directory must be owned by the user and private",
            ));
        }
        Ok(Self {
            root: root.to_path_buf(),
            dir,
        })
    }

    /// Move a regular file on the same volume. Errors after a rename may leave
    /// an item in recovery; inspect records before retrying.
    pub fn move_file(&self, source: impl AsRef<Path>) -> io::Result<String> {
        let source = source.as_ref();
        let (parent, name) = split(source)?;
        let parent = open_dir(parent)?;
        let file = open_at(&parent, name, libc::O_RDONLY | libc::O_NONBLOCK, 0)?;
        let meta = file.metadata()?;
        if !meta.is_file() {
            return Err(invalid("source is not a regular file"));
        }
        if meta.dev() != self.dir.metadata()?.dev() {
            return Err(invalid("recovery must be on the same volume"));
        }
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
        let record = Record {
            original: source.as_os_str().as_bytes().to_vec(),
            device: meta.dev(),
            inode: meta.ino(),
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
        rename_exclusive(&parent, name, &entry, OsStr::new("item"))?;
        let moved = open_at(
            &entry,
            OsStr::new("item"),
            libc::O_RDONLY | libc::O_NONBLOCK,
            0,
        )?
        .metadata()?;
        if (moved.dev(), moved.ino()) != (meta.dev(), meta.ino()) {
            return Err(io::Error::other(format!(
                "source changed during move; inspect recovery record {id}"
            )));
        }
        entry.sync_all()?;
        parent.sync_all()?;
        Ok(id)
    }

    fn entry(&self, id: &str) -> io::Result<File> {
        if id.is_empty() || !id.bytes().all(|b| b.is_ascii_digit() || b == b'-') {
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
        let mut file = open_at(entry, OsStr::new("record.json"), libc::O_RDONLY, 0)?;
        let mut data = Vec::new();
        Read::by_ref(&mut file)
            .take(1024 * 1024)
            .read_to_end(&mut data)?;
        Ok(serde_json::from_slice(&data)?)
    }

    /// List records whose item is still in recovery.
    pub fn items(&self) -> io::Result<Vec<RecoveryItem>> {
        let mut items = Vec::new();
        for item in fs::read_dir(&self.root)? {
            let item = item?;
            let Some(id) = item.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            let entry = self.entry(&id)?;
            match open_at(
                &entry,
                OsStr::new("item"),
                libc::O_RDONLY | libc::O_NONBLOCK,
                0,
            ) {
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error),
            }
            let record = Self::record(&entry)?;
            items.push(RecoveryItem {
                id,
                original_path: PathBuf::from(std::ffi::OsString::from_vec(record.original)),
            });
        }
        Ok(items)
    }

    /// Restore to a caller-selected unoccupied destination on the same volume.
    pub fn restore(&self, id: &str, destination: impl AsRef<Path>) -> io::Result<()> {
        let entry = self.entry(id)?;
        let record = Self::record(&entry)?;
        let file = open_at(
            &entry,
            OsStr::new("item"),
            libc::O_RDONLY | libc::O_NONBLOCK,
            0,
        )?;
        let meta = file.metadata()?;
        if !meta.is_file() || (meta.dev(), meta.ino()) != (record.device, record.inode) {
            return Err(io::Error::other(
                "recovery item changed; inspect it manually",
            ));
        }
        let (parent, name) = split(destination.as_ref())?;
        let parent = open_dir(parent)?;
        rename_exclusive(&entry, OsStr::new("item"), &parent, name)?;
        let restored = open_at(&parent, name, libc::O_RDONLY | libc::O_NONBLOCK, 0)?.metadata()?;
        if (restored.dev(), restored.ino()) != (meta.dev(), meta.ino()) {
            return Err(io::Error::other(
                "recovery item changed during restore; inspect destination",
            ));
        }
        entry.sync_all()?;
        parent.sync_all()?;
        Ok(())
    }
}
