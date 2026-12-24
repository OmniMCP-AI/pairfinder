//! Owned by the native Spring Cleaning review session. Changes stay within
//! the checked local tree and use pinned parents and file descriptors.
//! A syscall interrupted before its journal commit is shown for inspection.
use crate::operation_journal::{FileState, Identity, OperationJournal};
use crate::spring_cleaning::{folded, is_excluded, open_local_root, Review, Status, DIR_FLAGS};
#[cfg(target_os = "macos")]
use rustix::fs::OFlags;
use rustix::fs::{self, AtFlags, Mode, RenameFlags};
use rustix::io::Errno;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
#[cfg(target_os = "macos")]
use std::ffi::CString;
use std::ffi::OsString;
use std::fs::File;
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

type Relative = Vec<String>;
pub const MAX_SELECTED: usize = 100;

#[cfg(target_os = "macos")]
#[path = "cleaning_tags.rs"]
mod tags;

#[derive(Serialize)]
pub struct Plan {
    pub moves: Vec<ProposedMove>,
    pub tags: Vec<ProposedTag>,
    pub unavailable: Option<String>,
    pub root_display: String,
    pub skipped: Vec<ExcludedMove>,
    #[serde(skip)]
    root: PathBuf,
    #[serde(skip)]
    folders: BTreeMap<Relative, FileState>,
    #[serde(skip)]
    exclusions: Vec<PathBuf>,
}

#[derive(Serialize)]
pub struct ExcludedMove {
    source: Relative,
    reason: String,
}

#[derive(Serialize)]
pub struct ProposedMove {
    id: usize,
    pub(crate) source: Relative,
    pub(crate) destination: Relative,
    pub(crate) creates: Vec<Relative>,
    #[serde(skip)]
    checked: FileState,
}

#[derive(Serialize)]
pub struct ProposedTag {
    id: usize,
    source: Relative,
    name: &'static str,
    existing: Vec<String>,
    #[cfg(target_os = "macos")]
    #[serde(skip)]
    before: TagState,
}

#[cfg(target_os = "macos")]
#[derive(Clone, Serialize, Deserialize)]
struct TagState {
    file: FileState,
    birth: (i64, i64),
    attribute: Option<Vec<u8>>,
}

/// An edited move awaiting approval of its exact destination in the live review.
pub struct ReviewedRename(ReviewedRenames);

impl ReviewedRename {
    pub fn id(&self) -> &str {
        self.0.id()
    }

    pub fn proposed(&self) -> &ProposedMove {
        &self.0.proposed()[0]
    }

    pub fn apply(
        self,
        review_id: &str,
        selected: &[usize],
        destination: &[String],
        journal: &Path,
    ) -> io::Result<Batch> {
        self.0.apply(review_id, selected, &[destination], journal)
    }
}

/// Edited changes awaiting approval of every exact destination and folder in the live review.
pub struct ReviewedRenames {
    proposed: Vec<ProposedMove>,
    batch: Batch,
}

impl ReviewedRenames {
    pub fn id(&self) -> &str {
        &self.batch.id
    }

    pub fn proposed(&self) -> &[ProposedMove] {
        &self.proposed
    }

    pub fn proposed_folders(&self) -> &[Relative] {
        &self.batch.explicit_folders
    }

    pub fn apply(
        self,
        review_id: &str,
        selected: &[usize],
        destinations: &[impl AsRef<[String]>],
        journal: &Path,
    ) -> io::Result<Batch> {
        self.apply_with_folders(review_id, selected, destinations, &[], journal)
    }

    pub fn apply_with_folders(
        self,
        review_id: &str,
        selected: &[usize],
        destinations: &[impl AsRef<[String]>],
        folders: &[Relative],
        journal: &Path,
    ) -> io::Result<Batch> {
        if review_id != self.id()
            || selected.len() != self.proposed.len()
            || destinations.len() != self.proposed.len()
            || folders != self.proposed_folders()
            || self.proposed.iter().zip(selected).zip(destinations).any(
                |((step, id), destination)| {
                    step.id != *id || step.destination != destination.as_ref()
                },
            )
        {
            return Err(failure(
                "Approval must match the reviewed move destinations and folders.",
            ));
        }
        self.batch.check_reviewed_steps(journal)?;
        self.batch.apply(journal)
    }
}

#[derive(Serialize, Deserialize)]
pub struct Batch {
    pub id: String,
    pub root_display: String,
    root: Vec<u8>,
    directories: Vec<Directory>,
    steps: Vec<Step>,
    #[serde(skip)]
    explicit_folders: Vec<Relative>,
}

#[derive(Serialize, Deserialize)]
struct Directory {
    path: Relative,
    state: Option<FileState>,
    created: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Action {
    Create {
        path: Relative,
    },
    Move {
        source: Relative,
        destination: Relative,
        before: FileState,
    },
    #[cfg(target_os = "macos")]
    Tag {
        source: Relative,
        name: String,
        before: TagState,
    },
}

#[derive(Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Outcome {
    Pending,
    Applying,
    Completed,
    Skipped,
    Undoing,
    Undone,
}

#[derive(Serialize, Deserialize)]
struct Step {
    action: Action,
    status: Outcome,
    after: Option<FileState>,
    message: Option<String>,
    #[serde(default)]
    restore_conflict: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    restore_path: Option<Relative>,
}

impl Plan {
    pub fn for_review(root: &Path, review: &Review, journal: &Path) -> Self {
        let plan = Self::for_move_review(root, review, journal);
        #[cfg(target_os = "macos")]
        let plan = {
            let mut plan = plan;
            if plan.unavailable.is_none() {
                plan.capture_tags(review);
            }
            plan
        };
        plan
    }

