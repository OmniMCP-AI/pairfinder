use roxmltree::{Document, ParsingOptions};
use std::io::{Read, Seek};
use zip::read::ZipFileEntry;

pub(super) const MAX_PARTS: usize = 1024;
pub(super) const MAX_DOCUMENT_XML_BYTES: u64 = 1024 * 1024;
const MAX_XML_NODES: u32 = 50_000;

pub(super) fn read_part(
    entry: ZipFileEntry<'_>,
    reader: &mut (impl Read + Seek),
    limit: u64,
    format: &str,
    name: &str,
) -> Result<String, String> {
    if entry.encrypted() || entry.is_symlink() || entry.is_dir() {
        return Err(format!("{format} {name} is inaccessible."));
    }
    let size = entry.size();
    if size > limit {
        return Err(format!("{format} {name} exceeds the extraction limit."));
    }
    let unreadable = || format!("Could not read {format} {name}.");
    let mut text = String::new();
    entry
        .with_reader(reader, Default::default())
        .map_err(|_| unreadable())?
        .take(size + 1)
        .read_to_string(&mut text)
        .map_err(|_| unreadable())?;
    if text.len() as u64 != size {
        return Err(unreadable());
    }
    Ok(text)
}

pub(super) fn parse_xml<'a>(xml: &'a str, format: &str) -> Result<Document<'a>, String> {
    Document::parse_with_options(
        xml,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: MAX_XML_NODES,
            ..Default::default()
        },
    )
    .map_err(|_| format!("{format} XML is unsupported, invalid, or exceeds extraction limits."))
}
