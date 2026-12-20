use crate::text_diff::SkippedInput;
use serde::Serialize;

const MAX_CHANGES: usize = 500;
const MAX_REPORT_BYTES: usize = 128 * 1024;
pub(crate) const MAX_PREVIEW_CHARS: usize = 160;

#[derive(Debug, Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum FieldComparison {
    Compared { rows: Vec<FieldChange> },
    Skipped { inputs: Vec<SkippedInput> },
    WorkLimit { reason: String },
    Cancelled,
}

#[derive(Debug, Serialize)]
pub struct FieldChange {
    pub path: String,
    pub left: Option<String>,
    pub right: Option<String>,
}

#[derive(Default)]
pub(crate) struct FieldChanges {
    pub rows: Vec<FieldChange>,
    bytes: usize,
}

impl FieldChanges {
    pub fn push(
        &mut self,
        path: &str,
        left: Option<String>,
        right: Option<String>,
        format: &str,
    ) -> Result<(), FieldComparison> {
        let bytes = path.len()
            + left.as_ref().map_or(0, String::len)
            + right.as_ref().map_or(0, String::len);
        if self.rows.len() == MAX_CHANGES || self.bytes + bytes > MAX_REPORT_BYTES {
            return Err(FieldComparison::WorkLimit {
                reason: format!(
                    "The field report exceeds {MAX_CHANGES} changes or 128 KiB of preview text. Compare smaller {format} files or open them in your editor."
                ),
            });
        }
        self.bytes += bytes;
        self.rows.push(FieldChange {
            path: path.to_owned(),
            left,
            right,
        });
        Ok(())
    }
}

pub(crate) fn preview(text: String) -> String {
    match text.char_indices().nth(MAX_PREVIEW_CHARS) {
        Some((index, _)) => format!("{}…", &text[..index]),
        None => text,
    }
}