    pub(crate) fn for_move_review(root: &Path, review: &Review, journal: &Path) -> Self {
        let mut plan = Self {
            moves: Vec::new(),
            tags: Vec::new(),
            unavailable: None,
            root_display: root.to_string_lossy().into_owned(),
            skipped: vec![],
            root: root.to_owned(),
            folders: BTreeMap::new(),
            exclusions: review.exclusions.clone(),
        };
        let result = (|| -> io::Result<()> {
            protect(root, journal)?;
            let root_stat = review
                .root_stat
                .as_ref()
                .ok_or_else(|| failure("Review root is unavailable."))?;
            plan.folders.insert(vec![], FileState::metadata(root_stat));
            for entry in &review.entries {
                let Some(stat) = entry.checked.as_ref() else {
                    continue;
                };
                if matches!(entry.status, Status::Folder | Status::Missing) {
                    plan.folders
                        .insert(entry.path.clone(), FileState::metadata(stat));
                }
                let Some(destination) = entry.proposed.as_ref() else {
                    continue;
                };
                let checked = if !valid(&entry.path) || !valid(destination) {
                    Err(failure("The filename is protected or unsupported."))
                } else {
                    checked_regular_state(stat)
                };
                let checked = match checked {
                    Ok(checked) => checked,
                    Err(error) => {
                        plan.skipped.push(ExcludedMove {
                            source: entry.path.clone(),
                            reason: error.to_string(),
                        });
                        continue;
                    }
                };
                plan.moves.push(ProposedMove {
                    id: plan.moves.len(),
                    source: entry.path.clone(),
                    destination: destination.clone(),
                    creates: vec![],
                    checked,
                });
            }
            for step in &mut plan.moves {
                step.creates = prefixes(&step.destination)
                    .filter(|path| !plan.folders.contains_key(*path))
                    .map(<[String]>::to_vec)
                    .collect();
            }
            Ok(())
        })();
        if let Err(error) = result {
            plan.moves.clear();
            plan.tags.clear();
            plan.unavailable = Some(error.to_string());
        }
        plan
    }

    #[cfg(feature = "experimental-mcp")]
    pub(crate) fn apply_reviewed_move(
        self,
        source: &[String],
        journal: &Path,
        approve: impl FnOnce(&str, &ProposedMove) -> io::Result<()>,
        check: impl Fn() -> io::Result<()>,
    ) -> io::Result<Batch> {
        if let Some(error) = &self.unavailable {
            return Err(failure(error));
        }
        let step = self
            .moves
            .iter()
            .find(|step| step.source == source)
            .ok_or_else(|| failure("The saved recipe does not propose a move for this file."))?;
        let root = self
            .root
            .to_str()
            .ok_or_else(|| failure("The full review folder cannot be shown as UTF-8."))?;
        let batch = self.prepare_batch(&BTreeSet::from([step.id]), vec![])?;
        batch.check_reviewed_steps(journal)?;
        approve(root, step)?;
        batch.check_reviewed_steps(journal)?;
        batch.apply_guarded(journal, check)
    }

    #[cfg(target_os = "macos")]
    fn capture_tags(&mut self, review: &Review) {
        for entry in &review.entries {
            if entry.status != Status::ArchiveCandidate {
                continue;
            }
            match self.capture_tag(&entry.path, entry.checked.as_ref()) {
                Ok(Some((before, existing))) => self.tags.push(ProposedTag {
                    id: self.moves.len() + self.tags.len(),
                    source: entry.path.clone(),
                    name: tags::NAME,
                    existing,
                    before,
                }),
                Ok(None) => {}
                Err(error) => self.skipped.push(ExcludedMove {
                    source: entry.path.clone(),
                    reason: format!("Cannot add the Review tag. {error}"),
                }),
            }
        }
    }

    #[cfg(target_os = "macos")]
    fn capture_tag(
        &self,
        source: &[String],
        stat: Option<&fs::Stat>,
    ) -> io::Result<Option<(TagState, Vec<String>)>> {
        if self.root.to_str().is_none() {
            return Err(failure("The full file path cannot be shown as UTF-8."));
        }
        if !valid(source) {
            return Err(failure("This filename is protected or unsupported."));
        }
        let mut directory = File::from(open_local_root(&self.root)?);
        for path in prefixes(source) {
            if let Some(leaf) = path.last() {
                directory = open_child(&directory, leaf)?;
            }
            same_identity(&directory, self.folders.get(path).ok_or_else(stale)?)?;
        }
        let (file, state, birth) = open_tag_file(&directory, name(source))?;
        let checked = stat.ok_or_else(stale)?;
        if state != FileState::of(checked)? || birth != file_birth(checked) {
            return Err(stale());
        }
        let Some((attribute, existing)) = tags::review(&file)? else {
            return Ok(None);
        };
        Ok(Some((
            TagState {
                file: state,
                birth,
                attribute,
            },
            existing,
        )))
    }

    /// Prepare one filename edit, keeping the reviewed parents and file state.
    pub fn review_rename(
        self,
        id: usize,
        filename: String,
        journal: &Path,
    ) -> io::Result<ReviewedRename> {
        self.review_renames(vec![(id, filename)], journal)
            .map(ReviewedRename)
    }

