use serde::Serialize;
use std::collections::HashMap;
use std::env;
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, BufReader, Read, Seek, SeekFrom, Write};
use std::path::Path;
use zip::read::ZipFileEntry;
use zip::result::ZipError;
use zip::unstable::read::{ZipIterable, ZipIterableFiles};
use zip::{CompressionMethod, ZipReadOptions};

const MAX_ENTRIES: usize = 5_000;
const MAX_NAME_BYTES: usize = 512 * 1024;
const MAX_READ_BYTES: usize = 32 * 1024 * 1024;
const MAX_PREVIEW_BYTES: u64 = 128 * 1024;
const MAX_EXPORT_BYTES: u64 = 16 * 1024 * 1024;

#[cfg(any(target_os = "macos", target_os = "linux"))]
mod local_destination;

#[derive(Serialize)]
struct Listing {
    revision: String,
    entries: Vec<Entry>,
}

#[derive(Serialize)]
struct Entry {
    id: usize,
    name: String,
    kind: &'static str,
    size: u64,
    modified: Option<String>,
    preview_unavailable: Option<&'static str>,
    export_unavailable: Option<&'static str>,
}

// Bound both metadata scans and reads of a selected member, including repeated seeks.
struct ArchiveReader {
    file: BufReader<File>,
    remaining: usize,
}

impl Read for ArchiveReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if buffer.is_empty() {
            return Ok(0);
        }
        if self.remaining == 0 {
            return Err(io::Error::other("ZIP exceeds the 32 MiB read limit."));
        }
        let limit = buffer.len().min(self.remaining);
        let count = self.file.read(&mut buffer[..limit])?;
        self.remaining -= count;
        Ok(count)
    }
}

impl Seek for ArchiveReader {
    fn seek(&mut self, position: SeekFrom) -> io::Result<u64> {
        self.file.seek(position)
    }
}

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    match args.as_slice() {
        [command, path] if command == "list" => write_json(&list(Path::new(path))?),
        [command, path, revision, id] if command == "preview" => {
            let revision = revision.to_str().ok_or_else(invalid_member)?;
            write_json(&preview(Path::new(path), revision, member_id(id)?)?)
        }
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        [command, path, revision, id, destination, folder_id, journal] if command == "export" => {
            export(
                Path::new(path),
                revision.to_str().ok_or_else(invalid_member)?,
                member_id(id)?,
                Path::new(destination),
                folder_id.to_str().ok_or_else(changed_folder)?,
                Path::new(journal),
            )
        }
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected: pairfinder-zip list archive | preview archive revision member-id | export archive revision member-id destination folder-device:folder-inode journal",
        )),
    }
}

fn member_id(id: &std::ffi::OsStr) -> io::Result<usize> {
    id.to_str()
        .and_then(|value| value.parse().ok())
        .ok_or_else(invalid_member)
}

fn write_json(value: &impl Serialize) -> io::Result<()> {
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, value).map_err(io::Error::other)?;
    writeln!(output)
}

fn list(path: &Path) -> io::Result<Listing> {
    let (mut archive, revision) = open_archive(path)?;
    let files = archive.files().map_err(zip_error)?;
    let (entries, _) = scan(files, None)?;
    check_revision(
        path,
        &files.reader_mut().file.get_ref().metadata()?,
        &revision,
    )?;
    Ok(Listing { revision, entries })
}

fn scan(
    files: &mut ZipIterableFiles<ArchiveReader>,
    selected: Option<usize>,
) -> io::Result<(Vec<Entry>, Option<ZipFileEntry<'static>>)> {
    let mut entries: Vec<Entry> = Vec::with_capacity(files.len());
    let mut seen = HashMap::<String, usize>::new();
    let mut selected_entry = None;
    let mut name_bytes = 0;
    for (id, entry) in files.enumerate() {
        let entry = entry.map_err(zip_error)?;
        let original_name = entry.name().map_err(zip_error)?;
        let mut name = String::new();
        for character in original_name.chars() {
            if hidden_character(character) {
                name.extend(character.escape_default());
            } else {
                name.push(character);
            }
        }
        name_bytes += name.len();
        if name_bytes > MAX_NAME_BYTES {
            return Err(io::Error::other(
                "ZIP member names exceed the 512 KiB listing limit.",
            ));
        }
        let mut export_unavailable = export_issue(&entry, &original_name);
        if let Some(previous) = seen.insert(name.clone(), id) {
            let reason = Some("Duplicate ZIP member names cannot be exported.");
            entries[previous].export_unavailable = reason;
            export_unavailable = reason;
        }
        entries.push(Entry {
            id,
            name,
            kind: entry_kind(&entry),
            size: entry.size(),
            modified: entry.last_modified().map(|date| date.to_string()),
            preview_unavailable: preview_issue(&entry),
            export_unavailable,
        });
        if selected == Some(id) {
            selected_entry = Some(entry);
        }
    }
    Ok((entries, selected_entry))
}

