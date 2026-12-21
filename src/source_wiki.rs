//! Build a topic from caller-selected local text files.

use percent_encoding::percent_decode_str;
use pulldown_cmark::{Event, Options, Parser, Tag};
use rustix::fs::{self as at, AtFlags, FileType, Mode, OFlags};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::fs;
use std::io::{self, Read as _, Write as _};
use std::os::fd::OwnedFd;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

const MAX_SOURCES: usize = 32;
const MAX_HEADINGS: usize = 8;
const MAX_OBSERVED_RELATIONSHIPS: usize = 32;
const MAX_EXCERPT_CHARS: usize = 240;
const MAX_NOTE_BYTES: usize = 2 * 1024 * 1024;
const GENERATED_START: &str = "<!-- pairfinder-wiki:v1";
const GENERATED_END: &str = "<!-- /pairfinder-wiki -->";

type SourceVersions = BTreeMap<String, Option<String>>;

#[derive(Serialize, Deserialize)]
struct Baseline {
    generated_digest: String,
    sources: SourceVersions,
}

/// Render source evidence from a bounded set of explicit paths. Callers must
/// authorize the source paths and keep their ancestors under trusted control.
pub fn preview(topic: &str, sources: &[PathBuf]) -> io::Result<String> {
    Ok(render(topic, sources, None)?.markdown)
}

/// Publish one new root-level note in a caller-authorized, trusted vault.
/// The caller must protect the vault and its ancestors from untrusted changes.
pub fn publish(topic: &str, sources: &[PathBuf], destination: &Path) -> io::Result<()> {
    publish_reviewed(topic, sources, destination, None)
}

/// Publish only if the generated evidence matches the supplied preview digest.
pub fn publish_reviewed(
    topic: &str,
    sources: &[PathBuf],
    destination: &Path,
    expected_preview: Option<&str>,
) -> io::Result<()> {
    let (vault, identity) = vault_for(destination)?;
    require_new_note(destination)?;
    let page = render(topic, sources, Some((vault, identity)))?;
    require_matching_preview(&page.markdown, expected_preview)?;
    write_new_note(page, destination, vault, identity, "", "\n")
}

/// Compare an existing topic against an explicitly selected set of sources.
/// An optional revision is created in the same vault and carries over edits
/// outside the generated section. A conflict leaves both paths untouched.
/// Paths must be caller-authorized and their ancestors under trusted control.
pub fn refresh(
    topic: &str,
    sources: &[PathBuf],
    note: &Path,
    revision: Option<&Path>,
) -> io::Result<String> {
    refresh_reviewed(topic, sources, note, revision, None)
}

/// Save a revision only if the generated comparison matches the supplied
/// preview digest.
pub fn refresh_reviewed(
    topic: &str,
    sources: &[PathBuf],
    note: &Path,
    revision: Option<&Path>,
    expected_preview: Option<&str>,
) -> io::Result<String> {
    let (vault, identity) = vault_for(note)?;
    if let Some(revision) = revision {
        if vault_for(revision)? != (vault, identity) {
            return Err(invalid("Choose a revision filename in the same vault."));
        }
        require_new_note(revision)?;
    }
    let previous = read_note(note, identity)?;
    let page = render(topic, sources, Some((vault, identity)))?;
    let Some(existing) = read_baseline(&previous) else {
        if revision.is_some() {
            return Err(invalid(
                "This note has no usable PairFinder refresh baseline. Run refresh without --save-as to review the differences.",
            ));
        }
        let mut report = String::from("This note has no usable PairFinder refresh baseline. Review the differences and merge by hand.\n");
        append_comparison(&mut report, &previous, &page.markdown);
        return Ok(report);
    };
    let (mut report, conflict, compared) = compare_baseline(&existing, &page);
    // Bind the review to the source versions that will be saved in the baseline.
    // Unsampled edits can leave both the generated diff and the status list unchanged.
    let versions = digest(&serde_json::to_string(&page.sources)?);
    writeln!(report, "\nSource version fingerprint: {versions}").unwrap();
    if let Some(revision) = revision {
        if conflict {
            return Err(invalid(
                "The generated section has handwritten edits. Run refresh without --save-as to review the conflict.",
            ));
        }
        if !compared && expected_preview.is_some() {
            return Err(invalid(
                "The preview comparison did not finish. Run preview again before saving.",
            ));
        }
        require_matching_preview(&report, expected_preview)?;
        if read_note(note, identity)? != previous {
            return Err(io::Error::other(
                "The original note changed during refresh. Review it again.",
            ));
        }
        write_new_note(
            page,
            revision,
            vault,
            identity,
            existing.before,
            existing.after,
        )?;
        writeln!(report, "\nCreated {}", revision.display()).unwrap();
    }
    Ok(report)
}

