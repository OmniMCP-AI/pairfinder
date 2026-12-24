use super::package_xml::{parse_xml, read_part, MAX_DOCUMENT_XML_BYTES, MAX_PARTS};
use crate::text_diff::{MAX_FILE_BYTES, MAX_LINE_BYTES};
use roxmltree::{Node, NodeType};
use std::io::Cursor;
use zip::unstable::read::ZipIterable;

pub(crate) const MAX_ODT_BYTES: usize = 4 * 1024 * 1024;
const MAX_DEPTH: usize = 64;
const FORMAT: &str = "OpenDocument Text";
const MIMETYPE: &str = "application/vnd.oasis.opendocument.text";
const OFFICE: &str = "urn:oasis:names:tc:opendocument:xmlns:office:1.0";
const TEXT: &str = "urn:oasis:names:tc:opendocument:xmlns:text:1.0";
const STYLE: &str = "urn:oasis:names:tc:opendocument:xmlns:style:1.0";

pub(crate) fn extract(bytes: &[u8]) -> Result<(String, Option<String>), String> {
    let invalid_package = |_| "Could not open OpenDocument Text package.";
    let mut package = ZipIterable::try_new(Cursor::new(bytes), Default::default())
        .map_err(invalid_package)?
        .enforce_header_consistency(true);
    if package.len() > MAX_PARTS {
        return Err("OpenDocument Text exceeds the package part limit.".into());
    }

    let parts = package.files().map_err(invalid_package)?;
    let mut mimetype = None;
    let mut content = None;
    let mut styles = None;
    for entry in &mut *parts {
        let entry = entry.map_err(invalid_package)?;
        let slot = match entry.name_raw() {
            b"mimetype" => &mut mimetype,
            b"content.xml" => &mut content,
            b"styles.xml" => &mut styles,
            _ => continue,
        };
        if slot.replace(entry).is_some() {
            return Err("OpenDocument Text has ambiguous package contents.".into());
        }
    }
    let mimetype = read_part(
        mimetype.ok_or("OpenDocument Text package type is missing.")?,
        parts.reader_mut(),
        MIMETYPE.len() as u64,
        FORMAT,
        "package type",
    )?;
    if mimetype != MIMETYPE {
        return Err("Expected an OpenDocument Text package.".into());
    }
    let xml = read_part(
        content.ok_or("OpenDocument Text body XML is missing.")?,
        parts.reader_mut(),
        MAX_DOCUMENT_XML_BYTES,
        FORMAT,
        "body XML",
    )?;
    let xml = parse_xml(&xml, FORMAT)?;
    let root = xml.root_element();
    let invalid_body = "Could not read OpenDocument Text body XML.";
    if !root.has_tag_name((OFFICE, "document-content")) {
        return Err(invalid_body.into());
    }
    let body = only_office_child(root, "body")
        .and_then(|body| only_office_child(body, "text"))
        .ok_or(invalid_body)?;

    let mut extracted = BodyText::default();
    extracted.collect(body, 0);
    if extracted.text.trim().is_empty() {
        return Err("No extractable text in the OpenDocument Text body.".into());
    }
    if let Some(styles) = styles {
        extracted.omitted |= !read_part(
            styles,
            parts.reader_mut(),
            MAX_DOCUMENT_XML_BYTES,
            FORMAT,
            "styles XML",
        )
        .is_ok_and(|styles| styles_have_no_headers_or_footers(&styles));
    }
    let issue = extracted.omitted.then(|| {
        "Some OpenDocument Text content was omitted or exceeded extraction limits.".into()
    });
    Ok((extracted.text, issue))
}

fn styles_have_no_headers_or_footers(styles: &str) -> bool {
    parse_xml(styles, FORMAT).is_ok_and(|xml| {
        xml.root_element().has_tag_name((OFFICE, "document-styles"))
            && !xml.descendants().filter(Node::is_element).any(|node| {
                let tag = node.tag_name();
                tag.namespace() == Some(STYLE)
                    && matches!(
                        tag.name(),
                        "header"
                            | "header-left"
                            | "header-first"
                            | "footer"
                            | "footer-left"
                            | "footer-first"
                    )
            })
    })
}

