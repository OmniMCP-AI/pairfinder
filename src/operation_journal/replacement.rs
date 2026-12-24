use super::{
    check_directory, file_state, operation_id, protect_journal_path, require_directory_identity,
    split_open, uncertain, FileState, Identity, OperationJournal, OperationStatus, Record,
};
use crate::recovery::{AmbiguousOutcome, Recovery};
use crate::reviewed_copy::{ReviewedCopy, Stage};
use crate::{finish_staged_file, open_copy_input, stage_file_data};
use rustix::fs::{fstat, fsync, renameat_with, statat, AtFlags, RenameFlags};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::ffi::{OsStr, OsString};
use std::fs::{File, FileTimes};
use std::io;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Original {
    pub(super) id: String,
    directory: Identity,
    state: FileState,
}

struct Replacement<'a> {
    input: File,
    input_state: FileState,
    parent: File,
    name: &'a OsStr,
    parent_identity: Identity,
    original: FileState,
    recovery_identity: Identity,
}

impl<'a> Replacement<'a> {
    fn open(
        source: &Path,
        destination: &'a Path,
        recovery: &Recovery,
        comparison: Option<&ReviewedCopy>,
    ) -> io::Result<Self> {
        protect_recovery(recovery, source)?;
        protect_recovery(recovery, destination)?;
        let input = open_copy_input(source)?;
        let input_stat = fstat(&input)?;
        let input_state = FileState::of(&input_stat)?;
        let (parent, name) = split_open(destination)?;
        let parent_identity = Identity::of(&fstat(&parent)?);
        let original_stat = statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW)?;
        let original = FileState::of(&original_stat)?;
        if let Some(copy) = comparison {
            copy.check_replacement(input_stat, &parent, original_stat)?;
        }
        let recovery_identity = Identity::of(&fstat(recovery.checked_directory()?)?);
        if original.identity == input_state.identity {
            return Err(io::Error::other(
                "source and destination refer to the same file",
            ));
        }
        if original.links != 1 {
            return Err(io::Error::other(
                "a file with hard links cannot be safely replaced",
            ));
        }
        if original.identity.device != recovery_identity.device {
            return Err(io::Error::other(
                "replacement requires a same-volume Recovery folder",
            ));
        }
        Ok(Self {
            input,
            input_state,
            parent,
            name,
            parent_identity,
            original,
            recovery_identity,
        })
    }

    fn token(&self, source: &Path, destination: &Path, recovery: &Recovery) -> io::Result<String> {
        let reviewed = serde_json::to_vec(&(
            source.as_os_str().as_bytes(),
            destination.as_os_str().as_bytes(),
            recovery.root().as_os_str().as_bytes(),
            &self.input_state,
            &self.original,
            &self.parent_identity,
            &self.recovery_identity,
        ))?;
        Ok(format!("{:x}", Sha256::digest(reviewed)))
    }
}

pub enum ReplacementConfirmation {
    Replaced,
    NeedsInspection(io::Error),
}

impl ReviewedCopy {
    /// Check the exact comparison entry and Recovery location before asking for confirmation.
    pub fn review_replacement(&self, recovery: &Recovery) -> io::Result<String> {
        let (source, destination) = self.paths()?;
        Replacement::open(&source, &destination, recovery, Some(self))?.token(
            &source,
            &destination,
            recovery,
        )
    }
}

impl OperationJournal {
    /// Capture the exact collision and Recovery location for manual confirmation.
    pub fn review_replacement(
        &self,
        source: &Path,
        destination: &Path,
        recovery: &Recovery,
    ) -> io::Result<String> {
        self.protect_replacement(source, destination, recovery)?;
        Replacement::open(source, destination, recovery, None)?.token(source, destination, recovery)
    }

    /// Copy after explicit review. Publish only once the original is in Recovery.
    pub fn replace_copy(
        &self,
        source: &Path,
        destination: &Path,
        recovery: &Recovery,
        reviewed: &str,
    ) -> io::Result<PathBuf> {
        match self.apply_replacement(source, destination, recovery, reviewed, None)? {
            ReplacementConfirmation::Replaced => Ok(destination.to_path_buf()),
            ReplacementConfirmation::NeedsInspection(error) => Err(error),
        }
    }

    /// Apply one explicitly confirmed replacement and bind it to the comparison evidence.
    pub fn replace_comparison_copy(
        &self,
        copy: &ReviewedCopy,
        recovery: &Recovery,
        reviewed: &str,
    ) -> io::Result<ReplacementConfirmation> {
        let (source, destination) = copy.paths()?;
        self.apply_replacement(&source, &destination, recovery, reviewed, Some(copy))
    }