/// List the exact paths recorded in a published note for the caller to review.
/// The returned scope fingerprint covers the path list. This reads only the note.
pub fn refresh_scope(note: &Path) -> io::Result<String> {
    scope_report(note, false)
}

/// Review source paths together with the resolved vault's directory identity.
pub fn refresh_resolved_scope(note: &Path) -> io::Result<String> {
    scope_report(note, true)
}

fn scope_report(note: &Path, bind_vault: bool) -> io::Result<String> {
    let (_, identity) = vault_for(note)?;
    let previous = read_note(note, identity)?;
    let existing = read_baseline(&previous).ok_or_else(missing_baseline)?;
    let sources = &existing.baseline.sources;
    let mut report = String::from("Recorded source paths\n");
    for path in sources.keys() {
        writeln!(report, "- {}", path.escape_debug()).unwrap();
    }
    let scope = source_scope(sources, bind_vault.then_some(identity))?;
    writeln!(report, "\nSource scope: {scope}").unwrap();
    Ok(report)
}

/// Preview an existing topic using the exact source paths the caller approved
/// after reviewing `refresh_scope`. Reads are bounded and links are skipped.
pub fn refresh_saved(topic: &str, note: &Path, expected_scope: &str) -> io::Result<String> {
    refresh_saved_preview(topic, note, expected_scope, false)
}

/// Preview using a scope that also binds the selected vault's identity.
pub fn refresh_resolved_saved(
    topic: &str,
    note: &Path,
    expected_scope: &str,
) -> io::Result<String> {
    refresh_saved_preview(topic, note, expected_scope, true)
}

fn refresh_saved_preview(
    topic: &str,
    note: &Path,
    expected_scope: &str,
    bind_vault: bool,
) -> io::Result<String> {
    let vault = vault_for(note)?;
    let previous = read_note(note, vault.1)?;
    let existing = read_baseline(&previous).ok_or_else(missing_baseline)?;
    let sources = &existing.baseline.sources;
    if source_scope(sources, bind_vault.then_some(vault.1))? != expected_scope {
        return Err(invalid(
            "The recorded source scope changed. Review the vault and saved paths again before approving them.",
        ));
    }
    let paths = sources.keys().map(PathBuf::from).collect();
    let page = render_paths(topic, paths, Some(vault), read_recorded_text)?;
    let report = compare_baseline(&existing, &page).0;
    if vault_for(note)? != vault || read_note(note, vault.1)? != previous {
        return Err(io::Error::other(
            "The original note changed during refresh. Review it again.",
        ));
    }
    Ok(report)
}

fn missing_baseline() -> io::Error {
    invalid("This note has no usable PairFinder refresh baseline. Run refresh with explicitly selected sources.")
}

fn source_scope(
    sources: &SourceVersions,
    vault_identity: Option<(u64, u64)>,
) -> io::Result<String> {
    if sources.is_empty() || sources.len() > MAX_SOURCES {
        return Err(invalid(
            "The published note needs between 1 and 32 recorded sources.",
        ));
    }
    let paths: Vec<_> = sources.keys().collect();
    let payload = match vault_identity {
        Some(identity) => serde_json::to_string(&(identity, paths))?,
        None => serde_json::to_string(&paths)?,
    };
    Ok(digest(&payload))
}

fn compare_baseline(existing: &PublishedNote<'_>, page: &TopicPage) -> (String, bool, bool) {
    let mut report = String::new();
    append_source_changes(&mut report, &existing.baseline.sources, &page.sources);
    let current = existing.generated.replace("\r\n", "\n");
    let conflict = digest(&current) != existing.baseline.generated_digest;
    if conflict {
        report.push_str("\nConflict: The generated section has handwritten edits. Review the diff before merging by hand.\n");
    }
    let compared = append_comparison(&mut report, &current, &page.markdown);
    (report, conflict, compared)
}

fn vault_for(note: &Path) -> io::Result<(&Path, (u64, u64))> {
    if note.extension().and_then(|extension| extension.to_str()) != Some("md") {
        return Err(invalid("Choose a .md note in the vault."));
    }
    let vault = note
        .parent()
        .filter(|path| path.is_absolute())
        .ok_or_else(|| invalid("Choose an existing vault folder."))?;
    let original = fs::symlink_metadata(vault)?;
    if !original.is_dir() || vault.canonicalize()? != vault {
        return Err(invalid("Choose a resolved vault folder."));
    }
    Ok((vault, (original.dev(), original.ino())))
}

