use crate::text_diff::{MAX_FILE_BYTES, MAX_LINE_BYTES};
use roxmltree::{Document, Node, ParsingOptions};
use std::io::{Cursor, Read, Seek};
use zip::read::ZipFileEntry;
use zip::unstable::read::ZipIterable;

pub(crate) const MAX_DOCX_BYTES: usize = 4 * 1024 * 1024;
const MAX_DOCUMENT_XML_BYTES: u64 = 1024 * 1024;
const MAX_RELATIONSHIPS_XML_BYTES: u64 = 64 * 1024;
const MAX_PARTS: usize = 1024;
const MAX_XML_NODES: u32 = 50_000;
const MAX_DEPTH: usize = 64;
const RELATIONSHIPS: &str = "http://schemas.openxmlformats.org/package/2006/relationships";
const DOCUMENT_TYPES: [&str; 2] = [
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument",
    "http://purl.oclc.org/ooxml/officeDocument/relationships/officeDocument",
];
const WORD_NAMESPACES: [&str; 2] = [
    "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
    "http://purl.oclc.org/ooxml/wordprocessingml/main",
];

pub(crate) struct ExtractedDocx {
    pub text: String,
    pub issue: Option<String>,
    pub body_incomplete: bool,
}

#[derive(Default)]
struct BodyText {
    text: String,
    incomplete: bool,
    supplementary: bool,
}

pub(crate) fn extract(bytes: &[u8]) -> Result<ExtractedDocx, String> {
    let invalid_package = |_| "Could not open Word document package.";
    let mut package = ZipIterable::try_new(Cursor::new(bytes), Default::default())
        .map_err(invalid_package)?
        .enforce_header_consistency(true);
    if package.len() > MAX_PARTS {
        return Err("Word document exceeds the package part limit.".into());
    }

    let parts = package.files().map_err(invalid_package)?;
    let mut relationships = None;
    for entry in &mut *parts {
        let entry = entry.map_err(invalid_package)?;
        if entry.name_raw() == b"_rels/.rels" && relationships.replace(entry).is_some() {
            return Err("Word document has ambiguous package relationships.".into());
        }
    }
    let relationships = read_part(
        relationships.ok_or("Word document package relationships are missing.")?,
        parts.reader_mut(),
        MAX_RELATIONSHIPS_XML_BYTES,
        "package relationships",
    )?;
    let relationships = parse_xml(&relationships)?;
    let target = main_document_path(&relationships)?;

    let parts = package.files().map_err(invalid_package)?;
    let mut document = None;
    let mut supplementary = false;
    for entry in &mut *parts {
        let entry = entry.map_err(invalid_package)?;
        if entry.name_raw() == target.as_bytes() {
            if document.replace(entry).is_some() {
                return Err("Word document has more than one body XML part.".into());
            }
        } else {
            supplementary |= supplementary_part(entry.name_raw());
        }
    }
    let xml = read_part(
        document.ok_or("Word document body XML is missing.")?,
        parts.reader_mut(),
        MAX_DOCUMENT_XML_BYTES,
        "body XML",
    )?;
    let xml = parse_xml(&xml)?;
    let invalid_body = "Could not read Word document body XML.";
    let root = xml.root_element();
    let ns = root.tag_name().namespace().ok_or(invalid_body)?;
    if !WORD_NAMESPACES.contains(&ns) || !root.has_tag_name((ns, "document")) {
        return Err(invalid_body.into());
    }
    let mut bodies = root
        .children()
        .filter(|node| node.has_tag_name((ns, "body")));
    let body = bodies.next().ok_or(invalid_body)?;
    if bodies.next().is_some() {
        return Err(invalid_body.into());
    }

    let mut extracted = BodyText {
        supplementary,
        ..BodyText::default()
    };
    collect(body, ns, 0, &mut extracted);
    if extracted.text.trim().is_empty() {
        return Err("No extractable text in the Word document body.".into());
    }
    let issue = match (extracted.incomplete, extracted.supplementary) {
        (true, true) => Some("Some Word body text could not be extracted and supplementary Word content was omitted.".into()),
        (true, false) => Some("Some Word body text exceeded extraction limits or could not be read.".into()),
        (false, true) => Some("Supplementary Word content was omitted.".into()),
        (false, false) => None,
    };
    Ok(ExtractedDocx {
        text: extracted.text,
        issue,
        body_incomplete: extracted.incomplete,
    })
}

fn read_part(
    entry: ZipFileEntry<'_>,
    reader: &mut (impl Read + Seek),
    limit: u64,
    name: &str,
) -> Result<String, String> {
    if entry.encrypted() || entry.is_symlink() || entry.is_dir() {
        return Err(format!("Word document {name} is inaccessible."));
    }
    let size = entry.size();
    if size > limit {
        return Err(format!(
            "Word document {name} exceeds the extraction limit."
        ));
    }
    let unreadable = |_| format!("Could not read Word document {name}.");
    let mut xml = String::new();
    entry
        .with_reader(reader, Default::default())
        .map_err(unreadable)?
        .take(size + 1)
        .read_to_string(&mut xml)
        .map_err(|_| format!("Could not read Word document {name}."))?;
    if xml.len() as u64 != size {
        return Err(format!("Could not read Word document {name}."));
    }
    Ok(xml)
}

