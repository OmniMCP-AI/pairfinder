//! Verified, separately versioned file-tree copies and their local catalog.
//! Archive creation and restore leave the source in place. Retirement is separate.

use crate::recovery::Recovery;
use crate::spring_cleaning::{open_local_root, PreviewStamp, RootIdentity};
use crate::{
    candidate_path, check_copy_cancelled, stage_file_data_with_cancellation, CollisionPolicy,
};
use rustix::fs::{self as at, Dir, FileType, Mode, OFlags, RenameFlags};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fs::{self, File, Metadata};
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const MANIFEST: &str = "manifest.json";
const FORMAT: u32 = 1;
const MAX_MANIFEST_BYTES: u64 = 32 * 1024 * 1024;
const MAX_ENTRIES: usize = 100_000;
const MAX_DEPTH: usize = 64;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub enum Contents {
    Directory,
    File { size: u64, sha256: String },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub path: PathBuf,
    #[serde(flatten)]
    pub contents: Contents,
}

#[derive(Debug, Serialize)]
pub struct Preview {
    pub source: PathBuf,
    pub destination: PathBuf,
    pub entries: Vec<Entry>,
    pub approval: String,
    #[serde(skip)]
    original: Option<(PathBuf, FileStamp)>,
}

#[derive(Deserialize)]
pub struct ReviewedFile {
    root_identity: RootIdentity,
    preview_stamp: PreviewStamp,
    size: u64,
}

impl ReviewedFile {
    fn check_root(&self, path: &Path, source: &Directory) -> io::Result<()> {
        let current = open_local_root(path).map_err(|_| stale_review())?;
        if RootIdentity::from_stat(&at::fstat(&current)?) != self.root_identity
            || RootIdentity::from_stat(&at::fstat(&source.handle)?) != self.root_identity
        {
            return Err(stale_review());
        }
        Ok(())
    }

    fn check(&self, file: &File) -> io::Result<()> {
        let stat = at::fstat(file)?;
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
            || self.preview_stamp != PreviewStamp::from_stat(&stat)
            || u64::try_from(stat.st_size).ok() != Some(self.size)
        {
            return Err(stale_review());
        }
        Ok(())
    }
}

fn stale_review() -> io::Error {
    invalid("The original or its folder changed. Review the folder again in Spring Cleaning.")
}

#[derive(Clone, Copy)]
enum Selection<'a> {
    Children(&'a [PathBuf]),
    ReviewedFile {
        root: &'a Path,
        path: &'a Path,
        reviewed: &'a ReviewedFile,
    },
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Archive {
    pub id: String,
    pub package: PathBuf,
    pub source: PathBuf,
    pub created_at: u64,
    format: u32,
    pub entries: Vec<Entry>,
    #[serde(skip)]
    pub retirement: Option<Retirement>,
}

#[derive(Serialize, Deserialize)]
struct CatalogRecord {
    #[serde(flatten)]
    archive: Archive,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    retirement: Option<serde_json::Value>,
}

impl CatalogRecord {
    fn take_retirement(&mut self, catalog: &Directory) -> Option<Retirement> {
        // Invalid optional retirement data must not hide a restorable archive.
        let retirement: Retirement = serde_json::from_value(self.retirement.take()?).ok()?;
        (retirement.source == self.archive.source
            && retirement.package == self.archive.package
            && retirement.catalog == catalog.path
            && retirement.catalog_identity == catalog.identity
            && matches!(retirement.entry.contents, Contents::File { .. })
            && self.archive.entries.contains(&retirement.entry))
        .then_some(retirement)
    }
}

/// A separate review may authorize moving this one verified original into Recovery.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Retirement {
    source: PathBuf,
    source_identity: Identity,
    entry: Entry,
    original_stamp: FileStamp,
    package: PathBuf,
    archive_folder_identity: Identity,
    package_identity: Identity,
    archived_stamp: FileStamp,
    manifest_stamp: FileStamp,
    catalog: PathBuf,
    catalog_identity: Identity,
}

#[derive(Debug, Serialize)]
pub struct SearchMatch {
    pub id: String,
    pub package: PathBuf,
    pub source: PathBuf,
    pub created_at: u64,
    pub retirement_available: bool,
    #[serde(flatten)]
    pub entry: Entry,
}

#[derive(Debug, Default, Serialize)]
pub struct SearchReport {
    pub matches: Vec<SearchMatch>,
    pub errors: Vec<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "snake_case", tag = "status", content = "path")]
pub enum RestoreOutcome {
    Restored(PathBuf),
    Conflict(PathBuf),
}

struct Directory {
    path: PathBuf,
    handle: File,
    identity: Identity,
}