fn publication_conflict(destination: &Path) -> io::Error {
    io::Error::new(
        io::ErrorKind::AlreadyExists,
        format!(
            "{} already exists. Run refresh to review the topic, then choose a new filename or merge the changes by hand.",
            destination.display()
        ),
    )
}

fn require_new_note(destination: &Path) -> io::Result<()> {
    match fs::symlink_metadata(destination) {
        Ok(_) => Err(publication_conflict(destination)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

fn write_new_note(
    page: TopicPage,
    destination: &Path,
    vault: &Path,
    vault_identity: (u64, u64),
    before: &str,
    after: &str,
) -> io::Result<()> {
    if !page.has_evidence {
        return Err(invalid(
            "The selected sources yielded no evidence. Run preview to see the evidence gaps.",
        ));
    }
    let baseline = Baseline {
        generated_digest: digest(&page.markdown),
        sources: page.sources,
    };
    let metadata = serde_json::to_string(&baseline)?
        .replace('<', "\\u003c")
        .replace('>', "\\u003e");
    let note = format!(
        "{before}{GENERATED_START}\n{metadata}\n-->\n\n{}\n{GENERATED_END}{after}",
        page.markdown
    );
    if note.len() > MAX_NOTE_BYTES {
        return Err(invalid("A published note cannot exceed 2 MiB."));
    }
    let mut staged = tempfile::NamedTempFile::new_in(vault)?;
    staged.write_all(note.as_bytes())?;
    staged.as_file().sync_all()?;
    let current = fs::symlink_metadata(vault)?;
    if vault_identity != (current.dev(), current.ino()) {
        return Err(io::Error::other(
            "The vault folder changed before publication.",
        ));
    }
    staged.persist_noclobber(destination).map_err(|error| {
        if error.error.kind() == io::ErrorKind::AlreadyExists {
            publication_conflict(destination)
        } else {
            error.error
        }
    })?;
    Ok(())
}

fn read_note(path: &Path, vault_identity: (u64, u64)) -> io::Result<String> {
    let name = path
        .file_name()
        .ok_or_else(|| invalid("Choose a Markdown note."))?;
    let parent = open_resolved_directory(path.parent().ok_or_else(|| invalid("Choose a vault."))?)?;
    let parent_stat = at::fstat(&parent)?;
    if (parent_stat.st_dev as u64, parent_stat.st_ino as u64) != vault_identity {
        return Err(invalid("The resolved vault changed. Review it again."));
    }
    let expected = at::statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW)?;
    if FileType::from_raw_mode(expected.st_mode) != FileType::RegularFile {
        return Err(invalid("Refresh requires a regular Markdown note."));
    }
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let file = fs::File::from(at::openat(&parent, name, flags, Mode::empty())?);
    let opened = at::fstat(&file)?;
    if (expected.st_dev, expected.st_ino) != (opened.st_dev, opened.st_ino) {
        return Err(io::Error::other(
            "The original note changed before reading.",
        ));
    }
    let mut note = String::new();
    file.take(MAX_NOTE_BYTES as u64 + 1)
        .read_to_string(&mut note)?;
    if note.len() > MAX_NOTE_BYTES {
        return Err(invalid("Refresh supports notes up to 2 MiB."));
    }
    Ok(note)
}

struct PublishedNote<'a> {
    baseline: Baseline,
    generated: &'a str,
    before: &'a str,
    after: &'a str,
}

fn read_baseline(note: &str) -> Option<PublishedNote<'_>> {
    let (before, payload) = note.split_once(GENERATED_START)?;
    let (metadata, content) = payload.split_once("-->")?;
    let (body, after) = content.split_once(GENERATED_END)?;
    let body = body
        .strip_prefix("\n\n")
        .or_else(|| body.strip_prefix("\r\n\r\n"))?;
    let body = body
        .strip_suffix("\r\n")
        .or_else(|| body.strip_suffix('\n'))?;
    Some(PublishedNote {
        baseline: serde_json::from_str(metadata).ok()?,
        generated: body,
        before,
        after,
    })
}

fn digest(text: &str) -> String {
    format!("{:x}", Sha256::digest(text.as_bytes()))
}

