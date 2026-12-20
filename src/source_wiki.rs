//! Build a topic from caller-selected local Markdown files.

use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::fs;
use std::io::{self, Write as _};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;

const MAX_SOURCES: usize = 32;
const MAX_HEADINGS: usize = 8;
const MAX_EXCERPT_CHARS: usize = 240;

/// Render source evidence from a bounded set of explicit paths. Callers must
/// authorize the source paths and keep their ancestors under trusted control.
pub fn preview(topic: &str, sources: &[PathBuf]) -> io::Result<String> {
    Ok(render(topic, sources, None)?.markdown)
}

/// Publish one new root-level note in a caller-authorized, trusted vault.
/// The caller must protect the vault and its ancestors from untrusted changes.
pub fn publish(topic: &str, sources: &[PathBuf], destination: &Path) -> io::Result<()> {
    if destination
        .extension()
        .and_then(|extension| extension.to_str())
        != Some("md")
    {
        return Err(invalid("Choose a new .md note in the vault."));
    }
    let vault = destination
        .parent()
        .filter(|path| path.is_absolute())
        .ok_or_else(|| invalid("Choose an existing vault folder."))?;
    let original = fs::symlink_metadata(vault)?;
    if !original.is_dir() || vault.canonicalize()? != vault {
        return Err(invalid("Choose a resolved vault folder."));
    }
    let conflict = || {
        io::Error::new(
            io::ErrorKind::AlreadyExists,
            format!(
                "{} already exists. Preview the updated topic, then choose a new filename or merge the changes by hand.",
                destination.display()
            ),
        )
    };
    match fs::symlink_metadata(destination) {
        Ok(_) => return Err(conflict()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }

    let vault_identity = (original.dev(), original.ino());
    let page = render(topic, sources, Some((vault, vault_identity)))?;
    if !page.has_evidence {
        return Err(invalid(
            "The selected sources yielded no evidence. Run preview to see the evidence gaps.",
        ));
    }
    let mut staged = tempfile::NamedTempFile::new_in(vault)?;
    staged.write_all(page.markdown.as_bytes())?;
    staged.as_file().sync_all()?;
    let current = fs::symlink_metadata(vault)?;
    if vault_identity != (current.dev(), current.ino()) {
        return Err(io::Error::other(
            "The vault folder changed before publication.",
        ));
    }
    staged.persist_noclobber(destination).map_err(|error| {
        if error.error.kind() == io::ErrorKind::AlreadyExists {
            conflict()
        } else {
            error.error
        }
    })?;
    Ok(())
}

struct TopicPage {
    markdown: String,
    has_evidence: bool,
}

fn render(
    topic: &str,
    sources: &[PathBuf],
    vault: Option<(&Path, (u64, u64))>,
) -> io::Result<TopicPage> {
    let topic = topic.trim();
    if topic.is_empty() || topic.chars().count() > 120 || topic.chars().any(char::is_control) {
        return Err(invalid("Enter a single-line topic of 1 to 120 characters."));
    }
    if sources.is_empty() || sources.len() > MAX_SOURCES {
        return Err(invalid("Choose between 1 and 32 Markdown sources."));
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
    let mut markdown = format!(
        "# {}\n\n## Concepts and source evidence\n\nSource headings are candidate concepts. Excerpts are quoted from the selected files.\n",
        plain(topic)
    );
    let mut gaps = String::new();
    let mut has_evidence = false;
    for source in sources {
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
        let result = if is_markdown(&source) {
            crate::text_diff::read_text(&source, &AtomicBool::new(false))
        } else {
            Err("Expected a .md or .markdown source.".into())
        };
        match result {
            Ok(text) => {
                let name = plain(
                    source
                        .file_name()
                        .and_then(|name| name.to_str())
                        .unwrap_or(path),
                );
                let label = format!("[{name}]({})", file_uri(path));
                has_evidence |= append_evidence(&mut markdown, &mut gaps, &label, &text);
            }
            Err(error) => writeln!(gaps, "- {} — {}", plain(path), plain(&error)).unwrap(),
        }
    }
    markdown.push_str("\n## Inferred relationships\n\nNo relationships were evaluated.\n");
    markdown.push_str(
        "\n## Evidence gaps\n\nCoverage is limited to the selected files and sampled lines.\n",
    );
    markdown.push_str(&gaps);
    Ok(TopicPage {
        markdown,
        has_evidence,
    })
}

fn append_evidence(page: &mut String, gaps: &mut String, label: &str, text: &str) -> bool {
    writeln!(page, "\n### {label}\n").unwrap();
    let mut headings = 0;
    let mut excerpt = None;
    let mut frontmatter = false;
    let mut fence = None;
    for (index, raw) in text.trim_start_matches('\u{feff}').lines().enumerate() {
        let line = raw.trim();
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

fn is_markdown(path: &Path) -> bool {
    path.extension()
        .and_then(|extension| extension.to_str())
        .is_some_and(|extension| {
            extension.eq_ignore_ascii_case("md") || extension.eq_ignore_ascii_case("markdown")
        })
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}
