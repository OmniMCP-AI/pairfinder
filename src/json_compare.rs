//! Read-only comparisons of selected JSON files.

use crate::text_diff::{read_utf8_file, DiffSide, SkippedInput};
use serde::{
    de::{MapAccess, Visitor},
    Deserialize, Deserializer, Serialize,
};
use serde_json::value::RawValue;
use std::{
    collections::{btree_map::Entry, BTreeMap, BTreeSet},
    fmt::{self, Write},
    path::Path,
    sync::atomic::{AtomicBool, Ordering},
};

const MAX_DEPTH: usize = 64;
const MAX_CHANGES: usize = 500;
const MAX_REPORT_BYTES: usize = 128 * 1024;
const MAX_PREVIEW_CHARS: usize = 160;

#[derive(Debug, Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum JsonComparison {
    Compared { rows: Vec<JsonChange> },
    Skipped { inputs: Vec<SkippedInput> },
    WorkLimit { reason: String },
    Cancelled,
}

#[derive(Debug, Serialize)]
pub struct JsonChange {
    pub path: String,
    pub left: Option<String>,
    pub right: Option<String>,
}

/// Compare two UTF-8 .json regular files up to 512 KiB each. The reads are
/// checked individually, not taken from a shared snapshot. Inputs are never written.
pub fn compare_json_files(
    left: impl AsRef<Path>,
    right: impl AsRef<Path>,
    cancel: &AtomicBool,
) -> JsonComparison {
    let texts = [left.as_ref(), right.as_ref()].map(|path| read_json_text(path, cancel));
    let mut skipped = Vec::new();
    let mut values = Vec::new();
    for (side, text) in [DiffSide::Left, DiffSide::Right].into_iter().zip(&texts) {
        if cancel.load(Ordering::Relaxed) {
            return JsonComparison::Cancelled;
        }
        let parsed = text.as_deref().map_err(Clone::clone).and_then(parse_json);
        match parsed {
            Ok(value) => values.push(value),
            Err(reason) => skipped.push(SkippedInput { side, reason }),
        }
    }
    if cancel.load(Ordering::Relaxed) {
        return JsonComparison::Cancelled;
    }
    if !skipped.is_empty() {
        return JsonComparison::Skipped { inputs: skipped };
    }
    let mut report = Report {
        rows: Vec::new(),
        bytes: 0,
        cancel,
    };
    match report.compare(&mut "$".to_owned(), values.first(), values.get(1)) {
        Ok(()) => JsonComparison::Compared { rows: report.rows },
        Err(outcome) => outcome,
    }
}

fn read_json_text(path: &Path, cancel: &AtomicBool) -> Result<String, String> {
    if cancel.load(Ordering::Relaxed) {
        return Err("Reading cancelled.".to_owned());
    }
    if !path
        .extension()
        .is_some_and(|extension| extension.eq_ignore_ascii_case("json"))
    {
        return Err("Choose a .json file for this side.".to_owned());
    }
    read_utf8_file(path, cancel)
}

