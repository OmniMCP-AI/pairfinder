//! Bounded CSV evidence with literal record text and physical line positions.

use serde::Serialize;
use std::ops::Range;

pub(super) const MAX_BYTES: usize = 512 * 1024;
const MAX_RECORD_BYTES: usize = 4096;
const MAX_RECORDS: usize = 4000;

#[derive(Clone, Copy, Debug, Serialize)]
pub struct RowLocation {
    pub row: usize,
    pub end_line: usize,
}

pub(super) struct Record {
    pub line: usize,
    pub location: RowLocation,
    range: Range<usize>,
    pub populated: Vec<bool>,
}

pub(super) struct Table {
    pub text: String,
    pub records: Vec<Record>,
    pub headers: Vec<String>,
}

impl Table {
    pub fn record_text(&self, record: &Record) -> &str {
        &self.text[record.range.clone()]
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum FieldState {
    Unquoted,
    Quoted,
    AfterQuote,
}

pub(super) fn read(bytes: &[u8]) -> Result<(Table, Option<String>), String> {
    let input = std::str::from_utf8(bytes).map_err(|_| "Expected UTF-8 CSV text.")?;
    let mut text = input
        .strip_prefix('\u{feff}')
        .unwrap_or(input)
        .replace("\r\n", "\n")
        .replace('\r', "\n");
    if text
        .chars()
        .any(|ch| ch.is_control() && ch != '\t' && ch != '\n')
    {
        return Err("CSV contains unsupported control characters.".into());
    }

    let mut records = Vec::new();
    let mut headers = Vec::new();
    let mut fields = Vec::new();
    let mut ragged_line = None;
    let mut state = FieldState::Unquoted;
    let mut record_start = 0;
    let mut field_start = 0;
    let mut line = 1;
    let mut first_line = 1;
    let mut checked_bytes = text.len();

    // Treat un-terminated final records as ending at EOF. An open quoted
    // field still fails there instead of silently using an incomplete cell.
    for (index, byte) in text.bytes().chain([b'\n']).enumerate() {
        if index == record_start && byte != b'\n' && records.len() == MAX_RECORDS {
            checked_bytes = record_start;
            break;
        }
        if index - record_start > MAX_RECORD_BYTES {
            return Err(format!(
                "CSV record at line {first_line} exceeds the {MAX_RECORD_BYTES}-byte record limit."
            ));
        }
        match (state, byte) {
            (_, b'"') if index == field_start => state = FieldState::Quoted,
            (FieldState::Quoted, b'"') => state = FieldState::AfterQuote,
            (FieldState::AfterQuote, b'"') => state = FieldState::Quoted,
            (FieldState::Quoted, _) if index == text.len() => {
                return Err(format!(
                    "CSV record at line {first_line} ends inside a quoted field."
                ));
            }
            (FieldState::Quoted, b'\n') => line += 1,
            (FieldState::Quoted, _) => {}
            (_, b',' | b'\n') => {
                fields.push(&text[field_start..index]);
                if byte == b'\n' {
                    if index != record_start {
                        if records.is_empty() {
                            headers = fields.iter().map(|field| field.to_lowercase()).collect();
                        } else if fields.len() != headers.len() {
                            ragged_line.get_or_insert(first_line);
                        }
                        records.push(Record {
                            line: first_line,
                            location: RowLocation {
                                row: records.len() + 1,
                                end_line: line,
                            },
                            range: record_start..index,
                            populated: fields
                                .iter()
                                .map(|field| {
                                    let value = field
                                        .strip_prefix('"')
                                        .and_then(|value| value.strip_suffix('"'))
                                        .unwrap_or(field);
                                    !value.trim().is_empty()
                                })
                                .collect(),
                        });
                    }
                    fields.clear();
                    line += 1;
                    first_line = line;
                    record_start = index + 1;
                }
                state = FieldState::Unquoted;
                field_start = index + 1;
            }
            (FieldState::AfterQuote, _) | (FieldState::Unquoted, b'"') => {
                return Err(format!("Invalid CSV quoting at line {line}."));
            }
            (FieldState::Unquoted, _) => {}
        }
    }

    let issues = [
        ragged_line.map(|line| format!("CSV rows with a different number of fields, starting at line {line}, were read without column headings.")),
        (checked_bytes < text.len()).then(|| format!("CSV records after the {MAX_RECORDS}-record limit were omitted.")),
    ];
    let issue = if issues.iter().any(Option::is_some) {
        Some(issues.into_iter().flatten().collect::<Vec<_>>().join(" "))
    } else {
        None
    };
    text.truncate(checked_bytes);
    Ok((
        Table {
            text,
            records,
            headers,
        },
        issue,
    ))
}