fn parse_xml(xml: &str) -> Result<Document<'_>, String> {
    Document::parse_with_options(
        xml,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: MAX_XML_NODES,
            ..Default::default()
        },
    )
    .map_err(|_| "Word document XML is unsupported, invalid, or exceeds extraction limits.".into())
}

fn main_document_path<'a>(xml: &'a Document<'_>) -> Result<&'a str, String> {
    let message = "Word document does not identify a supported internal body XML part.";
    let root = xml.root_element();
    if !root.has_tag_name((RELATIONSHIPS, "Relationships")) {
        return Err(message.into());
    }
    let mut documents = root.children().filter(|node| {
        node.has_tag_name((RELATIONSHIPS, "Relationship"))
            && node
                .attribute("Type")
                .is_some_and(|kind| DOCUMENT_TYPES.contains(&kind))
    });
    let document = documents.next().ok_or(message)?;
    let target = document.attribute("Target").ok_or(message)?;
    let path = target.strip_prefix('/').unwrap_or(target);
    if documents.next().is_some()
        || !matches!(document.attribute("TargetMode"), None | Some("Internal"))
        || !path.split('/').all(|component| {
            !matches!(component, "" | "." | "..")
                && component
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
        })
    {
        return Err(message.into());
    }
    Ok(path)
}

fn supplementary_part(name: &[u8]) -> bool {
    let Some(name) = name.strip_prefix(b"word/") else {
        return false;
    };
    [
        &b"header"[..],
        b"footer",
        b"comments",
        b"footnotes",
        b"endnotes",
        b"media/",
        b"embeddings/",
        b"charts/",
        b"diagrams/",
    ]
    .iter()
    .any(|prefix| name.starts_with(prefix))
}

fn collect(node: Node<'_, '_>, ns: &str, depth: usize, extracted: &mut BodyText) {
    if depth == MAX_DEPTH {
        extracted.incomplete = true;
        return;
    }
    let name = node.tag_name();
    if name.namespace() != Some(ns) {
        extracted.incomplete = true;
        return;
    }
    match name.name() {
        "p" => {
            let mut paragraph = String::new();
            if append_runs(node, ns, depth + 1, &mut paragraph)
                && paragraph.lines().all(|line| line.len() <= MAX_LINE_BYTES)
                && !paragraph
                    .chars()
                    .any(|c| c.is_control() && !matches!(c, '\n' | '\t'))
                && extracted.text.len() + paragraph.len() < MAX_FILE_BYTES
            {
                extracted.text.push_str(&paragraph);
                extracted.text.push('\n');
            } else {
                extracted.incomplete = true;
            }
        }
        "body" | "tbl" | "tr" | "tc" | "sdt" | "sdtContent" | "customXml" | "ins" | "moveTo" => {
            for child in node.children().filter(Node::is_element) {
                collect(child, ns, depth + 1, extracted);
            }
        }
        "tblPr" | "tblGrid" | "trPr" | "tcPr" | "sdtPr" | "sdtEndPr" | "customXmlPr"
        | "bookmarkStart" | "bookmarkEnd" | "proofErr" => {}
        "sectPr" => {
            extracted.supplementary |= node.children().any(|child| {
                child.has_tag_name((ns, "headerReference"))
                    || child.has_tag_name((ns, "footerReference"))
            });
        }
        _ => extracted.incomplete = true,
    }
}

fn append_runs(node: Node<'_, '_>, ns: &str, depth: usize, paragraph: &mut String) -> bool {
    if depth >= MAX_DEPTH {
        return false;
    }
    for child in node.children().filter(Node::is_element) {
        let name = child.tag_name();
        if name.namespace() != Some(ns) {
            return false;
        }
        match name.name() {
            "t" if node.has_tag_name((ns, "r")) => {
                for text in child
                    .children()
                    .filter(Node::is_text)
                    .filter_map(|text| text.text())
                {
                    paragraph.push_str(text);
                }
                if child.children().any(|part| part.is_element()) {
                    return false;
                }
            }
            "br" | "cr" => paragraph.push('\n'),
            "tab" => paragraph.push('\t'),
            "noBreakHyphen" => paragraph.push('\u{2011}'),
            "softHyphen" => paragraph.push('\u{ad}'),
            "rPr"
                if child
                    .children()
                    .any(|prop| prop.has_tag_name((ns, "vanish"))) =>
            {
                return false
            }
            "pPr"
            | "rPr"
            | "sdtPr"
            | "sdtEndPr"
            | "bookmarkStart"
            | "bookmarkEnd"
            | "proofErr"
            | "lastRenderedPageBreak" => {}
            "r" | "sdt" | "sdtContent" | "hyperlink" | "customXml" | "ins" | "moveTo" => {
                if !append_runs(child, ns, depth + 1, paragraph) {
                    return false;
                }
            }
            _ => return false,
        }
    }
    true
}