#[derive(PartialEq)]
enum JsonValue<'a> {
    Object(BTreeMap<String, JsonValue<'a>>),
    Array(Vec<JsonValue<'a>>),
    String(String),
    Literal(&'a str),
}

fn parse_json(text: &str) -> Result<JsonValue<'_>, String> {
    let raw = serde_json::from_str(text).map_err(invalid_json)?;
    JsonValue::parse(raw, 0)
}

fn invalid_json(error: serde_json::Error) -> String {
    format!("Invalid JSON. {error}. Check the file's JSON syntax and encoding.")
}

impl<'a> JsonValue<'a> {
    fn parse(raw: &'a RawValue, depth: usize) -> Result<Self, String> {
        if depth > MAX_DEPTH {
            return Err(format!(
                "JSON exceeds {MAX_DEPTH} levels of nesting. Choose a shallower JSON file."
            ));
        }
        let text = raw.get();
        match text.as_bytes()[0] {
            b'{' => {
                let object: ObjectEntries<'a> = serde_json::from_str(text).map_err(invalid_json)?;
                let mut entries = BTreeMap::new();
                for (key, value) in object.0 {
                    match entries.entry(key) {
                        Entry::Vacant(entry) => {
                            entry.insert(Self::parse(value, depth + 1)?);
                        }
                        Entry::Occupied(entry) => {
                            let key: String = entry.key().chars().take(MAX_PREVIEW_CHARS).collect();
                            return Err(format!(
                                "Duplicate object key {key:?}. Use unique keys in each object."
                            ));
                        }
                    }
                }
                Ok(Self::Object(entries))
            }
            b'[' => {
                let array: Vec<&RawValue> = serde_json::from_str(text).map_err(invalid_json)?;
                array
                    .into_iter()
                    .map(|value| Self::parse(value, depth + 1))
                    .collect::<Result<_, _>>()
                    .map(Self::Array)
            }
            b'"' => serde_json::from_str(text)
                .map(Self::String)
                .map_err(invalid_json),
            // RawValue validates JSON literals. Keep number tokens verbatim to
            // avoid hiding edits through rounded floating-point values.
            _ => Ok(Self::Literal(text)),
        }
    }

    fn preview(&self) -> String {
        let text = match self {
            Self::Object(entries) => return format!("Object ({} keys)", entries.len()),
            Self::Array(entries) => return format!("Array ({} items)", entries.len()),
            Self::String(text) => serde_json::to_string(text).expect("strings serialize to JSON"),
            Self::Literal(text) => (*text).to_owned(),
        };
        match text.char_indices().nth(MAX_PREVIEW_CHARS) {
            Some((index, _)) => format!("{}…", &text[..index]),
            None => text,
        }
    }
}

// A regular map deserializer can silently overwrite a duplicate key.
struct ObjectEntries<'a>(Vec<(String, &'a RawValue)>);

impl<'de> Deserialize<'de> for ObjectEntries<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjectVisitor;
        impl<'de> Visitor<'de> for ObjectVisitor {
            type Value = ObjectEntries<'de>;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a JSON object with unique keys")
            }

            fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Self::Value, M::Error> {
                let mut entries = Vec::new();
                while let Some(entry) = map.next_entry()? {
                    entries.push(entry);
                }
                Ok(ObjectEntries(entries))
            }
        }
        deserializer.deserialize_map(ObjectVisitor)
    }
}

struct Report<'a> {
    rows: Vec<JsonChange>,
    bytes: usize,
    cancel: &'a AtomicBool,
}

impl Report<'_> {
    fn compare(
        &mut self,
        path: &mut String,
        left: Option<&JsonValue<'_>>,
        right: Option<&JsonValue<'_>>,
    ) -> Result<(), JsonComparison> {
        if self.cancel.load(Ordering::Relaxed) {
            return Err(JsonComparison::Cancelled);
        }
        let parent = path.len();
        match (left, right) {
            (Some(JsonValue::Object(left)), Some(JsonValue::Object(right))) => {
                for key in left.keys().chain(right.keys()).collect::<BTreeSet<_>>() {
                    let key_literal = serde_json::to_string(key).expect("keys serialize to JSON");
                    write!(path, "[{key_literal}]").expect("writing to a string succeeds");
                    self.compare(path, left.get(key), right.get(key))?;
                    path.truncate(parent);
                }
            }
            (Some(JsonValue::Array(left)), Some(JsonValue::Array(right))) => {
                for index in 0..left.len().max(right.len()) {
                    write!(path, "[{index}]").expect("writing to a string succeeds");
                    self.compare(path, left.get(index), right.get(index))?;
                    path.truncate(parent);
                }
            }
            _ if left != right => {
                let left = left.map(JsonValue::preview);
                let right = right.map(JsonValue::preview);
                self.bytes += path.len()
                    + left.as_ref().map_or(0, String::len)
                    + right.as_ref().map_or(0, String::len);
                if self.rows.len() == MAX_CHANGES || self.bytes > MAX_REPORT_BYTES {
                    return Err(JsonComparison::WorkLimit {
                        reason: format!("The field report exceeds {MAX_CHANGES} changes or 128 KiB of preview text. Compare smaller JSON files or open them in your editor."),
                    });
                }
                self.rows.push(JsonChange {
                    path: path.to_owned(),
                    left,
                    right,
                });
            }
            _ => {}
        }
        Ok(())
    }
}