fn preview(path: &Path, expected_revision: &str, id: usize) -> io::Result<String> {
    let (mut archive, revision) = open_archive(path)?;
    if revision != expected_revision {
        return Err(changed_archive());
    }
    if id >= archive.len() {
        return Err(invalid_member());
    }
    let files = archive.files().map_err(zip_error)?;
    for _ in 0..id {
        next_entry(files)?;
    }
    let entry = next_entry(files)?;
    if let Some(reason) = preview_issue(&entry) {
        return Err(io::Error::other(reason));
    }

    let reader = files.reader_mut();
    let mut bytes = Vec::new();
    read_member(entry, reader, &mut bytes)?;
    check_revision(path, &reader.file.get_ref().metadata()?, &revision)?;
    let text = String::from_utf8(bytes).map_err(|_| unsupported_text())?;
    if text
        .chars()
        .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
    {
        return Err(unsupported_text());
    }
    Ok(text)
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn export(
    path: &Path,
    expected_revision: &str,
    id: usize,
    destination: &Path,
    folder_id: &str,
    journal: &Path,
) -> io::Result<()> {
    use pairfinder_core::{operation_journal::OperationJournal, CopyOutcome};
    use std::os::unix::fs::MetadataExt;

    let path = std::path::absolute(path)?;
    let (mut archive, revision) = open_archive(&path)?;
    if revision != expected_revision {
        return Err(changed_archive());
    }
    let files = archive.files().map_err(zip_error)?;
    let (entries, entry) = scan(files, Some(id))?;
    let entry = entry.ok_or_else(invalid_member)?;
    if let Some(reason) = entries[id].export_unavailable {
        return Err(io::Error::other(reason));
    }
    let destination = local_destination::mutable_path(destination)?;
    let journal = OperationJournal::open(&local_destination::mutable_path(journal)?)?;
    let reader = files.reader_mut();
    let archive_file = reader.file.get_ref().try_clone()?;
    let outcome = journal.write_file_copy(
        &path,
        &destination,
        |staged| read_member(entry, reader, staged),
        |parent| {
            let folder = parent.metadata()?;
            if format!("{}:{}", folder.dev(), folder.ino()) != folder_id {
                return Err(changed_folder());
            }
            check_revision(&path, &archive_file.metadata()?, &revision)
        },
    )?;
    match outcome {
        CopyOutcome::Copied(path) => write_json(&serde_json::json!({
            "status": "exported",
            "path_bytes": path.as_os_str().as_encoded_bytes(),
        })),
        CopyOutcome::Skipped(_) => Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "An item already exists at this destination. Choose another name or folder.",
        )),
    }
}

fn read_member(
    entry: ZipFileEntry<'_>,
    reader: &mut ArchiveReader,
    output: &mut impl Write,
) -> io::Result<()> {
    let size = entry.size();
    let mut member = entry
        .with_reader(reader, ZipReadOptions::default())
        .map_err(zip_error)?
        .take(size + 1);
    let count = io::copy(&mut member, output)
        .map_err(|error| io::Error::other(format!("Unable to copy ZIP member: {error}")))?;
    if count != size {
        return Err(io::Error::other(
            "Corrupt ZIP member: its size differs from the listing.",
        ));
    }
    Ok(())
}

fn next_entry(files: &mut ZipIterableFiles<ArchiveReader>) -> io::Result<ZipFileEntry<'static>> {
    files.next().ok_or_else(invalid_member)?.map_err(zip_error)
}

