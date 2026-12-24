//! Bounded CSV parsing for folder evidence and read-only comparisons.

pub use crate::field_comparison::FieldComparison;
use crate::{
    field_comparison::{preview, FieldChanges},
    text_diff::{read_utf8_file, DiffSide, SkippedInput},
};
use serde::Serialize;
use std::{
    borrow::Cow,
    ops::Range,
    path::Path,
    sync::atomic::{AtomicBool, Ordering},
};

pub(crate) const MAX_BYTES: usize = 512 * 1024;
const MAX_RECORD_BYTES: usize = 4096;
const MAX_RECORDS: usize = 4000;

#[derive(Clone, Copy, Debug, Serialize)]
pub struct RowLocation {
    pub row: usize,
    pub end_line: usize,
}

pub(crate) struct Record {
    pub line: usize,
    pub location: RowLocation,
    range: Range<usize>,
    pub populated: Vec<bool>,
    fields: Vec<Range<usize>>,
}

pub(crate) struct Table {
    pub text: String,
    pub records: Vec<Record>,
    pub headers: Vec<String>,
    truncated: bool,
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

pub(crate) fn read(bytes: &[u8]) -> Result<(Table, Option<String>), String> {
    let input = std::str::from_utf8(bytes).map_err(|_| "Expected UTF-8 CSV text.")?;
    read_table(input, false)
}

fn read_table(input: &str, retain_fields: bool) -> Result<(Table, Option<String>), String> {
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
                fields.push(field_start..index);
                if byte == b'\n' {
                    if index != record_start {
                        if records.is_empty() {
                            headers = fields
                                .iter()
                                .map(|field| text[field.clone()].to_lowercase())
                                .collect();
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
                                    let field = &text[field.clone()];
                                    let value = field
                                        .strip_prefix('"')
                                        .and_then(|value| value.strip_suffix('"'))
                                        .unwrap_or(field);
                                    !value.trim().is_empty()
                                })
                                .collect(),
                            fields: if retain_fields {
                                fields.clone()
                            } else {
                                Vec::new()
                            },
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
    let truncated = checked_bytes < text.len();
    text.truncate(checked_bytes);
    Ok((
        Table {
            text,
            records,
            headers,
            truncated,
        },
        issue,
    ))
}

/// Compare UTF-8 CSV cells by one-based logical record and column position.
/// A quoted cell is decoded as text, and an absent cell differs from an empty one.
pub fn compare_csv_files(
    left: impl AsRef<Path>,
    right: impl AsRef<Path>,
    cancel: &AtomicBool,
) -> FieldComparison {
    let mut tables = Vec::new();
    let mut skipped = Vec::new();
    for (side, path) in [
        (DiffSide::Left, left.as_ref()),
        (DiffSide::Right, right.as_ref()),
    ] {
        if cancel.load(Ordering::Relaxed) {
            return FieldComparison::Cancelled;
        }
        match read_selected_csv(path, cancel) {
            Ok(table) => tables.push(table),
            Err(reason) => skipped.push(SkippedInput { side, reason }),
        }
    }
    if cancel.load(Ordering::Relaxed) {
        return FieldComparison::Cancelled;
    }
    if !skipped.is_empty() {
        return FieldComparison::Skipped { inputs: skipped };
    }
    let left = &tables[0];
    let right = &tables[1];
    let mut changes = FieldChanges::default();
    for index in 0..left.records.len().max(right.records.len()) {
        if cancel.load(Ordering::Relaxed) {
            return FieldComparison::Cancelled;
        }
        let fields = |table: &Table| {
            table
                .records
                .get(index)
                .map_or(0, |record| record.fields.len())
        };
        for column in 0..fields(left).max(fields(right)) {
            let before = read_cell(left, index, column);
            let after = read_cell(right, index, column);
            if before != after {
                let path = format!("Record {}, column {}", index + 1, column + 1);
                let displayed = |value: Cow<'_, str>| {
                    preview(serde_json::to_string(&value).expect("CSV cell serializes as text"))
                };
                if let Err(limit) =
                    changes.push(&path, before.map(displayed), after.map(displayed), "CSV")
                {
                    return limit;
                }
            }
        }
    }
    FieldComparison::Compared { rows: changes.rows }
}

fn read_selected_csv(path: &Path, cancel: &AtomicBool) -> Result<Table, String> {
    if !path
        .extension()
        .is_some_and(|extension| extension.eq_ignore_ascii_case("csv"))
    {
        return Err("Choose a .csv file for this side.".into());
    }
    let text = read_utf8_file(path, cancel)?;
    let (table, _) = read_table(&text, true)?;
    if table.truncated {
        return Err("CSV exceeds 4,000 records. Compare a smaller file.".into());
    }
    Ok(table)
}

fn read_cell(table: &Table, record: usize, column: usize) -> Option<Cow<'_, str>> {
    let field = table.records.get(record)?.fields.get(column)?;
    let literal = &table.text[field.clone()];
    if let Some(quoted) = literal
        .strip_prefix('"')
        .and_then(|text| text.strip_suffix('"'))
    {
        if quoted.contains("\"\"") {
            return Some(Cow::Owned(quoted.replace("\"\"", "\"")));
        }
        return Some(Cow::Borrowed(quoted));
    }
    Some(Cow::Borrowed(literal))
}
