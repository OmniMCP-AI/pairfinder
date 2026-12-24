//! User-confirmed folder memory. These records never grant filesystem access.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

const DRAFT_INSTRUCTION: &str = "Keep recognized drafts in place.";

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct EffectivePurpose {
    pub source: PathBuf,
    pub purpose: String,
}

#[derive(Serialize)]
pub struct TrustedInstruction {
    source: PathBuf,
    instruction: &'static str,
}

#[derive(Serialize)]
pub struct FolderMemory {
    pub folder: PathBuf,
    pub purpose: Option<EffectivePurpose>,
    pub keep_drafts_at: Option<PathBuf>,
    pub trusted_instruction: Option<TrustedInstruction>,
    /// Paths relative to the reviewed folder. The empty path covers the whole review.
    #[serde(skip)]
    pub protected_draft_folders: BTreeSet<PathBuf>,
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
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    keep_drafts: BTreeSet<PathBuf>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    draft_instruction_sources: BTreeMap<PathBuf, PathBuf>,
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
        Ok(self.memory(folder)?.purpose)
    }

    pub fn memory(&self, folder: impl AsRef<Path>) -> io::Result<FolderMemory> {
        let folder = self.folder(folder.as_ref())?;
        // Writers replace the entire record file atomically.
        let records = self.read_records()?;
        let purpose = folder.ancestors().find_map(|path| {
            records.purposes.get(path).map(|purpose| EffectivePurpose {
                source: path.to_path_buf(),
                purpose: purpose.clone(),
            })
        });
        let keep_drafts_at = folder
            .ancestors()
            .find(|path| records.keep_drafts.contains(*path))
            .map(Path::to_path_buf);
        let trusted_instruction = keep_drafts_at.as_ref().and_then(|path| {
            records
                .draft_instruction_sources
                .get(path)
                .map(|name| TrustedInstruction {
                    source: path.join(name),
                    instruction: DRAFT_INSTRUCTION,
                })
        });
        let protected_draft_folders = if keep_drafts_at.is_some() {
            BTreeSet::from([PathBuf::new()])
        } else {
            records
                .keep_drafts
                .iter()
                .filter_map(|path| path.strip_prefix(&folder).ok().map(Path::to_path_buf))
                .collect()
        };
        Ok(FolderMemory {
            folder,
            purpose,
            keep_drafts_at,
            trusted_instruction,
            protected_draft_folders,
        })
    }

    /// Save or forget the explicit draft protection at this folder.
    /// Removing a local rule still leaves any ancestor's rule in effect.
    pub fn set_draft_protection(&self, folder: impl AsRef<Path>, keep: bool) -> io::Result<()> {
        let folder = self.folder(folder.as_ref())?;
        self.update_records(|records| {
            records.draft_instruction_sources.remove(&folder);
            if keep {
                records.keep_drafts.insert(folder);
            } else {
                records.keep_drafts.remove(&folder);
            }
            Ok(())
        })
    }

    /// Save the supported rule from a file explicitly selected for this folder.
    /// Later reviews use the saved rule and never reopen the source document.
    #[cfg(unix)]
    pub fn trust_instruction(&self, folder: &Path, source: &Path) -> io::Result<()> {
        let folder = self.folder(folder)?;
        let source = read_draft_instruction(&folder, source)?;
        self.update_records(|records| {
            records.keep_drafts.insert(folder.clone());
            records.draft_instruction_sources.insert(folder, source);
            Ok(())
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
        self.update_records(|records| {
            records.purposes.insert(folder, purpose.to_owned());
            Ok(())
        })
    }

    /// Remove only this folder's explicit choice, restoring inheritance.
    pub fn reset(&self, folder: impl AsRef<Path>) -> io::Result<()> {
        let folder = self.folder(folder.as_ref())?;
        self.update_records(|records| {
            records.purposes.remove(&folder);
            Ok(())
        })
    }

    /// Forget explicit choices at and below this folder.
    pub fn forget_tree(&self, folder: impl AsRef<Path>) -> io::Result<()> {
        let folder = self.folder(folder.as_ref())?;
        self.update_records(|records| {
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

    fn read_records(&self) -> io::Result<Records> {
        let path = self.directory.join("purposes.json");
        let mut options = OpenOptions::new();
        options.read(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
        }
        match options.open(&path) {
            Ok(file) => {
                if !file.metadata()?.is_file() {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "invalid purpose store",
                    ));
                }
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
                    || records.keep_drafts.iter().any(|path| !path.is_absolute())
                    || records
                        .draft_instruction_sources
                        .iter()
                        .any(|(folder, source)| {
                            !records.keep_drafts.contains(folder)
                                || source.file_name() != Some(source.as_os_str())
                        })
                {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "invalid purpose store",
                    ));
                }
                Ok(records)
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Records {
                version: 1,
                ..Records::default()
            }),
            Err(e) => Err(e),
        }
    }

    #[cfg(unix)]
    fn update_records(&self, f: impl FnOnce(&mut Records) -> io::Result<()>) -> io::Result<()> {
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
        let mut records = self.read_records()?;
        f(&mut records)?;
        let path = self.directory.join("purposes.json");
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
        Ok(())
    }

    #[cfg(not(unix))]
    fn update_records(&self, _f: impl FnOnce(&mut Records) -> io::Result<()>) -> io::Result<()> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "purpose storage is not supported on this platform",
        ))
    }
}

/// Inspect a supported instruction without changing folder memory.
#[cfg(unix)]
pub fn review_instruction(folder: &Path, source: &Path) -> io::Result<TrustedInstruction> {
    let folder = fs::canonicalize(folder)?;
    let name = read_draft_instruction(&folder, source)?;
    Ok(TrustedInstruction {
        source: folder.join(name),
        instruction: DRAFT_INSTRUCTION,
    })
}

#[cfg(unix)]
fn read_draft_instruction(folder: &Path, source: &Path) -> io::Result<PathBuf> {
    use rustix::fs::{self as unix_fs, Mode, OFlags};

    let outside_folder = || {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "Choose a text file directly in this folder.",
        )
    };
    let name = source.file_name().ok_or_else(outside_folder)?;
    let parent = source.parent().ok_or_else(outside_folder)?;
    if parent.canonicalize()? != folder {
        return Err(outside_folder());
    }
    let directory = unix_fs::open(
        folder,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )?;
    let file = File::from(unix_fs::openat(
        &directory,
        name,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )?);
    if !file.metadata()?.is_file() {
        return Err(outside_folder());
    }
    const MAX_INSTRUCTION_BYTES: u64 = 4096;
    let mut contents = String::new();
    file.take(MAX_INSTRUCTION_BYTES + 1)
        .read_to_string(&mut contents)?;
    if contents.len() as u64 > MAX_INSTRUCTION_BYTES || contents.trim() != DRAFT_INSTRUCTION {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("The file must contain only “{DRAFT_INSTRUCTION}” and be 4 KB or smaller."),
        ));
    }
    Ok(PathBuf::from(name))
}