fn append_source_changes(report: &mut String, previous: &SourceVersions, current: &SourceVersions) {
    report.push_str("Source changes\n");
    let paths: BTreeSet<_> = previous.keys().chain(current.keys()).collect();
    for path in paths {
        let status = match (previous.get(path), current.get(path)) {
            (None, Some(_)) => "Added",
            (Some(_), None) => "Removed",
            (Some(Some(_)), Some(None)) => "Unavailable",
            (Some(None), Some(Some(_))) => "Available",
            (Some(before), Some(after)) if before != after => "Changed",
            _ => continue,
        };
        writeln!(report, "- {status}: {}", path.escape_debug()).unwrap();
    }
    if previous == current {
        report.push_str("No selected source changes.\n");
    }
}

fn require_matching_preview(output: &str, expected: Option<&str>) -> io::Result<()> {
    if expected.is_some_and(|expected| expected != digest(output)) {
        return Err(invalid(
            "The reviewed evidence changed. Run preview again before saving.",
        ));
    }
    Ok(())
}

fn append_comparison(report: &mut String, previous: &str, current: &str) -> bool {
    if previous == current {
        report.push_str("\nNo changes in generated evidence.\n");
        return true;
    }
    let deadline = Instant::now() + Duration::from_millis(crate::text_diff::ALIGNMENT_MILLISECONDS);
    let diff = similar::TextDiff::configure()
        .deadline(deadline)
        .diff_lines(previous, current);
    if Instant::now() >= deadline {
        report.push_str(
            "\nThe comparison exceeded its time limit. Run preview to see the revised evidence.\n",
        );
        return false;
    }
    let diff = diff
        .unified_diff()
        .header("current evidence", "revised evidence")
        .to_string();
    report.push('\n');
    report.extend(
        diff.chars()
            .filter(|character| !character.is_control() || matches!(character, '\n' | '\t')),
    );
    true
}

struct TopicPage {
    markdown: String,
    has_evidence: bool,
    sources: SourceVersions,
}

fn render(
    topic: &str,
    sources: &[PathBuf],
    vault: Option<(&Path, (u64, u64))>,
) -> io::Result<TopicPage> {
    if sources.is_empty() || sources.len() > MAX_SOURCES {
        return Err(invalid(
            "Choose between 1 and 32 Markdown or plain-text sources.",
        ));
    }
    let sources: BTreeSet<_> = sources
        .iter()
        .map(|source| {
            let absolute = std::path::absolute(source)?;
            // Preserve the last component for the reader's no-follow check.
            Ok(match (absolute.parent(), absolute.file_name()) {
                (Some(parent), Some(name)) => parent
                    .canonicalize()
                    .map(|parent| parent.join(name))
                    .unwrap_or(absolute),
                _ => absolute,
            })
        })
        .collect::<io::Result<_>>()?;
    render_paths(topic, sources, vault, |source| {
        crate::text_diff::read_text(source, &AtomicBool::new(false)).map_err(io::Error::other)
    })
}

