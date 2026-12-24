use super::{path_denied, SpringCleaningV1Grant};
use crate::{cleaning_plan::Plan, spring_cleaning};
use serde::Serialize;
use std::{io, path::PathBuf, sync::Mutex};

/// The exact changes a trusted local host must show before authorizing a move.
#[derive(Serialize)]
pub struct SpringCleaningMove<'a> {
    pub root: &'a str,
    pub source: &'a [String],
    pub destination: &'a [String],
    pub creates: &'a [Vec<String>],
}

type LocalApproval =
    dyn Fn(&SpringCleaningMove<'_>, &dyn Fn() -> bool) -> io::Result<bool> + Send + Sync;

pub(crate) struct SpringCleaningMoveAccess {
    pub(crate) grant: SpringCleaningV1Grant,
    journal: PathBuf,
    decide: Box<LocalApproval>,
    review_slot: Mutex<()>,
}

impl SpringCleaningMoveAccess {
    pub(crate) fn new(
        grant: SpringCleaningV1Grant,
        journal: PathBuf,
        decide: impl Fn(&SpringCleaningMove<'_>, &dyn Fn() -> bool) -> io::Result<bool>
            + Send
            + Sync
            + 'static,
    ) -> io::Result<Self> {
        if !journal.is_absolute() {
            return Err(io::Error::other(
                "The Spring Cleaning journal requires an absolute path.",
            ));
        }
        crate::operation_journal::protect_journal_path(&journal, &grant.scope.root)?;
        Ok(Self {
            grant,
            journal,
            decide: Box::new(decide),
            review_slot: Mutex::new(()),
        })
    }

    pub(crate) fn propose(
        &self,
        source: &[String],
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<MoveResult> {
        if source.is_empty()
            || source.len() > spring_cleaning::MAX_DEPTH + 1
            || source.iter().any(|part| {
                part.is_empty()
                    || part.len() > 255
                    || part.starts_with('.')
                    || part.contains('/')
                    || part.chars().any(char::is_control)
            })
        {
            return Err(path_denied());
        }
        let _slot = self.review_slot.try_lock().map_err(|_| {
            io::Error::other("Another Spring Cleaning move is awaiting a local decision.")
        })?;
        let read = self.grant.authorize()?;
        let drafts_with_customers = self.grant.drafts_with_customers();
        let review = read.saved_review(drafts_with_customers, cancelled)?;
        if !review.entries.iter().any(|entry| {
            entry.path == source
                && entry.status == spring_cleaning::Status::ArchiveCandidate
                && matches!(
                    entry.proposed.as_deref(),
                    Some(path @ [_, _, file])
                        if path[usize::from(drafts_with_customers)] == "Drafts"
                            && source.last() == Some(file)
                )
        }) {
            return Err(io::Error::other(
                "The saved recipe does not propose moving this draft.",
            ));
        }
        let stopped = || cancelled() || !self.grant.is_active();
        let check = || {
            read.check_active()?;
            if cancelled() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
            }
            Ok(())
        };
        let plan = Plan::for_move_review(&self.grant.scope.root, &review, &self.journal);
        let batch = plan.apply_reviewed_move(
            source,
            &self.journal,
            |root, step| {
                read.revalidate(cancelled)?;
                let pending = SpringCleaningMove {
                    root,
                    source: &step.source,
                    destination: &step.destination,
                    creates: &step.creates,
                };
                if !(self.decide)(&pending, &stopped)? {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "Local approval was declined.",
                    ));
                }
                read.revalidate(cancelled)
            },
            check,
        )?;
        Ok(MoveResult {
            status: if batch.approved_move_completed() {
                "completed"
            } else {
                "incomplete"
            },
            batch_id: batch.id,
        })
    }
}

#[derive(Serialize)]
pub(crate) struct MoveResult {
    status: &'static str,
    batch_id: String,
}