    fn protect_replacement(
        &self,
        source: &Path,
        destination: &Path,
        recovery: &Recovery,
    ) -> io::Result<()> {
        self.protect(source)?;
        self.protect(destination)?;
        self.protect(recovery.root())
    }

    fn apply_replacement(
        &self,
        source: &Path,
        destination: &Path,
        recovery: &Recovery,
        reviewed: &str,
        comparison: Option<&ReviewedCopy>,
    ) -> io::Result<ReplacementConfirmation> {
        self.protect_replacement(source, destination, recovery)?;
        let replacement = Replacement::open(source, destination, recovery, comparison)?;
        if reviewed != replacement.token(source, destination, recovery)? {
            return Err(io::Error::other(
                "the reviewed replacement changed; review it again",
            ));
        }
        let recovery_dir = recovery.checked_directory()?;
        let stage = Stage::new(recovery_dir)?;
        let staged = stage.create_data()?;
        stage_file_data(&replacement.input, &staged)?;
        staged
            .set_times(FileTimes::new().set_modified(replacement.input.metadata()?.modified()?))?;
        finish_staged_file(&staged, replacement.input_state.mode)?;
        let staged_state = opened_state(&staged)?;
        fsync(&stage.directory)?;
        recovery_dir.sync_all()?;
        let parent_path = destination.parent().unwrap();
        let check_source = || -> io::Result<()> {
            if let Some(copy) = comparison {
                copy.check_parents()?;
            }
            if opened_state(&replacement.input)? != replacement.input_state
                || opened_state(&open_copy_input(source)?)? != replacement.input_state
            {
                return Err(io::Error::other("source changed while copying"));
            }
            Ok(())
        };
        check_source()?;
        let id = operation_id()?;
        let mut record = Record {
            batch: None,
            creation: None,
            copy: true,
            copy_tree: None,
            source: Some(source.as_os_str().as_bytes().to_vec()),
            destination: destination.as_os_str().as_bytes().to_vec(),
            source_directory: None,
            destination_directory: replacement.parent_identity.clone(),
            file: Some(staged_state.clone()),
            recovery_root: Some(recovery.root().as_os_str().as_bytes().to_vec()),
            replacement: None,
            replacement_recovery_id: None,
            status: OperationStatus::Replacing,
        };
        let mut recorded = false;
        let original = recovery.move_file_recorded(
            destination,
            |parent, item| {
                if let Some(copy) = comparison {
                    copy.check_parents()?;
                }
                require_directory_identity(parent, &replacement.parent_identity)?;
                if opened_state(item)? != replacement.original {
                    return Err(io::Error::other("destination changed before replacement"));
                }
                item.sync_all()
            },
            |receipt| {
                record.replacement = Some(Original {
                    id: receipt.to_owned(),
                    directory: replacement.recovery_identity.clone(),
                    state: replacement.original.clone(),
                });
                self.save(&id, &record, false)?;
                recorded = true;
                Ok(())
            },
        );
        let report_interruption = |error| {
            uncertain(
                &id,
                destination,
                io::Error::other(format!(
                    "{error}. Check the original in Recovery at {}",
                    recovery.root().display()
                )),
            )
        };
        let receipt = match original {
            Ok(receipt) => receipt,
            Err(error) if ambiguous_move(&error) => {
                return Ok(ReplacementConfirmation::NeedsInspection(
                    report_interruption(error),
                ));
            }
            Err(error) => {
                if recorded {
                    self.discard(&id)?;
                }
                return Err(error);
            }
        };
        let result = (|| -> io::Result<()> {
            #[cfg(test)]
            if self.interrupt_after_change {
                return Err(io::Error::other(
                    "simulated interruption after preserving original",
                ));
            }
            let saved = opened_state(&recovery.recovered_file(&receipt)?)?;
            require_renamed(&replacement.original, &saved)?;
            check_directory(parent_path, &replacement.parent_identity)?;
            renameat_with(
                &stage.directory,
                "data",
                &replacement.parent,
                replacement.name,
                RenameFlags::NOREPLACE,
            )?;
            #[cfg(test)]
            if self.interrupt_after_replacement_publication {
                return Err(io::Error::other(
                    "simulated interruption after publishing replacement",
                ));
            }
            let published = file_state(&replacement.parent, replacement.name)?;
            require_renamed(&staged_state, &published)?;
            fsync(&stage.directory)?;
            replacement.parent.sync_all()?;
            check_directory(parent_path, &replacement.parent_identity)?;
            if file_state(&replacement.parent, replacement.name)? != published
                || opened_state(&recovery.recovered_file(&receipt)?)? != saved
            {
                return Err(io::Error::other(
                    "replacement or Recovery item changed during publication",
                ));
            }
            record.file = Some(published);
            record.replacement.as_mut().unwrap().state = saved;
            record.status = OperationStatus::Ready;
            self.save(&id, &record, true)
        })();
        Ok(match result {
            Ok(()) => ReplacementConfirmation::Replaced,
            Err(error) => ReplacementConfirmation::NeedsInspection(report_interruption(error)),
        })
    }