fn preview_issue(entry: &ZipFileEntry<'_>) -> Option<&'static str> {
    if entry_kind(entry) != "file" {
        Some("Only regular ZIP members can be previewed.")
    } else if entry.encrypted() {
        Some("Encrypted ZIP members cannot be previewed.")
    } else if !matches!(
        entry.compression(),
        CompressionMethod::Stored | CompressionMethod::Deflated
    ) {
        Some("This ZIP member uses an unsupported compression method.")
    } else if entry.size() > MAX_PREVIEW_BYTES || entry.compressed_size() > 2 * MAX_PREVIEW_BYTES {
        Some("Text preview is limited to ZIP members up to 128 KiB.")
    } else {
        None
    }
}

fn export_issue(entry: &ZipFileEntry<'_>, name: &str) -> Option<&'static str> {
    if entry_kind(entry) != "file" {
        Some("Only regular ZIP members can be exported.")
    } else if entry.encrypted() {
        Some("Encrypted ZIP members cannot be exported.")
    } else if !matches!(
        entry.compression(),
        CompressionMethod::Stored | CompressionMethod::Deflated
    ) {
        Some("This ZIP member uses an unsupported compression method.")
    } else if entry.size() > MAX_EXPORT_BYTES || entry.compressed_size() > MAX_EXPORT_BYTES {
        Some("Export is limited to ZIP members up to 16 MiB.")
    } else if name.contains(['\\', ':'])
        || name.chars().any(hidden_character)
        || name
            .split('/')
            .any(|component| matches!(component, "" | "." | ".."))
    {
        Some("This ZIP member has an unsafe path.")
    } else {
        None
    }
}

fn hidden_character(character: char) -> bool {
    character.is_control() || matches!(character, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn changed_folder() -> io::Error {
    io::Error::other("The destination folder changed. Choose it again.")
}

fn invalid_member() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, "Invalid ZIP member selection.")
}

fn unsupported_text() -> io::Error {
    io::Error::other("This ZIP member is not UTF-8 plain text.")
}

fn changed_archive() -> io::Error {
    io::Error::other("ZIP file changed. Reopen it to refresh the listing.")
}

fn entry_kind(entry: &ZipFileEntry<'_>) -> &'static str {
    if entry.is_dir() {
        "folder"
    } else if entry.is_symlink() {
        "link"
    } else if entry
        .unix_mode()
        .is_some_and(|mode| !matches!(mode & 0o170000, 0 | 0o100000))
    {
        "special"
    } else {
        "file"
    }
}

fn open_archive(path: &Path) -> io::Result<(ZipIterable<ArchiveReader>, String)> {
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file() {
        return Err(io::Error::other("Select a regular ZIP file."));
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = options.open(path)?;
    let revision = file_revision(&metadata);
    check_revision(path, &file.metadata()?, &revision)?;
    let reader = ArchiveReader {
        file: BufReader::new(file),
        remaining: MAX_READ_BYTES,
    };
    let archive = ZipIterable::try_new(reader, Default::default())
        .map_err(zip_error)?
        .enforce_header_consistency(true);
    if archive.len() > MAX_ENTRIES {
        return Err(io::Error::other(
            "ZIP exceeds the 5,000-member listing limit.",
        ));
    }
    Ok((archive, revision))
}

fn check_revision(path: &Path, metadata: &Metadata, revision: &str) -> io::Result<()> {
    let current = fs::symlink_metadata(path)?;
    if !metadata.is_file()
        || !current.is_file()
        || file_revision(metadata) != revision
        || file_revision(&current) != revision
    {
        return Err(changed_archive());
    }
    Ok(())
}

#[cfg(unix)]
fn file_revision(metadata: &Metadata) -> String {
    use std::os::unix::fs::MetadataExt;
    format!(
        "{}:{}:{}:{}:{}:{}:{}",
        metadata.dev(),
        metadata.ino(),
        metadata.len(),
        metadata.mtime(),
        metadata.mtime_nsec(),
        metadata.ctime(),
        metadata.ctime_nsec()
    )
}

#[cfg(not(unix))]
fn file_revision(metadata: &Metadata) -> String {
    format!(
        "{}:{:?}:{:?}",
        metadata.len(),
        metadata.modified(),
        metadata.created()
    )
}

fn zip_error(error: ZipError) -> io::Error {
    io::Error::other(match error {
        ZipError::Io(error) => format!("Unable to read ZIP: {error}"),
        ZipError::UnsupportedArchive(message) => format!("Unsupported ZIP: {message}"),
        _ => format!("Invalid or corrupt ZIP: {error}"),
    })
}
