//! Three-way merge drafts for bounded local text files.

use crate::text_diff::read_text;
use serde::Serialize;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

#[cfg(unix)]
use {
    crate::text_diff::ALIGNMENT_MILLISECONDS,
    similar::{DiffTag, TextDiff},
    std::{
        ops::Range,
        time::{Duration, Instant},
    },
};

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum TextMerge {
    Compared { chunks: Vec<MergeChunk> },
    Skipped { inputs: Vec<SkippedMergeInput> },
    WorkLimit { milliseconds: u64 },
    Cancelled,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct SkippedMergeInput {
    pub side: &'static str,
    pub reason: String,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum MergeChunk {
    Unchanged {
        text: String,
    },
    Change {
        base_line: usize,
        base: String,
        left: String,
        right: String,
        /// The automatic result, or None when this hunk requires a choice.
        text: Option<String>,
    },
}

/// Read three UTF-8 regular files with the same limits as a two-way text
/// comparison. The reads are not a common snapshot. All merge work is read-only.
pub fn merge_files(
    base: impl AsRef<Path>,
    left: impl AsRef<Path>,
    right: impl AsRef<Path>,
    cancel: &AtomicBool,
) -> TextMerge {
    let mut texts = Vec::with_capacity(3);
    let mut inputs = Vec::new();
    for (side, path) in [
        ("base", base.as_ref()),
        ("left", left.as_ref()),
        ("right", right.as_ref()),
    ] {
        if cancel.load(Ordering::Relaxed) {
            return TextMerge::Cancelled;
        }
        match read_text(path, cancel) {
            Ok(text) => texts.push(text),
            Err(reason) => inputs.push(SkippedMergeInput { side, reason }),
        }
    }
    if cancel.load(Ordering::Relaxed) {
        return TextMerge::Cancelled;
    }
    if !inputs.is_empty() {
        return TextMerge::Skipped { inputs };
    }
    merge_text(&texts[0], &texts[1], &texts[2], cancel)
}

#[cfg(unix)]
struct Edit<'a> {
    base: Range<usize>,
    replacement: &'a [&'a str],
    left: bool,
}

#[cfg(unix)]
fn merge_text(base: &str, left: &str, right: &str, cancel: &AtomicBool) -> TextMerge {
    let deadline = Instant::now() + Duration::from_millis(ALIGNMENT_MILLISECONDS);
    let base: Vec<_> = base.split_inclusive('\n').collect();
    let left: Vec<_> = left.split_inclusive('\n').collect();
    let right: Vec<_> = right.split_inclusive('\n').collect();
    let mut edits = Vec::new();
    for (is_left, other) in [(true, &left), (false, &right)] {
        let diff = TextDiff::configure()
            .deadline(deadline)
            .diff_slices(&base, other);
        if cancel.load(Ordering::Relaxed) {
            return TextMerge::Cancelled;
        }
        if Instant::now() >= deadline {
            return TextMerge::WorkLimit {
                milliseconds: ALIGNMENT_MILLISECONDS,
            };
        }
        for op in diff.ops() {
            let (tag, base, replacement) = op.as_tag_tuple();
            if tag == DiffTag::Replace && base.len() == replacement.len() {
                // Pair same-length replacements line by line so an agreed
                // change can sit next to a unilateral one without conflict.
                for (old, new) in base.zip(replacement) {
                    edits.push(Edit {
                        base: old..old + 1,
                        replacement: &other[new..new + 1],
                        left: is_left,
                    });
                }
            } else if tag != DiffTag::Equal {
                edits.push(Edit {
                    base,
                    replacement: &other[replacement],
                    left: is_left,
                });
            }
        }
    }
    edits.sort_by_key(|edit| (edit.base.start, edit.base.end));

    let mut chunks = Vec::new();
    let mut base_cursor = 0;
    let mut groups = edits.as_slice();
    while let Some(first) = groups.first() {
        if cancel.load(Ordering::Relaxed) {
            return TextMerge::Cancelled;
        }
        let start = first.base.start;
        let mut end = first.base.end;
        let mut count = 1;
        for next in &groups[1..] {
            // Adjacent ranges can both apply. Two insertions at the same
            // position, or an insertion inside a replaced range, overlap.
            let appends_to_incomplete_line = next.base.start == end
                && next.base.is_empty()
                && groups[..count].iter().any(|edit| {
                    edit.left != next.left
                        && edit.base.end == end
                        && edit
                            .replacement
                            .last()
                            .is_some_and(|line| !line.ends_with('\n'))
                });
            if next.base.start < end
                || (start == end && next.base == first.base)
                || appends_to_incomplete_line
            {
                end = end.max(next.base.end);
                count += 1;
            } else {
                break;
            }
        }
        push_unchanged(&mut chunks, &base[base_cursor..start]);
        let (group, remaining) = groups.split_at(count);
        let left = apply_edits(&base, start..end, group.iter().filter(|edit| edit.left));
        let right = apply_edits(&base, start..end, group.iter().filter(|edit| !edit.left));
        let original = base[start..end].concat();
        let text = if left == right || right == original {
            Some(left.clone())
        } else if left == original {
            Some(right.clone())
        } else if group.iter().all(|edit| edit.replacement.is_empty()) {
            // The overlapping deletions together cover the entire hunk.
            Some(String::new())
        } else {
            None
        };
        chunks.push(MergeChunk::Change {
            base_line: start + 1,
            base: original,
            left,
            right,
            text,
        });
        groups = remaining;
        base_cursor = end;
    }
    push_unchanged(&mut chunks, &base[base_cursor..]);
    if cancel.load(Ordering::Relaxed) {
        TextMerge::Cancelled
    } else {
        TextMerge::Compared { chunks }
    }
}

#[cfg(unix)]
fn push_unchanged(chunks: &mut Vec<MergeChunk>, lines: &[&str]) {
    if !lines.is_empty() {
        chunks.push(MergeChunk::Unchanged {
            text: lines.concat(),
        });
    }
}

#[cfg(unix)]
fn apply_edits<'a>(
    base: &[&str],
    region: Range<usize>,
    edits: impl Iterator<Item = &'a Edit<'a>>,
) -> String {
    let mut text = String::new();
    let mut cursor = region.start;
    for edit in edits {
        text.push_str(&base[cursor..edit.base.start].concat());
        for line in edit.replacement {
            text.push_str(line);
        }
        cursor = edit.base.end;
    }
    text.push_str(&base[cursor..region.end].concat());
    text
}

#[cfg(not(unix))]
fn merge_text(_: &str, _: &str, _: &str, _: &AtomicBool) -> TextMerge {
    unreachable!("this platform cannot read inputs for text merge")
}