fn only_office_child<'a, 'input>(node: Node<'a, 'input>, name: &str) -> Option<Node<'a, 'input>> {
    let mut matches = node
        .children()
        .filter(|child| child.has_tag_name((OFFICE, name)));
    let child = matches.next()?;
    matches.next().is_none().then_some(child)
}

#[derive(Default)]
struct BodyText {
    text: String,
    omitted: bool,
}

impl BodyText {
    fn collect(&mut self, node: Node<'_, '_>, depth: usize) {
        if depth == MAX_DEPTH || self.text.len() >= MAX_FILE_BYTES {
            self.omitted = true;
            return;
        }
        let tag = node.tag_name();
        match (tag.namespace(), tag.name()) {
            (Some(TEXT), "h" | "p") => {
                let mut paragraph = Paragraph::default();
                if paragraph.collect(node, depth + 1)
                    && self.text.len() + paragraph.text.len() < MAX_FILE_BYTES
                {
                    self.text.push_str(&paragraph.text);
                    self.text.push('\n');
                } else {
                    self.omitted = true;
                }
            }
            (Some(OFFICE), "text")
            | (Some(TEXT), "list" | "list-item" | "list-header" | "numbered-paragraph") => {
                self.collect_children(node, depth);
            }
            (Some(TEXT), "section") if is_local_visible_section(node) => {
                self.collect_children(node, depth);
            }
            (Some(TEXT), "soft-page-break") => {}
            _ => self.omitted = true,
        }
    }

    fn collect_children(&mut self, node: Node<'_, '_>, depth: usize) {
        for child in node.children().filter(Node::is_element) {
            self.collect(child, depth + 1);
        }
    }
}

fn is_local_visible_section(node: Node<'_, '_>) -> bool {
    matches!(node.attribute((TEXT, "display")), None | Some("true"))
        && !node.children().any(|child| {
            child.has_tag_name((TEXT, "section-source"))
                || child.has_tag_name((OFFICE, "dde-source"))
        })
}

#[derive(Default)]
struct Paragraph {
    text: String,
    line_bytes: usize,
    pending_space: bool,
}

impl Paragraph {
    fn collect(&mut self, node: Node<'_, '_>, depth: usize) -> bool {
        if depth >= MAX_DEPTH {
            return false;
        }
        node.children().all(|child| match child.node_type() {
            NodeType::Text => self.append_text(child.text().unwrap_or_default()),
            NodeType::Element => self.inline(child, depth),
            _ => true,
        })
    }

    fn append_text(&mut self, text: &str) -> bool {
        text.chars().all(|c| {
            if matches!(c, ' ' | '\t' | '\n' | '\r') {
                self.pending_space = !self.text.is_empty();
                true
            } else {
                !c.is_control() && self.append(c, 1)
            }
        })
    }

    fn inline(&mut self, node: Node<'_, '_>, depth: usize) -> bool {
        let tag = node.tag_name();
        if tag.namespace() != Some(TEXT) {
            return false;
        }
        match tag.name() {
            "span" | "a" => self.collect(node, depth + 1),
            "s" => node
                .attribute((TEXT, "c"))
                .unwrap_or("1")
                .parse::<usize>()
                .is_ok_and(|count| count > 0 && count <= MAX_LINE_BYTES && self.append(' ', count)),
            "tab" => self.append('\t', 1),
            "line-break" => self.append('\n', 1),
            "bookmark" | "bookmark-start" | "bookmark-end" | "soft-page-break" => true,
            _ => false,
        }
    }

    fn append(&mut self, c: char, count: usize) -> bool {
        let pending = usize::from(self.pending_space);
        let bytes = c.len_utf8() * count;
        let line_bytes = self.line_bytes + pending + if c == '\n' { 0 } else { bytes };
        if self.text.len() + pending + bytes >= MAX_FILE_BYTES || line_bytes > MAX_LINE_BYTES {
            return false;
        }
        // Ordinary whitespace collapses across spans. Explicit whitespace is kept.
        if std::mem::take(&mut self.pending_space) {
            self.text.push(' ');
        }
        self.text.extend(std::iter::repeat_n(c, count));
        self.line_bytes = if c == '\n' { 0 } else { line_bytes };
        true
    }
}