    /// Prepare filename edits for selected moves without creating folders or changing files.
    pub fn review_renames(
        self,
        renames: Vec<(usize, String)>,
        journal: &Path,
    ) -> io::Result<ReviewedRenames> {
        let moves = renames
            .into_iter()
            .map(|(id, filename)| {
                let step = self.moves.get(id).ok_or_else(|| failure("Select a reviewed move."))?;
                if !valid_edited_filename(&filename, name(&step.destination)) {
                    return Err(failure(
                        "Enter a different filename without separators or a leading dot (up to 255 bytes).",
                    ));
                }
                let mut destination = parent(&step.destination).to_vec();
                destination.push(filename);
                Ok((id, destination))
            })
            .collect::<io::Result<Vec<_>>>()?;
        self.review_destinations(moves, journal)
    }

    /// Preview exactly the selected moves, including those whose destinations stayed the same.
    pub fn review_destinations(
        self,
        moves: Vec<(usize, Relative)>,
        journal: &Path,
    ) -> io::Result<ReviewedRenames> {
        self.review_changes(moves, vec![], journal)
    }

    /// Preview the selected moves and explicitly requested folder trees without writing to disk.
    pub fn review_changes(
        mut self,
        moves: Vec<(usize, Relative)>,
        folders: Vec<Relative>,
        journal: &Path,
    ) -> io::Result<ReviewedRenames> {
        if self.root.to_str().is_none() {
            return Err(failure("The full destination cannot be shown as UTF-8."));
        }
        if !(1..=MAX_SELECTED).contains(&(moves.len() + folders.len())) {
            return Err(failure("Select between 1 and 100 reviewed changes."));
        }
        let mut requested = BTreeSet::new();
        let mut explicit_folders = Vec::new();
        let mut included = BTreeSet::new();
        for folder in &folders {
            if folder.is_empty()
                || folder.len() > MAX_SELECTED
                || !folder.iter().all(|name| valid_edited_component(name))
            {
                return Err(failure("Enter valid relative folder names."));
            }
            if !requested.insert(folder) {
                return Err(failure("Select each proposed folder exactly once."));
            }
            let relative = folder.iter().collect::<PathBuf>();
            if is_excluded(&relative, &self.exclusions) {
                return Err(failure("The proposed folder was left out of this review."));
            }
            protect(&self.root.join(relative), journal)?;
            if self.folders.contains_key(folder) {
                return Err(failure("The proposed folder already exists."));
            }
            for path in prefixes(folder).chain(std::iter::once(folder.as_slice())) {
                if !self.folders.contains_key(path) && included.insert(path) {
                    explicit_folders.push(path.to_vec());
                    if explicit_folders.len() > MAX_SELECTED {
                        return Err(failure("Review up to 100 new folders at a time."));
                    }
                }
            }
        }
        let mut selected = BTreeSet::new();
        for (id, destination) in moves {
            let step = self
                .moves
                .get_mut(id)
                .filter(|step| step.id == id && selected.insert(id))
                .ok_or_else(|| failure("Select each reviewed move exactly once."))?;
            if !valid(&destination)
                || (name(&destination) != name(&step.destination)
                    && !valid_edited_component(name(&destination)))
                || (parent(&destination) != parent(&step.destination)
                    && !parent(&destination)
                        .iter()
                        .all(|name| valid_edited_component(name)))
            {
                return Err(failure(
                    "Enter relative folder and file names without leading dots or unsupported characters (up to 255 bytes each).",
                ));
            }
            let relative = destination.iter().collect::<PathBuf>();
            if is_excluded(&relative, &self.exclusions) {
                return Err(failure("The move destination was left out of this review."));
            }
            protect(&self.root.join(relative), journal)?;
            step.creates = prefixes(&destination)
                .filter(|path| !self.folders.contains_key(*path))
                .map(<[String]>::to_vec)
                .collect();
            step.destination = destination;
        }
        let batch = self.prepare_batch(&selected, explicit_folders)?;
        batch.check_reviewed_steps(journal)?;
        let proposed = self
            .moves
            .into_iter()
            .filter(|step| selected.contains(&step.id))
            .collect();
        Ok(ReviewedRenames { proposed, batch })
    }

    /// The input refers only to indices in this live, single-use review.
    pub fn apply(self, selected: Vec<usize>, journal: &Path) -> io::Result<Batch> {
        let unique: BTreeSet<_> = selected.iter().copied().collect();
        if selected.is_empty()
            || selected.len() > MAX_SELECTED
            || selected.len() != unique.len()
            || selected
                .iter()
                .any(|id| *id >= self.moves.len() + self.tags.len())
        {
            return Err(failure("Approval must select reviewed steps exactly once."));
        }
        protect(&self.root, journal)?;
        self.prepare_batch(&unique, vec![])?.apply(journal)
    }