impl Directory {
    fn open(path: &Path) -> io::Result<Self> {
        if !path.is_absolute() {
            return Err(invalid("Choose an absolute folder path."));
        }
        let path = path.canonicalize()?;
        let handle = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(&path)?;
        let identity = identity(&handle.metadata()?);
        Ok(Self {
            path,
            handle,
            identity,
        })
    }

    fn recheck(&self) -> io::Result<()> {
        if Self::open(&self.path)?.identity != self.identity {
            return Err(io::Error::other(format!(
                "Folder changed or was disconnected: {}",
                self.path.display()
            )));
        }
        Ok(())
    }
}

type Identity = (u64, u64);
type FileStamp = (u64, u64, u64, i64, i64, i64, i64);

fn identity(metadata: &Metadata) -> Identity {
    (metadata.dev(), metadata.ino())
}

fn stamp(metadata: &Metadata) -> FileStamp {
    (
        metadata.dev(),
        metadata.ino(),
        metadata.len(),
        metadata.mtime(),
        metadata.mtime_nsec(),
        metadata.ctime(),
        metadata.ctime_nsec(),
    )
}

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message.into())
}

fn valid_path(path: &Path) -> bool {
    let bytes = path.as_os_str().as_bytes();
    !bytes.is_empty()
        && bytes
            .split(|byte| *byte == b'/')
            .all(|part| !matches!(part, b"" | b"." | b"..") && !part.contains(&0))
        && path.to_str().is_some()
}

fn leaf(path: &Path) -> io::Result<&OsStr> {
    if !valid_path(path) || path.components().count() != 1 {
        return Err(invalid(format!(
            "Expected a single UTF-8 name: {}",
            path.display()
        )));
    }
    Ok(path.as_os_str())
}

// Compare directory identities as well as paths so case aliases and links do
// not turn a selected folder or its ancestor into a valid destination.
fn contains(parent: &Path, child: &Path) -> io::Result<bool> {
    let parent = parent.canonicalize()?;
    let child = child.canonicalize()?;
    let parent_id = identity(&fs::metadata(&parent)?);
    for ancestor in child.ancestors() {
        if identity(&fs::metadata(ancestor)?) == parent_id {
            return Ok(true);
        }
    }
    Ok(false)
}

fn disjoint(left: &Path, right: &Path) -> io::Result<()> {
    if contains(left, right)? || contains(right, left)? {
        return Err(invalid(format!(
            "Choose independent locations. {} overlaps {}.",
            left.display(),
            right.display()
        )));
    }
    Ok(())
}

fn open_entry(parent: &File, name: &OsStr) -> io::Result<File> {
    let stat = at::statat(parent, name, at::AtFlags::SYMLINK_NOFOLLOW)?;
    let mut flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    match FileType::from_raw_mode(stat.st_mode) {
        FileType::Directory => flags |= OFlags::DIRECTORY,
        FileType::RegularFile => {}
        _ => {
            return Err(invalid(format!(
                "Links and special files cannot be archived or restored: {}",
                name.to_string_lossy()
            )))
        }
    }
    let file = File::from(at::openat(parent, name, flags, Mode::empty())?);
    let metadata = file.metadata()?;
    if !(metadata.is_dir() || metadata.is_file()) {
        return Err(invalid("The entry changed while it was opened."));
    }
    Ok(file)
}

fn open_relative(root: &File, path: &Path) -> io::Result<File> {
    if !valid_path(path) {
        return Err(invalid("Invalid path in archive."));
    }
    let mut current = root.try_clone()?;
    let device = current.metadata()?.dev();
    for component in path.components() {
        let Component::Normal(name) = component else {
            return Err(invalid("Invalid path in archive."));
        };
        current = open_entry(&current, name)?;
        if current.metadata()?.dev() != device {
            return Err(invalid("An item crosses into another mounted volume."));
        }
    }
    Ok(current)
}