    pub(super) fn undo_replacement(
        &self,
        id: &str,
        mut record: Record,
        destination: &Path,
        authorize: impl Fn(&Path) -> io::Result<()>,
    ) -> io::Result<PathBuf> {
        let original = record.replacement.clone().unwrap();
        let root = record
            .recovery_root
            .as_ref()
            .map(|path| PathBuf::from(OsString::from_vec(path.clone())))
            .ok_or_else(|| io::Error::other("missing recorded Recovery folder"))?;
        authorize(&root)?;
        self.protect(&root)?;
        let recovery = Recovery::open(&root)?;
        protect_recovery(&recovery, destination)?;
        require_directory_identity(recovery.checked_directory()?, &original.directory)?;
        let (parent, name) = split_open(destination)?;
        require_directory_identity(&parent, &record.destination_directory)?;
        let expected = record
            .file
            .clone()
            .ok_or_else(|| io::Error::other("missing recorded replacement state"))?;
        if file_state(&parent, name)? != expected {
            return Err(io::Error::other(
                "replacement file changed since the operation",
            ));
        }
        let check_original = |item: &File| -> io::Result<()> {
            if opened_state(item)? != original.state {
                return Err(io::Error::other("original file changed in Recovery"));
            }
            Ok(())
        };
        check_original(&recovery.recovered_file(&original.id)?)?;

        let directory = record.destination_directory.clone();
        let moved = recovery.move_file_recorded(
            destination,
            |current_parent, item| {
                require_directory_identity(current_parent, &directory)?;
                if opened_state(item)? != expected {
                    return Err(io::Error::other("replacement file changed before Undo"));
                }
                item.sync_all()
            },
            |receipt| {
                record.status = OperationStatus::Undoing;
                record.replacement_recovery_id = Some(receipt.to_owned());
                self.save(id, &record, true)
            },
        );
        let replacement_id = match moved {
            Ok(receipt) => receipt,
            Err(error) if ambiguous_move(&error) => return Err(uncertain(id, destination, error)),
            Err(error) => {
                if record.replacement_recovery_id.take().is_some() {
                    record.status = OperationStatus::Ready;
                    self.save(id, &record, true)?;
                }
                return Err(error);
            }
        };
        let result = (|| -> io::Result<()> {
            #[cfg(test)]
            if self.interrupt_after_change {
                return Err(io::Error::other(
                    "simulated interruption during replacement Undo",
                ));
            }
            require_renamed(
                &expected,
                &opened_state(&recovery.recovered_file(&replacement_id)?)?,
            )?;
            recovery.restore_checked(&original.id, destination, |current_parent, item| {
                require_directory_identity(current_parent, &record.destination_directory)?;
                check_original(item)
            })?;
            check_directory(destination.parent().unwrap(), &record.destination_directory)?;
            require_renamed(&original.state, &file_state(&parent, name)?)
        })()
        .and_then(|()| {
            record.status = OperationStatus::Undone;
            self.save(id, &record, true)
        });
        result.map_err(|error| {
            uncertain(
                id,
                destination,
                io::Error::other(format!("{error}. Check Recovery at {}", root.display())),
            )
        })?;
        Ok(destination.to_path_buf())
    }
}

fn ambiguous_move(error: &io::Error) -> bool {
    error
        .get_ref()
        .is_some_and(|cause| cause.is::<AmbiguousOutcome>())
}

fn protect_recovery(recovery: &Recovery, path: &Path) -> io::Result<()> {
    protect_journal_path(recovery.root(), path)
        .map_err(|_| io::Error::other("path overlaps the protected Recovery folder"))
}

fn opened_state(file: &File) -> io::Result<FileState> {
    FileState::of(&fstat(file)?)
}

fn require_renamed(before: &FileState, after: &FileState) -> io::Result<()> {
    let mut expected = before.clone();
    expected.changed = after.changed;
    if expected != *after {
        return Err(io::Error::other("file changed during rename"));
    }
    Ok(())
}