    fn prepare_batch(
        &self,
        selected: &BTreeSet<usize>,
        explicit_folders: Vec<Relative>,
    ) -> io::Result<Batch> {
        let id = format!(
            "{:020}-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(io::Error::other)?
                .as_nanos(),
            std::process::id()
        );
        let mut batch = Batch {
            id,
            root_display: self.root.to_string_lossy().into_owned(),
            root: self.root.as_os_str().as_bytes().to_vec(),
            directories: vec![],
            steps: vec![],
            explicit_folders: vec![],
        };
        for path in &explicit_folders {
            for dir in prefixes(path).chain(std::iter::once(path.as_slice())) {
                batch.track_directory(dir, &self.folders);
            }
            batch
                .steps
                .push(Step::pending(Action::Create { path: path.clone() }));
        }
        batch.explicit_folders = explicit_folders;
        for step in self.moves.iter().filter(|step| selected.contains(&step.id)) {
            for path in prefixes(&step.source).chain(prefixes(&step.destination)) {
                batch.track_directory(path, &self.folders);
            }
            for path in &step.creates {
                if !batch.steps.iter().any(
                    |step| matches!(&step.action, Action::Create { path: other } if other == path),
                ) {
                    batch
                        .steps
                        .push(Step::pending(Action::Create { path: path.clone() }));
                }
            }
            batch.steps.push(Step::pending(Action::Move {
                source: step.source.clone(),
                destination: step.destination.clone(),
                before: step.checked.clone(),
            }));
        }
        #[cfg(target_os = "macos")]
        for tag in self.tags.iter().filter(|tag| selected.contains(&tag.id)) {
            if self
                .moves
                .iter()
                .any(|step| selected.contains(&step.id) && step.source == tag.source)
            {
                return Err(failure(
                    "Choose a move or a tag for each file in this batch.",
                ));
            }
            for path in prefixes(&tag.source) {
                if batch.directory(path).is_none() {
                    let state = self.folders.get(path).ok_or_else(stale)?.clone();
                    batch.directories.push(Directory {
                        path: path.to_vec(),
                        state: Some(state),
                        created: false,
                    });
                }
            }
            batch.steps.push(Step::pending(Action::Tag {
                source: tag.source.clone(),
                name: tag.name.into(),
                before: tag.before.clone(),
            }));
        }
        Ok(batch)
    }
}

impl Batch {
    fn apply(self, journal: &Path) -> io::Result<Self> {
        self.apply_guarded(journal, || Ok(()))
    }

    fn apply_guarded(
        mut self,
        journal: &Path,
        check: impl Fn() -> io::Result<()>,
    ) -> io::Result<Self> {
        let batch = &mut self;
        check()?;
        let journal = OperationJournal::open(journal)?;
        check()?;
        batch.save(&journal, false)?;

        // Check sources and their entire destination chain before creating any
        // dependencies for a move. A failure leaves that move unattempted.
        for index in 0..batch.steps.len() {
            if let Action::Move {
                source,
                destination,
                before,
            } = &batch.steps[index].action
            {
                if let Err(error) = batch.preflight(source, destination, before, &journal) {
                    batch.steps[index].skip(error);
                }
            }
        }
        batch.save(&journal, true)?;
        for index in 0..batch.steps.len() {
            if batch.steps[index].status != Outcome::Pending {
                continue;
            }
            if let Err(error) = check() {
                batch.steps[index].skip(error);
                batch.save(&journal, true)?;
                break;
            }
            match batch.apply_step(index, &journal) {
                Ok(()) => batch.steps[index].status = Outcome::Completed,
                Err(error) if batch.steps[index].status == Outcome::Applying => {
                    batch.steps[index].message = Some(error.to_string());
                }
                Err(error) => batch.steps[index].skip(error),
            }
            batch.save(&journal, true)?;
        }
        Ok(self)
    }

    #[cfg(feature = "experimental-mcp")]
    pub(crate) fn approved_move_completed(&self) -> bool {
        self.steps
            .last()
            .is_some_and(|step| step.status == Outcome::Completed)
    }
}

impl Step {
    fn pending(action: Action) -> Self {
        Self {
            action,
            status: Outcome::Pending,
            after: None,
            message: None,
            restore_conflict: false,
            restore_path: None,
        }
    }

    fn skip(&mut self, error: io::Error) {
        self.status = Outcome::Skipped;
        self.message = Some(error.to_string());
    }
}

fn failure(message: &str) -> io::Error {
    io::Error::other(message)
}
fn stale() -> io::Error {
    failure("An item or folder changed after review.")
}

fn prefixes(path: &[String]) -> impl Iterator<Item = &[String]> {
    (0..path.len()).map(|end| &path[..end])
}

fn valid(path: &[String]) -> bool {
    !path.is_empty() && path.iter().all(|name| valid_component(name))
}

fn valid_component(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with('.')
        && !name.contains(['/', '\0'])
        && !name.chars().any(char::is_control)
}

fn valid_edited_component(component: &str) -> bool {
    !component.trim().is_empty()
        && component.len() <= 255
        && !component.contains(['\\', ':'])
        && valid_component(component)
}

fn valid_edited_filename(filename: &str, original: &str) -> bool {
    filename != original && valid_edited_component(filename)
}

fn protect(root: &Path, journal: &Path) -> io::Result<()> {
    crate::operation_journal::protect_journal_path(journal, root)?;
    let protected = [
        "/System",
        "/Library",
        "/Applications",
        "/bin",
        "/sbin",
        "/usr",
        "/etc",
        "/private/etc",
        "/dev",
        "/proc",
        "/sys",
        "/private/var/db",
        "/private/var/root",
    ];
    let system = root == Path::new("/")
        || root == Path::new("/private")
        || protected.iter().any(|path| root.starts_with(path));
    let private = root
        .components()
        .any(|part| matches!(part.as_os_str().to_str(), Some(".Trash" | ".Trashes")))
        || std::env::var_os("HOME").is_some_and(|home| {
            let home = PathBuf::from(home);
            root.starts_with(home.join("Library")) || root.starts_with(home.join(".Trash"))
        });
    if !root.is_absolute() || system || private {
        return Err(failure(
            "This location is protected from Spring Cleaning changes.",
        ));
    }
    Ok(())
}

fn name(path: &[String]) -> &str {
    path.last().unwrap()
}
fn parent(path: &[String]) -> &[String] {
    &path[..path.len() - 1]
}