fn hash(file: &mut File, cancelled: Option<&dyn Fn() -> bool>) -> io::Result<(u64, String)> {
    let mut hash = Sha256::new();
    let size = if cancelled.is_none() {
        io::copy(file, &mut hash)?
    } else {
        let mut buffer = [0; 64 * 1024];
        let mut size = 0_u64;
        loop {
            check_copy_cancelled(cancelled)?;
            match file.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => {
                    hash.update(&buffer[..count]);
                    size += count as u64;
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
        size
    };
    Ok((size, format!("{:x}", hash.finalize())))
}

fn check_stamp(file: &File, expected: FileStamp, message: &str) -> io::Result<()> {
    let meta = file.metadata()?;
    if !meta.is_file() || stamp(&meta) != expected {
        return Err(io::Error::other(message));
    }
    Ok(())
}

fn verify_file(
    file: &File,
    expected: FileStamp,
    contents: &Contents,
    message: &str,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<()> {
    check_stamp(file, expected, message)?;
    let (size, sha256) = hash(&mut file.try_clone()?, cancelled)?;
    if contents != &(Contents::File { size, sha256 }) {
        return Err(io::Error::other(message));
    }
    check_stamp(file, expected, message)
}

fn scan(
    parent: &File,
    path: &Path,
    name: &OsStr,
    device: u64,
    depth: usize,
    entries: &mut BTreeMap<PathBuf, Contents>,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<()> {
    check_copy_cancelled(cancelled)?;
    if depth > MAX_DEPTH || entries.len() >= MAX_ENTRIES {
        return Err(invalid(
            "Selection exceeds 100,000 entries or 64 directory levels.",
        ));
    }
    if !valid_path(path) {
        return Err(invalid(format!(
            "Archive paths must be UTF-8: {}",
            path.display()
        )));
    }
    let mut file = open_entry(parent, name)?;
    let before = file.metadata()?;
    if before.dev() != device {
        return Err(invalid(format!(
            "Selection crosses into another volume: {}",
            path.display()
        )));
    }
    if before.is_dir() {
        entries.insert(path.to_path_buf(), Contents::Directory);
        for child in Dir::read_from(&file)? {
            let child = child?;
            let name = OsStr::from_bytes(child.file_name().to_bytes());
            if !matches!(name.as_bytes(), b"." | b"..") {
                scan(
                    &file,
                    &path.join(name),
                    name,
                    device,
                    depth + 1,
                    entries,
                    cancelled,
                )?;
            }
        }
    } else {
        let (size, sha256) = hash(&mut file, cancelled)?;
        entries.insert(path.to_path_buf(), Contents::File { size, sha256 });
    }
    if stamp(&file.metadata()?) != stamp(&before) {
        return Err(io::Error::other(format!(
            "Selection changed while reading {}",
            path.display()
        )));
    }
    Ok(())
}

fn prepare(
    source: &Directory,
    destination: &Directory,
    catalog: &Directory,
    selection: Selection<'_>,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<Preview> {
    check_copy_cancelled(cancelled)?;
    disjoint(&destination.path, &catalog.path)?;
    let single = match selection {
        Selection::Children([path]) => Some(path.as_path()),
        Selection::ReviewedFile { path, .. } => Some(path),
        _ => None,
    };
    let original = match single {
        Some(path) if source.identity.0 != destination.identity.0 => {
            let metadata = open_relative(&source.handle, path)?.metadata()?;
            metadata
                .is_file()
                .then(|| (path.to_owned(), stamp(&metadata)))
        }
        _ => None,
    };
    let mut entries = BTreeMap::new();
    match selection {
        Selection::Children(selected) => {
            if selected.is_empty() {
                return Err(invalid("Select at least one file or folder."));
            }
            for path in selected {
                let name = leaf(path)?;
                let item = source.path.join(path);
                // Reject links before resolving the selection for overlap checks.
                open_entry(&source.handle, name)?;
                disjoint(&item, &destination.path)?;
                disjoint(&item, &catalog.path)?;
                if !entries.contains_key(path) {
                    scan(
                        &source.handle,
                        path,
                        name,
                        source.identity.0,
                        0,
                        &mut entries,
                        cancelled,
                    )?;
                }
            }
        }
        Selection::ReviewedFile {
            root,
            path,
            reviewed,
        } => {
            reviewed.check_root(root, source)?;
            if path.components().count() > crate::spring_cleaning::MAX_DEPTH {
                return Err(stale_review());
            }
            let mut file = open_relative(&source.handle, path).map_err(|_| stale_review())?;
            reviewed.check(&file)?;
            let item = source.path.join(path);
            disjoint(&item, &destination.path)?;
            disjoint(&item, &catalog.path)?;
            let (size, sha256) = hash(&mut file, cancelled)?;
            reviewed.check(&file)?;
            reviewed.check(&open_relative(&source.handle, path).map_err(|_| stale_review())?)?;
            reviewed.check_root(root, source)?;
            // Include ancestor names so the archive restores the selected file at its original relative path.
            entries.extend(
                path.ancestors()
                    .skip(1)
                    .filter(|parent| !parent.as_os_str().is_empty())
                    .map(|parent| (parent.to_path_buf(), Contents::Directory)),
            );
            entries.insert(path.to_path_buf(), Contents::File { size, sha256 });
        }
    }
    source.recheck()?;
    destination.recheck()?;
    catalog.recheck()?;
    if let Some((path, expected)) = &original {
        check_stamp(
            &open_relative(&source.handle, path)?,
            *expected,
            "The original changed. Review a new archive preview.",
        )?;
    }
    let entries: Vec<Entry> = entries
        .into_iter()
        .map(|(path, contents)| Entry { path, contents })
        .collect();
    let approval = serde_json::to_vec(&(
        FORMAT,
        &source.path,
        source.identity,
        &destination.path,
        destination.identity,
        &catalog.path,
        catalog.identity,
        &entries,
        &original,
    ))?;
    if approval.len() as u64 > MAX_MANIFEST_BYTES / 2 {
        return Err(invalid(
            "The selection is too large for the archive catalog.",
        ));
    }
    Ok(Preview {
        source: source.path.clone(),
        destination: destination.path.clone(),
        entries,
        approval: format!("{:x}", Sha256::digest(&approval)),
        original,
    })
}

pub fn preview(
    source: &Path,
    destination: &Path,
    catalog: &Path,
    selected: &[PathBuf],
) -> io::Result<Preview> {
    preview_selection(source, destination, catalog, Selection::Children(selected))
}

pub fn preview_reviewed_file(
    source: &Path,
    destination: &Path,
    catalog: &Path,
    path: &Path,
    reviewed: &ReviewedFile,
) -> io::Result<Preview> {
    preview_selection(
        source,
        destination,
        catalog,
        Selection::ReviewedFile {
            root: source,
            path,
            reviewed,
        },
    )
}

fn preview_selection(
    source: &Path,
    destination: &Path,
    catalog: &Path,
    selection: Selection<'_>,
) -> io::Result<Preview> {
    prepare(
        &Directory::open(source)?,
        &Directory::open(destination)?,
        &Directory::open(catalog)?,
        selection,
        None,
    )
}

pub fn create(
    source: &Path,
    destination: &Path,
    catalog: &Path,
    requested: &str,
    selected: &[PathBuf],
) -> io::Result<Archive> {
    create_with_cancellation(source, destination, catalog, requested, selected, None)
}

/// Create a verified archive, accepting cancellation until publication begins.
pub fn create_with_cancellation(
    source: &Path,
    destination: &Path,
    catalog: &Path,
    requested: &str,
    selected: &[PathBuf],
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<Archive> {
    create_selection(
        source,
        destination,
        catalog,
        requested,
        Selection::Children(selected),
        cancelled,
    )
}

pub fn create_reviewed_file(
    source: &Path,
    destination: &Path,
    catalog: &Path,
    requested: &str,
    path: &Path,
    reviewed: &ReviewedFile,
) -> io::Result<Archive> {
    create_reviewed_file_with_cancellation(
        source,
        destination,
        catalog,
        requested,
        path,
        reviewed,
        None,
    )
}

/// Create a verified archive of the reviewed file, accepting cancellation until publication begins.
pub fn create_reviewed_file_with_cancellation(
    source: &Path,
    destination: &Path,
    catalog: &Path,
    requested: &str,
    path: &Path,
    reviewed: &ReviewedFile,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<Archive> {
    create_selection(
        source,
        destination,
        catalog,
        requested,
        Selection::ReviewedFile {
            root: source,
            path,
            reviewed,
        },
        cancelled,
    )
}

fn create_selection(
    source: &Path,
    destination: &Path,
    catalog: &Path,
    requested: &str,
    selection: Selection<'_>,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<Archive> {
    check_copy_cancelled(cancelled)?;
    let source = Directory::open(source)?;
    let destination = Directory::open(destination)?;
    let catalog = Directory::open(catalog)?;
    let preview = prepare(&source, &destination, &catalog, selection, cancelled)?;
    if preview.approval != requested {
        return Err(invalid(
            "The selection or destination changed. Review a new preview.",
        ));
    }
    let stage = tempfile::Builder::new()
        .prefix(".pairfinder-archive-")
        .rand_bytes(16)
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(&destination.path)?;
    let staged = Directory::open(stage.path())?;
    crate::recovery::private_directory_metadata(&staged.handle)?;
    let stage_name = stage.path().file_name().unwrap();
    let id = stage_name
        .to_str()
        .unwrap()
        .trim_start_matches('.')
        .to_owned();
    let package = destination.path.join(&id);
    let payload = stage.path().join("files");
    fs::create_dir(&payload)?;
    destination.recheck()?;
    let reviewed = match selection {
        Selection::Children(_) => None,
        Selection::ReviewedFile { reviewed, .. } => Some(reviewed),
    };
    copy_entries(
        &source.handle,
        &preview.entries,
        &payload,
        Path::new(""),
        reviewed,
        cancelled,
    )?;
    File::open(&payload)?.sync_all()?;
    if prepare(&source, &destination, &catalog, selection, cancelled)?.approval != requested {
        return Err(invalid(
            "The selection or destination changed while copying. Review a new preview.",
        ));
    }
    let mut archive = Archive {
        id,
        package,
        source: preview.source,
        entries: preview.entries,
        format: FORMAT,
        created_at: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs(),
        retirement: None,
    };
    let bytes = serde_json::to_vec(&archive)?;
    let mut manifest = File::create_new(stage.path().join(MANIFEST))?;
    manifest.write_all(&bytes)?;
    manifest.sync_all()?;
    if let Some((path, original_stamp)) = preview.original {
        let entry = archive.entries.iter().find(|entry| entry.path == path);
        if let Some(
            entry @ Entry {
                contents: Contents::File { .. },
                ..
            },
        ) = entry
        {
            let archived_file = open_relative(&staged.handle, &Path::new("files").join(path))?;
            archive.retirement = Some(Retirement {
                source: source.path.clone(),
                source_identity: source.identity,
                entry: entry.clone(),
                original_stamp,
                package: archive.package.clone(),
                archive_folder_identity: destination.identity,
                package_identity: staged.identity,
                archived_stamp: stamp(&archived_file.metadata()?),
                manifest_stamp: stamp(&manifest.metadata()?),
                catalog: catalog.path.clone(),
                catalog_identity: catalog.identity,
            });
        }
    }
    staged.handle.sync_all()?;
    let catalog_record = CatalogRecord {
        retirement: archive
            .retirement
            .as_ref()
            .map(serde_json::to_value)
            .transpose()?,
        archive,
    };
    let mut record = tempfile::NamedTempFile::new_in(&catalog.path)?;
    record.write_all(&serde_json::to_vec(&catalog_record)?)?;
    record.as_file().sync_all()?;
    let archive = catalog_record.archive;
    destination.recheck()?;
    catalog.recheck()?;
    staged.recheck()?;
    check_copy_cancelled(cancelled)?;
    at::renameat_with(
        &destination.handle,
        stage_name,
        &destination.handle,
        &archive.id,
        RenameFlags::NOREPLACE,
    )?;
    // Publish the offline record only after the destination copy is published.
    let record_result = destination.handle.sync_all().and_then(|()| {
        destination.recheck()?;
        catalog.recheck()?;
        record
            .persist_noclobber(catalog.path.join(format!("{}.json", archive.id)))
            .map_err(|error| error.error)?;
        catalog.handle.sync_all()
    });
    record_result.map_err(|error| {
        io::Error::other(format!(
            "Check the archive at {}. Publication or catalog confirmation failed: {error}",
            archive.package.display()
        ))
    })?;
    Ok(archive)
}

fn copy_entries(
    root: &File,
    entries: &[Entry],
    target: &Path,
    prefix: &Path,
    reviewed: Option<&ReviewedFile>,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<()> {
    for entry in entries {
        check_copy_cancelled(cancelled)?;
        let relative = entry
            .path
            .strip_prefix(prefix)
            .map_err(|_| invalid("Invalid subtree in archive."))?;
        let output = if relative.as_os_str().is_empty() {
            target.to_path_buf()
        } else {
            target.join(relative)
        };
        let input = open_relative(root, &entry.path)?;
        let before = input.metadata()?;
        match &entry.contents {
            Contents::Directory if before.is_dir() => fs::create_dir(&output)?,
            Contents::File { size, sha256 } if before.is_file() => {
                if let Some(reviewed) = reviewed {
                    reviewed.check(&input)?;
                }
                let written = fs::OpenOptions::new()
                    .write(true)
                    .read(true)
                    .create_new(true)
                    .open(&output)?;
                stage_file_data_with_cancellation(&input, &written, cancelled)?;
                written.set_permissions(fs::Permissions::from_mode(before.mode() & 0o777))?;
                written.set_times(fs::FileTimes::new().set_modified(before.modified()?))?;
                written.sync_all()?;
                let (copied_size, copied_hash) = hash(&mut File::open(&output)?, cancelled)?;
                if stamp(&input.metadata()?) != stamp(&before)
                    || copied_size != *size
                    || copied_hash != *sha256
                {
                    return Err(io::Error::other(format!(
                        "Content verification failed for {}",
                        entry.path.display()
                    )));
                }
            }
            _ => {
                return Err(invalid(format!(
                    "Entry type changed: {}",
                    entry.path.display()
                )))
            }
        }
    }
    for entry in entries
        .iter()
        .rev()
        .filter(|entry| entry.contents == Contents::Directory)
    {
        check_copy_cancelled(cancelled)?;
        let relative = entry.path.strip_prefix(prefix).unwrap();
        let folder = if relative.as_os_str().is_empty() {
            target.to_path_buf()
        } else {
            target.join(relative)
        };
        File::open(folder)?.sync_all()?;
    }
    Ok(())
}

fn valid_id(id: &str) -> bool {
    id.strip_prefix("pairfinder-archive-")
        .is_some_and(|suffix| {
            suffix.len() == 16 && suffix.bytes().all(|byte| byte.is_ascii_alphanumeric())
        })
}

fn load_archive(root: &File, name: &OsStr) -> io::Result<Archive> {
    decode_archive(open_entry(root, name)?)
}

fn decode_archive(file: File) -> io::Result<Archive> {
    let archive = decode_record(file)?;
    validate_archive(&archive)?;
    Ok(archive)
}

fn load_catalog_record(catalog: &File, name: &OsStr) -> io::Result<CatalogRecord> {
    let record: CatalogRecord = decode_record(open_entry(catalog, name)?)?;
    validate_archive(&record.archive)?;
    Ok(record)
}

fn decode_record<T: serde::de::DeserializeOwned>(file: File) -> io::Result<T> {
    let meta = file.metadata()?;
    if !meta.is_file() || meta.len() > MAX_MANIFEST_BYTES {
        return Err(invalid("Invalid archive verification record."));
    }
    serde_json::from_reader(file.take(MAX_MANIFEST_BYTES)).map_err(|error| {
        invalid(format!(
            "Missing or invalid archive verification data: {error}"
        ))
    })
}

fn validate_archive(archive: &Archive) -> io::Result<()> {
    if archive.format != FORMAT
        || !valid_id(&archive.id)
        || !archive.source.is_absolute()
        || !archive.package.is_absolute()
        || archive.package.file_name() != Some(OsStr::new(&archive.id))
        || archive.entries.is_empty()
        || archive.entries.len() > MAX_ENTRIES
    {
        return Err(invalid("Invalid archive verification record."));
    }
    let mut paths = BTreeMap::new();
    for entry in &archive.entries {
        if !valid_path(&entry.path)
            || entry.path.components().count() > MAX_DEPTH + 1
            || matches!(&entry.contents, Contents::File { sha256, .. }
                if sha256.len() != 64 || !sha256.bytes().all(|byte| byte.is_ascii_hexdigit()))
            || entry.path.parent().is_some_and(|parent| {
                !parent.as_os_str().is_empty() && paths.get(parent) != Some(&&Contents::Directory)
            })
            || paths.insert(entry.path.clone(), &entry.contents).is_some()
        {
            return Err(invalid(
                "Invalid path or checksum in archive verification record.",
            ));
        }
    }
    Ok(())
}

impl Retirement {
    pub fn package(&self) -> &Path {
        &self.package
    }

    pub fn original(&self) -> io::Result<PathBuf> {
        if !self.source.is_absolute() || !valid_path(&self.entry.path) {
            return Err(invalid("Invalid original path in retirement receipt."));
        }
        Ok(self.source.join(&self.entry.path))
    }

    /// Reverify the exact archived copy and the original before a same-volume Recovery move.
    pub fn retire(&self, recovery: &Recovery) -> io::Result<String> {
        self.retire_with_cancellation(recovery, None)
    }

    /// Allow cancellation during verification and up until the same-volume move.
    pub fn retire_with_cancellation(
        &self,
        recovery: &Recovery,
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<String> {
        const ORIGINAL_CHANGED: &str = "The original changed since the archive was verified.";
        const ARCHIVE_CHANGED: &str =
            "Archive content or verification data changed since creation.";

        check_copy_cancelled(cancelled)?;
        let original = self.original()?;
        let id = self
            .package
            .file_name()
            .and_then(OsStr::to_str)
            .filter(|id| valid_id(id))
            .ok_or_else(|| invalid("Invalid retirement archive version."))?;
        let source = Directory::open(&self.source)?;
        let archive_folder = Directory::open(self.package.parent().unwrap()).map_err(|error| {
            io::Error::other(format!(
                "Reconnect the archive at {}: {error}",
                self.package.display()
            ))
        })?;
        let catalog = Directory::open(&self.catalog)?;
        if source.identity != self.source_identity {
            return Err(io::Error::other(ORIGINAL_CHANGED));
        }
        if source.identity.0 == archive_folder.identity.0 {
            return Err(invalid(
                "Retirement requires an archive on a separate volume.",
            ));
        }
        if archive_folder.identity != self.archive_folder_identity
            || catalog.identity != self.catalog_identity
        {
            return Err(io::Error::other(ARCHIVE_CHANGED));
        }

        let package = || {
            let folder = open_relative(&archive_folder.handle, Path::new(id)).map_err(|error| {
                io::Error::other(format!(
                    "Cannot open archive at {}: {error}",
                    self.package.display()
                ))
            })?;
            let meta = folder.metadata()?;
            if !meta.is_dir() || identity(&meta) != self.package_identity {
                return Err(io::Error::other(ARCHIVE_CHANGED));
            }
            Ok(folder)
        };
        package()?;
        disjoint(&original, &self.package)?;
        disjoint(recovery.root(), &self.package)?;
        disjoint(recovery.root(), &catalog.path)?;
        let payload = Path::new("files").join(&self.entry.path);
        let parent_path = self.entry.path.parent().unwrap();
        let record_name = format!("{id}.json");
        recovery.move_file_checked(&original, |parent, file| {
            check_copy_cancelled(cancelled)?;
            let package_handle = package()?;
            let manifest = open_relative(&package_handle, Path::new(MANIFEST))?;
            check_stamp(&manifest, self.manifest_stamp, ARCHIVE_CHANGED)?;
            let archive = decode_archive(manifest)?;
            let record = open_relative(&catalog.handle, Path::new(&record_name))?;
            let record_stamp = stamp(&record.metadata()?);
            if archive.id != id
                || archive.source != self.source
                || archive.package != self.package
                || !archive.entries.contains(&self.entry)
                || archive
                    .entries
                    .iter()
                    .filter(|entry| matches!(entry.contents, Contents::File { .. }))
                    .count()
                    != 1
                || archive != decode_archive(record)?
            {
                return Err(io::Error::other(ARCHIVE_CHANGED));
            }
            verify_file(
                &open_relative(&package_handle, &payload)?,
                self.archived_stamp,
                &self.entry.contents,
                ARCHIVE_CHANGED,
                cancelled,
            )?;
            verify_file(
                file,
                self.original_stamp,
                &self.entry.contents,
                ORIGINAL_CHANGED,
                cancelled,
            )?;

            // Check the live names again after reading the two files. Recovery
            // calls this check immediately before its exclusive rename as well.
            archive_folder.recheck()?;
            catalog.recheck()?;
            source.recheck()?;
            let current_package = package()?;
            check_stamp(
                &open_relative(&current_package, &payload)?,
                self.archived_stamp,
                ARCHIVE_CHANGED,
            )?;
            check_stamp(
                &open_relative(&current_package, Path::new(MANIFEST))?,
                self.manifest_stamp,
                ARCHIVE_CHANGED,
            )?;
            check_stamp(
                &open_relative(&catalog.handle, Path::new(&record_name))?,
                record_stamp,
                ARCHIVE_CHANGED,
            )?;
            let current_parent = if parent_path.as_os_str().is_empty() {
                source.handle.try_clone()?
            } else {
                open_relative(&source.handle, parent_path)?
            };
            if identity(&current_parent.metadata()?) != identity(&parent.metadata()?) {
                return Err(io::Error::other(ORIGINAL_CHANGED));
            }
            check_stamp(
                &open_relative(&source.handle, &self.entry.path)?,
                self.original_stamp,
                ORIGINAL_CHANGED,
            )?;
            check_copy_cancelled(cancelled)
        })
    }
}

pub fn search(catalog: &Path, query: &str) -> io::Result<SearchReport> {
    let catalog = Directory::open(catalog)?;
    let mut report = SearchReport::default();
    let query = query.to_lowercase();
    for child in Dir::read_from(&catalog.handle)? {
        let child = child?;
        let Some(name) = child.file_name().to_str().ok() else {
            continue;
        };
        if !name.strip_suffix(".json").is_some_and(valid_id) {
            continue;
        }
        match load_catalog_record(&catalog.handle, OsStr::new(name)) {
            Ok(mut record) if name.strip_suffix(".json") == Some(record.archive.id.as_str()) => {
                let retirement = record.take_retirement(&catalog);
                let archive = record.archive;
                for entry in archive.entries {
                    if archive
                        .source
                        .join(&entry.path)
                        .to_string_lossy()
                        .to_lowercase()
                        .contains(&query)
                    {
                        report.matches.push(SearchMatch {
                            id: archive.id.clone(),
                            package: archive.package.clone(),
                            source: archive.source.clone(),
                            created_at: archive.created_at,
                            retirement_available: retirement
                                .as_ref()
                                .is_some_and(|receipt| receipt.entry == entry),
                            entry,
                        });
                    }
                }
            }
            Ok(_) => report.errors.push(format!(
                "{name}: catalog version does not match its filename."
            )),
            Err(error) => report.errors.push(format!("{name}: {error}")),
        }
    }
    report.matches.sort_by(|a, b| {
        b.created_at
            .cmp(&a.created_at)
            .then(a.id.cmp(&b.id))
            .then(a.entry.path.cmp(&b.entry.path))
    });
    Ok(report)
}

/// Reopen the read-only review for a file that was eligible when the archive was created.
pub fn review_retirement(catalog: &Path, id: &str, item: &Path) -> io::Result<Retirement> {
    if !valid_id(id) || !valid_path(item) {
        return Err(invalid("Invalid archive version or item."));
    }
    let catalog = Directory::open(catalog)?;
    let mut record = load_catalog_record(&catalog.handle, OsStr::new(&format!("{id}.json")))?;
    if record.archive.id != id {
        return Err(invalid("Catalog version does not match its filename."));
    }
    record
        .take_retirement(&catalog)
        .filter(|receipt| receipt.entry.path == item)
        .ok_or_else(|| invalid("No retirement review is available for this archived file."))
}

pub fn restore(
    catalog: &Path,
    id: &str,
    item: &Path,
    destination: &Path,
    name: &Path,
    policy: CollisionPolicy,
) -> io::Result<RestoreOutcome> {
    restore_with_cancellation(catalog, id, item, destination, name, policy, None)
}

/// Restore a verified archive item, accepting cancellation until publication begins.
pub fn restore_with_cancellation(
    catalog: &Path,
    id: &str,
    item: &Path,
    destination: &Path,
    name: &Path,
    policy: CollisionPolicy,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<RestoreOutcome> {
    check_copy_cancelled(cancelled)?;
    if !valid_id(id) || !valid_path(item) {
        return Err(invalid("Invalid archive version or item."));
    }
    leaf(name)?;
    let catalog = Directory::open(catalog)?;
    let record = format!("{id}.json");
    let archive = load_archive(&catalog.handle, OsStr::new(&record)).map_err(|error| {
        invalid(format!(
            "Local archive verification data unavailable: {error}"
        ))
    })?;
    if archive.id != id {
        return Err(invalid("Catalog version does not match its filename."));
    }
    let package = Directory::open(&archive.package).map_err(|error| {
        io::Error::other(format!(
            "Reconnect the archive at {}: {error}",
            archive.package.display()
        ))
    })?;
    let manifest = load_archive(&package.handle, OsStr::new(MANIFEST))
        .map_err(|error| invalid(format!("Archive verification data unavailable: {error}")))?;
    if manifest != archive {
        return Err(invalid(
            "Archive verification data does not match the local catalog.",
        ));
    }
    let destination = Directory::open(destination)?;
    // A parent folder is safe: restore publishes one child with NOREPLACE.
    if contains(&package.path, &destination.path)? || contains(&catalog.path, &destination.path)? {
        return Err(invalid(
            "Choose a restore folder outside the archive package and local catalog.",
        ));
    }
    let entries: Vec<Entry> = archive
        .entries
        .into_iter()
        .filter(|entry| entry.path.starts_with(item))
        .collect();
    if entries.first().map(|entry| entry.path.as_path()) != Some(item) {
        return Err(invalid("Item was not found in this archive version."));
    }
    if policy == CollisionPolicy::Skip {
        match at::statat(&destination.handle, name, at::AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => return Ok(RestoreOutcome::Conflict(destination.path.join(name))),
            Err(rustix::io::Errno::NOENT) => {}
            Err(error) => return Err(error.into()),
        }
    }
    let stage = tempfile::Builder::new()
        .prefix(".pairfinder-restore-")
        .rand_bytes(16)
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(&destination.path)?;
    let stage_handle = Directory::open(stage.path())?;
    crate::recovery::private_directory_metadata(&stage_handle.handle)?;
    let staged = stage.path().join("item");
    destination.recheck()?;
    let payload = open_relative(&package.handle, Path::new("files"))?;
    copy_entries(&payload, &entries, &staged, item, None, cancelled)?;
    package.recheck()?;
    destination.recheck()?;
    stage_handle.recheck()?;
    for number in 1..=10_000 {
        let candidate = candidate_path(name, number)?;
        check_copy_cancelled(cancelled)?;
        match at::renameat_with(
            &stage_handle.handle,
            "item",
            &destination.handle,
            &candidate,
            RenameFlags::NOREPLACE,
        ) {
            Ok(()) => {
                let path = destination.path.join(&candidate);
                destination
                    .handle
                    .sync_all()
                    .and_then(|()| destination.recheck())
                    .map_err(|error| {
                        io::Error::other(format!(
                            "Check {0}. Restore publication could not be confirmed: {error}",
                            path.display()
                        ))
                    })?;
                return Ok(RestoreOutcome::Restored(path));
            }
            Err(rustix::io::Errno::EXIST) if policy == CollisionPolicy::Skip => {
                return Ok(RestoreOutcome::Conflict(destination.path.join(candidate)));
            }
            Err(rustix::io::Errno::EXIST) => {}
            Err(error) => return Err(error.into()),
        }
    }
    Err(invalid("No available restore name. Choose another name."))
}
