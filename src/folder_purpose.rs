//! User-confirmed folder purposes. These records never grant filesystem access.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

#[derive(Debug, PartialEq, Eq)]
pub struct EffectivePurpose {
    pub source: PathBuf,
    pub purpose: String,
}

/// Stores approved purposes in an existing application-owned directory.
/// The caller must protect that directory and its ancestors from untrusted modification.
/// Paths identify canonical locations, so moving a folder does not move its assignment.
pub struct PurposeStore {
    directory: PathBuf,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Records {
    version: u32,
    purposes: BTreeMap<PathBuf, String>,
}

impl PurposeStore {
    pub fn open(directory: impl AsRef<Path>) -> io::Result<Self> {
        let directory = fs::canonicalize(directory)?;
        if !directory.is_dir() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "storage must be a directory",
            ));
        }
        Ok(Self { directory })
    }

    pub fn get(&self, folder: impl AsRef<Path>) -> io::Result<Option<EffectivePurpose>> {
        let folder = self.folder(folder.as_ref())?;
        self.with_records(false, |records| {
            Ok(folder.ancestors().find_map(|path| {
                records.purposes.get(path).map(|purpose| EffectivePurpose {
                    source: path.to_path_buf(),
                    purpose: purpose.clone(),
                })
            }))
        })
    }

    /// Set or edit an explicitly approved purpose for an existing folder.
    pub fn set(&self, folder: impl AsRef<Path>, purpose: &str) -> io::Result<()> {
        if purpose.trim().is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "purpose is empty",
            ));
        }
        let folder = self.folder(folder.as_ref())?;
        self.with_records(true, |records| {
            records.purposes.insert(folder, purpose.to_owned());
            Ok(())
        })
    }

    /// Remove only this folder's explicit choice, restoring inheritance.
    pub fn reset(&self, folder: impl AsRef<Path>) -> io::Result<()> {
        let folder = self.folder(folder.as_ref())?;
        self.with_records(true, |records| {
            records.purposes.remove(&folder);
            Ok(())
        })
    }

    /// Forget explicit choices at and below this folder.
    pub fn forget_tree(&self, folder: impl AsRef<Path>) -> io::Result<()> {
        let folder = self.folder(folder.as_ref())?;
        self.with_records(true, |records| {
            records
                .purposes
                .retain(|path, _| !path.starts_with(&folder));
            Ok(())
        })
    }

    fn folder(&self, folder: &Path) -> io::Result<PathBuf> {
        let folder = fs::canonicalize(folder)?;
        if !folder.is_dir() || self.directory.starts_with(&folder) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "folder must be a directory outside the storage location",
            ));
        }
        Ok(folder)
    }

    #[cfg(unix)]
    fn with_records<T>(
        &self,
        write: bool,
        f: impl FnOnce(&mut Records) -> io::Result<T>,
    ) -> io::Result<T> {
        use std::os::unix::fs::OpenOptionsExt;
        use std::os::unix::io::AsRawFd;
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(self.directory.join("purposes.lock"))?;
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let path = self.directory.join("purposes.json");
        let mut records = match File::open(&path) {
            Ok(file) => {
                let mut bytes = Vec::new();
                file.take(1_000_001).read_to_end(&mut bytes)?;
                if bytes.len() > 1_000_000 {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "purpose store is too large",
                    ));
                }
                let records: Records = serde_json::from_slice(&bytes)
                    .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
                if records.version != 1
                    || records
                        .purposes
                        .iter()
                        .any(|(p, v)| !p.is_absolute() || v.trim().is_empty())
                {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "invalid purpose store",
                    ));
                }
                records
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => Records {
                version: 1,
                ..Records::default()
            },
            Err(e) => return Err(e),
        };
        let result = f(&mut records)?;
        if write {
            let bytes = serde_json::to_vec(&records).map_err(io::Error::other)?;
            if bytes.len() > 1_000_000 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "purpose store is too large",
                ));
            }
            let mut temp = tempfile::NamedTempFile::new_in(&self.directory)?;
            temp.write_all(&bytes)?;
            temp.as_file().sync_all()?;
            temp.persist(&path).map_err(|e| e.error)?;
            File::open(&self.directory)?.sync_all()?;
        }
        Ok(result)
    }

    #[cfg(not(unix))]
    fn with_records<T>(
        &self,
        _write: bool,
        _f: impl FnOnce(&mut Records) -> io::Result<T>,
    ) -> io::Result<T> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "purpose storage is not supported on this platform",
        ))
    }
}