fn render_paths(
    topic: &str,
    sources: BTreeSet<PathBuf>,
    vault: Option<(&Path, (u64, u64))>,
    read_source: impl Fn(&Path) -> io::Result<String>,
) -> io::Result<TopicPage> {
    let topic = topic.trim();
    if topic.is_empty() || topic.chars().count() > 120 || topic.chars().any(char::is_control) {
        return Err(invalid("Enter a single-line topic of 1 to 120 characters."));
    }
    let mut markdown = format!(
        "# {}\n\n## Concepts and source evidence\n\nSource headings are candidate concepts. Excerpts are quoted from the selected files.\n",
        plain(topic)
    );
    let mut gaps = String::new();
    let mut has_evidence = false;
    let mut versions = SourceVersions::new();
    let mut links = Vec::new();
    for source in &sources {
        // Resolving symlinks can preserve alternate path spellings on macOS.
        if vault.is_some_and(|(vault, identity)| {
            source.starts_with(vault)
                || source.ancestors().skip(1).any(|ancestor| {
                    fs::metadata(ancestor)
                        .is_ok_and(|metadata| (metadata.dev(), metadata.ino()) == identity)
                })
        }) {
            return Err(invalid(
                "Choose a separate vault outside the selected source files.",
            ));
        }
        let Some(path) = source.to_str() else {
            writeln!(
                gaps,
                "- Skipped a source with a non-UTF-8 path: {}.",
                plain(&source.to_string_lossy())
            )
            .unwrap();
            continue;
        };
        let result = if is_supported_source(source) {
            read_source(source)
        } else {
            Err(invalid("Expected a .md, .markdown or .txt source."))
        };
        match result {
            Ok(text) => {
                versions.insert(path.to_owned(), Some(digest(&text)));
                let markdown_source = !has_extension(source, "txt");
                has_evidence |= append_evidence(
                    &mut markdown,
                    &mut gaps,
                    &source_link(path),
                    &text,
                    markdown_source,
                );
                if markdown_source {
                    links.extend(
                        observed_targets(source, &text, &sources)
                            .into_iter()
                            .map(|(target, line)| (path, target, line)),
                    );
                }
            }
            Err(error) => {
                versions.insert(path.to_owned(), None);
                writeln!(gaps, "- {} — {}", plain(path), plain(&error.to_string())).unwrap();
            }
        }
    }
    let mut available_links = links
        .into_iter()
        .filter_map(|(from, to, line)| {
            let to = to.to_str()?;
            versions.get(to)?.as_ref()?;
            Some((from, to, line))
        })
        .peekable();
    if available_links.peek().is_some() {
        markdown.push_str("\n## Observed relationships\n\n");
        for (from, to, line) in available_links.by_ref().take(MAX_OBSERVED_RELATIONSHIPS) {
            writeln!(
                markdown,
                "- {} links to {} (line {line}).",
                source_link(from),
                source_link(to)
            )
            .unwrap();
        }
        if available_links.next().is_some() {
            writeln!(
                gaps,
                "- Only the first {MAX_OBSERVED_RELATIONSHIPS} observed relationships are shown."
            )
            .unwrap();
        }
    }
    markdown.push_str("\n## Inferred relationships\n\nNo inferences were generated.\n");
    markdown.push_str(
        "\n## Evidence gaps\n\nCoverage is limited to the selected files and sampled lines.\n",
    );
    markdown.push_str(&gaps);
    Ok(TopicPage {
        markdown,
        has_evidence,
        sources: versions,
    })
}

fn observed_targets<'a>(
    source: &Path,
    text: &str,
    selected: &'a BTreeSet<PathBuf>,
) -> BTreeMap<&'a PathBuf, usize> {
    let text = text.trim_start_matches('\u{feff}');
    let newlines: Vec<_> = text.match_indices('\n').map(|(offset, _)| offset).collect();
    let mut targets = BTreeMap::new();
    let options = Options::ENABLE_YAML_STYLE_METADATA_BLOCKS;
    for (event, range) in Parser::new_ext(text, options).into_offset_iter() {
        let Event::Start(Tag::Link { dest_url, .. }) = event else {
            continue;
        };
        let target = relative_link_path(source, &dest_url)
            .filter(|target| target != source)
            .and_then(|target| selected.get(&target));
        if let Some(target) = target {
            targets
                .entry(target)
                .or_insert_with(|| newlines.partition_point(|&newline| newline < range.start) + 1);
        }
    }
    targets
}

fn relative_link_path(source: &Path, destination: &str) -> Option<PathBuf> {
    let path = destination.split(['#', '?']).next()?;
    if path.split('/').next()?.contains(':') {
        return None;
    }
    let path = percent_decode_str(path).decode_utf8().ok()?;
    if path.starts_with('/') || matches!(path.rsplit('/').next()?, "" | "." | "..") {
        return None;
    }
    // Resolve URL dot segments lexically. A link never authorizes a filesystem read.
    let mut target = PathBuf::new();
    for component in source.parent()?.join(path.as_ref()).components() {
        if component == Component::ParentDir {
            target.pop();
        } else {
            target.push(component.as_os_str());
        }
    }
    Some(target)
}

fn read_recorded_text(source: &Path) -> io::Result<String> {
    let name = source
        .file_name()
        .ok_or_else(|| invalid("Expected a regular recorded source file."))?;
    let parent = open_resolved_directory(
        source
            .parent()
            .ok_or_else(|| invalid("Expected an absolute recorded source path."))?,
    )?;
    let stat = at::statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW)?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
        return Err(invalid(
            "Expected a regular file. Folders, links and special files are skipped.",
        ));
    }
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let file = fs::File::from(at::openat(&parent, name, flags, Mode::empty())?);
    let opened = at::fstat(&file)?;
    if (stat.st_dev, stat.st_ino) != (opened.st_dev, opened.st_ino) {
        return Err(io::Error::other("Source changed before reading."));
    }
    let metadata = file.metadata()?;
    let text = crate::text_diff::read_open_text(file, &metadata, &AtomicBool::new(false))
        .map_err(io::Error::other)?;
    let current = at::statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW)?;
    if (stat.st_dev, stat.st_ino) != (current.st_dev, current.st_ino) {
        return Err(io::Error::other("Source changed while reading."));
    }
    Ok(text)
}