fn stat_at(dir: &File, leaf: &str) -> io::Result<Option<fs::Stat>> {
    match fs::statat(dir, leaf, AtFlags::SYMLINK_NOFOLLOW) {
        Ok(stat) => Ok(Some(stat)),
        Err(Errno::NOENT) => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn absent(dir: &File, leaf: &str) -> io::Result<()> {
    if stat_at(dir, leaf)?.is_some() {
        return Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "The destination is occupied. No item was replaced.",
        ));
    }
    Ok(())
}

fn writable(dir: &File) -> io::Result<()> {
    if unsafe {
        libc::faccessat(
            dir.as_raw_fd(),
            c".".as_ptr(),
            libc::W_OK | libc::X_OK,
            libc::AT_EACCESS,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn open_child(dir: &File, name: &str) -> io::Result<File> {
    Ok(File::from(fs::openat(dir, name, DIR_FLAGS, Mode::empty())?))
}

fn file_at(dir: &File, name: &str) -> io::Result<FileState> {
    FileState::of(&stat_at(dir, name)?.ok_or_else(stale)?)
}

#[cfg(target_os = "macos")]
fn file_birth(stat: &fs::Stat) -> (i64, i64) {
    (stat.st_birthtime, stat.st_birthtime_nsec as i64)
}

fn checked_regular_state(stat: &fs::Stat) -> io::Result<FileState> {
    let state = FileState::of(stat)?;
    if stat.st_nlink != 1 {
        return Err(failure("Multiple hard links refer to this file."));
    }
    #[cfg(target_os = "macos")]
    if has_protected_flags(stat) {
        return Err(failure(
            "The file is protected, locked or needs to be downloaded.",
        ));
    }
    Ok(state)
}

#[cfg(target_os = "macos")]
pub(crate) fn has_protected_flags(stat: &fs::Stat) -> bool {
    const SF_RESTRICTED: u32 = 0x0008_0000;
    const SF_DATALESS: u32 = 0x4000_0000;
    stat.st_flags
        & (libc::UF_IMMUTABLE
            | libc::SF_IMMUTABLE
            | libc::UF_APPEND
            | libc::SF_APPEND
            | SF_RESTRICTED
            | SF_DATALESS)
        != 0
}

#[cfg(target_os = "macos")]
fn open_tag_file(dir: &File, leaf: &str) -> io::Result<(File, FileState, (i64, i64))> {
    let stat = stat_at(dir, leaf)?.ok_or_else(stale)?;
    let expected = checked_regular_state(&stat)?;
    let leaf = CString::new(leaf)?;
    let file = File::from(fs::openat(
        dir,
        leaf.as_c_str(),
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )?);
    let current = fs::fstat(&file)?;
    if checked_regular_state(&current)? != expected || file_birth(&current) != file_birth(&stat) {
        return Err(stale());
    }
    if crate::is_finder_alias(&file)? {
        return Err(failure(
            "Finder aliases cannot be tagged in a cleaning batch.",
        ));
    }
    if unsafe {
        libc::faccessat(
            dir.as_raw_fd(),
            leaf.as_ptr(),
            libc::W_OK,
            libc::AT_EACCESS | libc::AT_SYMLINK_NOFOLLOW,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok((file, expected, file_birth(&stat)))
}

fn same_identity(dir: &File, state: &FileState) -> io::Result<()> {
    if Identity::of(&fs::fstat(dir)?) != state.identity {
        return Err(stale());
    }
    Ok(())
}

fn record_name(id: &str) -> io::Result<String> {
    if id.is_empty() || id.len() > 64 || !id.bytes().all(|b| b.is_ascii_digit() || b == b'-') {
        return Err(failure("Invalid Spring Cleaning batch ID."));
    }
    Ok(format!("cleaning-{id}.batch"))
}

impl Batch {
    fn root(&self) -> PathBuf {
        OsString::from_vec(self.root.clone()).into()
    }

    fn directory(&self, path: &[String]) -> Option<&Directory> {
        self.directories.iter().find(|dir| dir.path == path)
    }

    fn track_directory(&mut self, path: &[String], reviewed: &BTreeMap<Relative, FileState>) {
        if self.directory(path).is_none() {
            let state = reviewed.get(path).cloned();
            self.directories.push(Directory {
                path: path.to_vec(),
                created: state.is_none(),
                state,
            });
        }
    }

    fn save(&self, journal: &OperationJournal, replace: bool) -> io::Result<()> {
        journal.save_named(&record_name(&self.id)?, self, replace)
    }

    fn stage(&self, index: usize) -> String {
        format!("cleaning-{}-{index}.stage", self.id)
    }

    fn locate(&self, path: &[String], accept_missing: bool) -> io::Result<Option<File>> {
        let root = self.root();
        if root.canonicalize()? != root {
            return Err(stale());
        }
        let mut fd = File::from(open_local_root(&root)?);
        for depth in 0..=path.len() {
            let entry = self.directory(&path[..depth]).ok_or_else(stale)?;
            let leaf = depth.checked_sub(1).map(|i| &path[i]);
            let Some(state) = &entry.state else {
                if accept_missing {
                    absent(&fd, leaf.ok_or_else(stale)?)?;
                    writable(&fd)?;
                    return Ok(None);
                }
                return Err(failure(
                    "A required folder was skipped or its state is uncertain.",
                ));
            };
            if let Some(leaf) = leaf {
                fd = open_child(&fd, leaf)?;
            }
            same_identity(&fd, state)?;
        }
        Ok(Some(fd))
    }

    fn open(&self, path: &[String]) -> io::Result<File> {
        self.locate(path, false)?.ok_or_else(stale)
    }

    fn preflight(
        &self,
        source: &[String],
        destination: &[String],
        before: &FileState,
        journal: &OperationJournal,
    ) -> io::Result<()> {
        let root = self.root();
        for path in [source, destination] {
            journal.protect(&root.join(path.iter().collect::<PathBuf>()))?;
        }
        if !self.check_move(source, destination, before)?
            && Identity::of(&fs::fstat(&journal.dir)?).device != before.identity.device
        {
            return Err(failure(
                "Folder creation requires the recovery journal on this volume.",
            ));
        }
        Ok(())
    }

    fn check_reviewed_steps(&self, journal: &Path) -> io::Result<()> {
        protect(&self.root(), journal)?;
        let mut folders = BTreeSet::new();
        let mut new_folders = BTreeSet::new();
        for dir in &self.directories {
            let key = folded(&dir.path);
            if dir.created && !new_folders.insert(key.clone()) {
                return Err(failure("Reviewed changes have conflicting folder names."));
            }
            folders.insert(key);
        }
        for path in &self.explicit_folders {
            // The first absent directory in each chain must still be available.
            // Its descendants cannot exist until it has been created.
            self.locate(path, true)?;
        }
        let mut destinations = BTreeSet::new();
        for step in &self.steps {
            let Action::Move {
                source,
                destination,
                before,
            } = &step.action
            else {
                continue;
            };
            let key = folded(destination);
            if folders.contains(&key) || !destinations.insert(key) {
                return Err(failure("Reviewed moves have conflicting destinations."));
            }
            self.check_move(source, destination, before)?;
        }
        Ok(())
    }

    /// Returns whether the reviewed destination parent already exists.
    fn check_move(
        &self,
        source: &[String],
        destination: &[String],
        before: &FileState,
    ) -> io::Result<bool> {
        if !valid(source) || !valid(destination) {
            return Err(failure("This filename is protected or unsupported."));
        }
        let from = self.open(parent(source))?;
        writable(&from)?;
        let source_stat = stat_at(&from, name(source))?.ok_or_else(stale)?;
        if checked_regular_state(&source_stat)? != *before {
            return Err(stale());
        }
        if let Some(to) = self.locate(parent(destination), true)? {
            writable(&to)?;
            absent(&to, name(destination))?;
            return Ok(true);
        }
        Ok(false)
    }

    // Retain the last observed metadata of created folders across our own
    // operations. If there was an unrelated edit, keep the old state so undo
    // leaves that folder alone.
    fn matching_dir(&self, path: &[String], fd: &File) -> io::Result<Option<usize>> {
        let state = FileState::metadata(&fs::fstat(fd)?);
        Ok(self
            .directories
            .iter()
            .position(|dir| dir.path == path && dir.created && dir.state.as_ref() == Some(&state)))
    }

    fn refresh_dir(&mut self, index: Option<usize>, fd: &File) -> io::Result<()> {
        if let Some(index) = index {
            self.directories[index].state = Some(FileState::metadata(&fs::fstat(fd)?));
        }
        Ok(())
    }

    fn recheck_parent(&self, path: &[String], fd: &File) -> io::Result<()> {
        same_identity(&self.open(path)?, &FileState::metadata(&fs::fstat(fd)?))
    }

    fn apply_step(&mut self, index: usize, journal: &OperationJournal) -> io::Result<()> {
        match &self.steps[index].action {
            Action::Create { path } => {
                let path = path.clone();
                if !self.explicit_folders.contains(&path) && !self.steps.iter().any(|step| step.status == Outcome::Pending
                    && matches!(&step.action, Action::Move { destination, .. } if destination.starts_with(&path))) {
                    return Err(failure("The selected files no longer need this folder."));
                }
                let directory = self.open(parent(&path))?;
                writable(&directory)?;
                absent(&directory, name(&path))?;
                if Identity::of(&fs::fstat(&directory)?).device
                    != Identity::of(&fs::fstat(&journal.dir)?).device
                {
                    return Err(failure(
                        "Folder creation requires the recovery journal on this volume.",
                    ));
                }
                let tracked = self.matching_dir(parent(&path), &directory)?;
                let stage = self.stage(index);
                self.steps[index].status = Outcome::Applying;
                self.save(journal, true)?;
                fs::mkdirat(&journal.dir, &stage, Mode::RWXU)?;
                let staged = open_child(&journal.dir, &stage)?;
                self.steps[index].after = Some(FileState::metadata(&fs::fstat(&staged)?));
                staged.sync_all()?;
                journal.dir.sync_all()?;
                self.save(journal, true)?;
                let publish = self
                    .recheck_parent(parent(&path), &directory)
                    .and_then(|()| {
                        fs::renameat_with(
                            &journal.dir,
                            &stage,
                            &directory,
                            name(&path),
                            RenameFlags::NOREPLACE,
                        )
                        .map_err(Into::into)
                    });
                if let Err(error) = publish {
                    fs::unlinkat(&journal.dir, &stage, AtFlags::REMOVEDIR)?;
                    journal.dir.sync_all()?;
                    self.steps[index].status = Outcome::Pending;
                    return Err(error);
                }
                self.recheck_parent(parent(&path), &directory)?;
                let created = open_child(&directory, name(&path))?;
                let state = FileState::metadata(&fs::fstat(&created)?);
                let mut expected = self.steps[index].after.clone().unwrap();
                expected.changed = state.changed;
                if state != expected {
                    return Err(stale());
                }
                let entry = self
                    .directories
                    .iter_mut()
                    .find(|entry| entry.path == path)
                    .unwrap();
                entry.state = Some(state.clone());
                self.steps[index].after = Some(state);
                directory.sync_all()?;
                journal.dir.sync_all()?;
                self.refresh_dir(tracked, &directory)?;
            }
            Action::Move {
                source,
                destination,
                before,
            } => {
                let (source, destination, before) =
                    (source.clone(), destination.clone(), before.clone());
                self.preflight(&source, &destination, &before, journal)?;
                self.rename(index, &source, &destination, before, false, journal)?;
            }
            #[cfg(target_os = "macos")]
            Action::Tag { source, before, .. } => {
                self.change_tag(index, &source.clone(), &before.clone(), false, journal)?;
            }
        }
        Ok(())
    }

    #[cfg(target_os = "macos")]
    fn tag_file(
        &self,
        source: &[String],
        before: &TagState,
        reverse: bool,
        journal: &OperationJournal,
    ) -> io::Result<File> {
        journal.protect(&self.root().join(source.iter().collect::<PathBuf>()))?;
        let directory = self.open(parent(source))?;
        let (file, state, birth) = open_tag_file(&directory, name(source))?;
        if state.identity != before.file.identity
            || birth != before.birth
            || (!reverse && state != before.file)
        {
            return Err(stale());
        }
        Ok(file)
    }

    #[cfg(target_os = "macos")]
    fn change_tag(
        &mut self,
        index: usize,
        source: &[String],
        before: &TagState,
        reverse: bool,
        journal: &OperationJournal,
    ) -> io::Result<()> {
        let file = self.tag_file(source, before, reverse, journal)?;
        let current = tags::read_current(&file)?;
        let next = if reverse {
            let Some(current) = current.as_deref() else {
                return Ok(());
            };
            let Some(next) = tags::remove_added(current, before.attribute.as_deref())? else {
                return Ok(());
            };
            next
        } else {
            if current != before.attribute {
                return Err(failure("Finder tags changed after review."));
            }
            Some(tags::added(current.as_deref())?.ok_or_else(stale)?)
        };
        let previous = std::mem::replace(
            &mut self.steps[index].status,
            if reverse {
                Outcome::Undoing
            } else {
                Outcome::Applying
            },
        );
        self.save(journal, true)?;
        let result = self
            .tag_file(source, before, reverse, journal)
            .and_then(|_| tags::replace(&file, current.as_deref(), next.as_deref()));
        if let Err(error) = result {
            self.steps[index].status = previous;
            return Err(error);
        }
        file.sync_all()?;
        self.tag_file(source, before, true, journal)?;
        Ok(())
    }

    fn rename(
        &mut self,
        index: usize,
        source: &[String],
        destination: &[String],
        mut before: FileState,
        reverse: bool,
        journal: &OperationJournal,
    ) -> io::Result<()> {
        let a = self.open(parent(source))?;
        let b = self.open(parent(destination))?;
        writable(&a)?;
        writable(&b)?;
        let a_track = self.matching_dir(parent(source), &a)?;
        let b_track = self.matching_dir(parent(destination), &b)?;
        if file_at(&a, name(source))? != before {
            return Err(stale());
        }
        absent(&b, name(destination))?;
        self.steps[index].status = if reverse {
            Outcome::Undoing
        } else {
            Outcome::Applying
        };
        self.save(journal, true)?;
        let publication = (|| -> io::Result<()> {
            self.recheck_parent(parent(source), &a)?;
            self.recheck_parent(parent(destination), &b)?;
            if file_at(&a, name(source))? != before {
                return Err(stale());
            }
            fs::renameat_with(
                &a,
                name(source),
                &b,
                name(destination),
                RenameFlags::NOREPLACE,
            )?;
            Ok(())
        })();
        if let Err(error) = publication {
            self.steps[index].status = if reverse {
                Outcome::Completed
            } else {
                Outcome::Pending
            };
            return Err(error);
        }
        self.recheck_parent(parent(source), &a)?;
        self.recheck_parent(parent(destination), &b)?;
        let after = file_at(&b, name(destination))?;
        before.changed = after.changed;
        if after != before {
            return Err(stale());
        }
        a.sync_all()?;
        b.sync_all()?;
        self.refresh_dir(a_track, &a)?;
        self.refresh_dir(b_track, &b)?;
        self.steps[index].after = Some(after);
        Ok(())
    }
}

pub fn history(path: &Path) -> io::Result<Vec<Batch>> {
    if matches!(path.symlink_metadata(), Err(error) if error.kind() == io::ErrorKind::NotFound) {
        return Ok(vec![]);
    }
    let journal = OperationJournal::open(path)?;
    let mut items = vec![];
    for entry in fs::Dir::read_from(&journal.dir)? {
        let entry = entry?;
        if let Some(name) = entry
            .file_name()
            .to_str()
            .ok()
            .filter(|name| name.starts_with("cleaning-") && name.ends_with(".batch"))
        {
            items.push(journal.load_named::<Batch>(name)?);
        }
    }
    items.sort_by(|a, b| b.id.cmp(&a.id));
    Ok(items)
}

fn reopen_batch(path: &Path, id: &str) -> io::Result<(Batch, OperationJournal)> {
    let label = record_name(id)?;
    let journal = OperationJournal::open(path)?;
    let batch: Batch = journal.load_named(&label)?;
    protect(&batch.root(), path)?;
    if batch.id != id
        || batch.steps.iter().any(|step| match &step.action {
            Action::Create { path } => !valid(path),
            Action::Move {
                source,
                destination,
                ..
            } => !valid(source) || !valid(destination),
            #[cfg(target_os = "macos")]
            Action::Tag { source, name, .. } => !valid(source) || name != tags::NAME,
        })
    {
        return Err(failure("Invalid Spring Cleaning recovery record."));
    }
    Ok((batch, journal))
}

pub fn undo(path: &Path, id: &str) -> io::Result<Batch> {
    let (mut batch, journal) = reopen_batch(path, id)?;
    for index in (0..batch.steps.len()).rev() {
        if batch.steps[index].status == Outcome::Applying {
            // Staging belongs only to this batch, and rmdir safely refuses any
            // nonempty folder. An uncertain public path stays for inspection.
            if matches!(batch.steps[index].action, Action::Create { .. }) {
                let _ = fs::unlinkat(&journal.dir, batch.stage(index), AtFlags::REMOVEDIR);
                journal.dir.sync_all()?;
            }
            continue;
        }
        // An interrupted undo may already have removed the tag. A matching
        // tag present at restart might have been added again by the user.
        if batch.steps[index].status != Outcome::Completed {
            continue;
        }
        let result = undo_step(&mut batch, index, &journal);
        match result {
            Ok(()) => {
                batch.steps[index].status = Outcome::Undone;
                batch.steps[index].message = None;
                batch.steps[index].restore_conflict = false;
            }
            Err(error) => {
                batch.steps[index].restore_conflict = batch.steps[index].status
                    == Outcome::Completed
                    && matches!(batch.steps[index].action, Action::Move { .. })
                    && error.kind() == io::ErrorKind::AlreadyExists
                    && batch.root().to_str().is_some();
                batch.steps[index].message = Some(error.to_string());
            }
        }
        batch.save(&journal, true)?;
    }
    Ok(batch)
}

/// Restore a completed, conflicted move under an explicitly chosen name in its original folder.
pub fn restore_as(path: &Path, id: &str, index: usize, filename: String) -> io::Result<Batch> {
    let (mut batch, journal) = reopen_batch(path, id)?;
    let step = batch
        .steps
        .get(index)
        .filter(|step| step.status == Outcome::Completed && step.restore_conflict)
        .ok_or_else(|| failure("This step has no recorded restore conflict. Try Undo first."))?;
    let Action::Move {
        source: original,
        destination: current,
        ..
    } = &step.action
    else {
        return Err(failure(
            "Only moved files can be restored under a different name.",
        ));
    };
    if !valid_edited_filename(&filename, name(original)) {
        return Err(failure(
            "Enter a different filename without separators or a leading dot (up to 255 bytes).",
        ));
    }
    let original_folder = batch.open(parent(original))?;
    if stat_at(&original_folder, name(original))?.is_none() {
        return Err(failure(
            "The original path is available again. Use Undo to restore it.",
        ));
    }
    let after = step.after.clone().ok_or_else(stale)?;
    let current = current.clone();
    let mut alternate = parent(original).to_vec();
    alternate.push(filename);
    for relative in [&current, &alternate] {
        journal.protect(&batch.root().join(relative.iter().collect::<PathBuf>()))?;
    }
    batch.steps[index].restore_path = Some(alternate.clone());
    let result = batch.rename(index, &current, &alternate, after, true, &journal);
    let step = &mut batch.steps[index];
    match result {
        Ok(()) => {
            step.status = Outcome::Undone;
            step.message = None;
            step.restore_conflict = false;
            batch.save(&journal, true)?;
            Ok(batch)
        }
        Err(error) => {
            if step.status == Outcome::Completed {
                step.restore_path = None;
                batch.save(&journal, true)?;
                return Err(error);
            }
            step.message = Some(error.to_string());
            batch.save(&journal, true)?;
            Ok(batch)
        }
    }
}

fn undo_step(batch: &mut Batch, index: usize, journal: &OperationJournal) -> io::Result<()> {
    match &batch.steps[index].action {
        Action::Move {
            source,
            destination,
            ..
        } => {
            let (source, destination) = (source.clone(), destination.clone());
            let after = batch.steps[index].after.clone().ok_or_else(stale)?;
            batch.rename(index, &destination, &source, after, true, journal)
        }
        Action::Create { path } => {
            let path = path.clone();
            let directory = batch.open(parent(&path))?;
            let created = batch.open(&path)?;
            if batch.matching_dir(&path, &created)?.is_none() {
                return Err(failure("The created folder changed. It was kept."));
            }
            let tracked = batch.matching_dir(parent(&path), &directory)?;
            batch.steps[index].status = Outcome::Undoing;
            batch.save(journal, true)?;
            batch.recheck_parent(parent(&path), &directory)?;
            let current = open_child(&directory, name(&path))?;
            if batch.matching_dir(&path, &current)?.is_none() {
                return Err(failure("The created folder changed. It was kept."));
            }
            if let Err(error) = fs::unlinkat(&directory, name(&path), AtFlags::REMOVEDIR) {
                batch.steps[index].status = Outcome::Completed;
                return Err(error.into());
            }
            directory.sync_all()?;
            batch.refresh_dir(tracked, &directory)
        }
        #[cfg(target_os = "macos")]
        Action::Tag { source, before, .. } => {
            batch.change_tag(index, &source.clone(), &before.clone(), true, journal)
        }
    }
}