fn open_resolved_directory(path: &Path) -> io::Result<OwnedFd> {
    let mut components = path.components();
    if components.next() != Some(Component::RootDir) {
        return Err(invalid("Expected an absolute directory path."));
    }
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let mut directory = at::open("/", flags, Mode::empty())?;
    for component in components {
        let Component::Normal(child) = component else {
            return Err(invalid("Expected a resolved directory path."));
        };
        directory = at::openat(&directory, child, flags, Mode::empty())?;
    }
    Ok(directory)
}

fn append_evidence(
    page: &mut String,
    gaps: &mut String,
    label: &str,
    text: &str,
    markdown_source: bool,
) -> bool {
    writeln!(page, "\n### {label}\n").unwrap();
    let mut headings = 0;
    let mut excerpt = None;
    let mut frontmatter = false;
    let mut fence = None;
    for (index, raw) in text.trim_start_matches('\u{feff}').lines().enumerate() {
        let line = raw.trim();
        if !markdown_source {
            if !line.is_empty() {
                excerpt = Some((index + 1, sample(line)));
                break;
            }
            continue;
        }
        if (index == 0 || frontmatter) && line == "---" {
            frontmatter = !frontmatter;
            continue;
        }
        if frontmatter || line.is_empty() || raw.starts_with("    ") || raw.starts_with('\t') {
            continue;
        }
        let first = line.as_bytes()[0];
        if matches!(first, b'`' | b'~') {
            let count = line.bytes().take_while(|&byte| byte == first).count();
            match fence {
                Some((marker, length))
                    if first == marker && count >= length && line.len() == count =>
                {
                    fence = None;
                    continue;
                }
                None if count >= 3 => {
                    fence = Some((first, count));
                    continue;
                }
                _ => {}
            }
        }
        if fence.is_some() {
            continue;
        }
        let hashes = line.bytes().take_while(|&byte| byte == b'#').count();
        if (1..=6).contains(&hashes) && line[hashes..].starts_with([' ', '\t']) {
            headings += 1;
            if headings <= MAX_HEADINGS {
                writeln!(
                    page,
                    "- {} (line {})",
                    sample(line[hashes..].trim()),
                    index + 1
                )
                .unwrap();
            }
        } else if excerpt.is_none() {
            excerpt = Some((index + 1, sample(line)));
        }
    }
    let has_evidence = headings > 0 || excerpt.is_some();
    if let Some((line, excerpt)) = excerpt {
        writeln!(page, "\nExcerpt (line {line})\n\n> {excerpt}").unwrap();
    } else if headings == 0 {
        writeln!(gaps, "- {label} had no sampleable headings or text.").unwrap();
    }
    if headings > MAX_HEADINGS {
        writeln!(
            gaps,
            "- {label} has additional headings beyond the first {MAX_HEADINGS}."
        )
        .unwrap();
    }
    has_evidence
}

fn sample(text: &str) -> String {
    let mut chars = text.chars();
    let mut sample = plain(&chars.by_ref().take(MAX_EXCERPT_CHARS).collect::<String>());
    if chars.next().is_some() {
        sample.push('…');
    }
    sample
}

fn plain(text: &str) -> String {
    let mut escaped = String::with_capacity(text.len());
    for character in text.chars() {
        if character.is_ascii_punctuation() {
            escaped.push('\\');
        }
        escaped.push(if character.is_control() {
            ' '
        } else {
            character
        });
    }
    escaped
}

fn file_uri(path: &str) -> String {
    let mut uri = String::from("file://");
    for byte in path.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'/' | b'-' | b'_' | b'.' | b'~') {
            uri.push(char::from(byte));
        } else {
            write!(uri, "%{byte:02X}").unwrap();
        }
    }
    uri
}

fn source_link(path: &str) -> String {
    let name = Path::new(path)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or(path);
    format!("[{}]({})", plain(name), file_uri(path))
}

fn is_supported_source(path: &Path) -> bool {
    ["md", "markdown", "txt"]
        .iter()
        .any(|extension| has_extension(path, extension))
}

fn has_extension(path: &Path, expected: &str) -> bool {
    path.extension()
        .and_then(|extension| extension.to_str())
        .is_some_and(|extension| extension.eq_ignore_ascii_case(expected))
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}
