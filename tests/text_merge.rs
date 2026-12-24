#![cfg(unix)]

use serde_json::Value;
use std::{fs, io, process::Command};

#[test]
fn merges_adjacent_edits_from_the_two_selected_files() -> io::Result<()> {
    let fixture = tempfile::tempdir()?;
    let base = fixture.path().join("common");
    let left = fixture.path().join("selected-left");
    let right = fixture.path().join("selected-right");
    fs::write(&base, "one\r\ntwo\r\nlast")?;
    fs::write(&left, "left\r\ntwo\r\nlast")?;
    fs::write(&right, "one\r\nright\r\nlast")?;

    let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-diff"))
        .arg("--three-way")
        .args([&base, &left, &right])
        .output()?;
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let report: Value = serde_json::from_slice(&output.stdout)?;
    assert_eq!(report["status"], "compared");
    let chunks = report["chunks"].as_array().expect("merge chunks");
    assert_eq!(
        chunks
            .iter()
            .map(|chunk| chunk["text"].as_str().unwrap())
            .collect::<String>(),
        "left\r\nright\r\nlast"
    );
    Ok(())
}

#[test]
fn exposes_conflicts_with_the_exact_bytes_from_all_three_inputs() -> io::Result<()> {
    use pairfinder_core::text_merge::{merge_files, MergeChunk, TextMerge};
    use std::sync::atomic::AtomicBool;

    let fixture = tempfile::tempdir()?;
    let base = fixture.path().join("base");
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    fs::write(&base, "intro\noriginal\nseparator\nlast\n")?;
    fs::write(&left, "intro\nleft\nseparator\nlast")?;
    fs::write(&right, "intro\nright\nseparator\nlast\nappend\n")?;

    let TextMerge::Compared { chunks } = merge_files(&base, &left, &right, &AtomicBool::new(false))
    else {
        panic!("expected a complete comparison");
    };
    assert_eq!(
        chunks,
        [
            MergeChunk::Unchanged {
                text: "intro\n".into()
            },
            MergeChunk::Change {
                base_line: 2,
                base: "original\n".into(),
                left: "left\n".into(),
                right: "right\n".into(),
                text: None,
            },
            MergeChunk::Unchanged {
                text: "separator\n".into()
            },
            MergeChunk::Change {
                base_line: 4,
                base: "last\n".into(),
                left: "last".into(),
                right: "last\nappend\n".into(),
                text: None,
            },
        ]
    );
    Ok(())
}

#[test]
fn cancelled_merge_does_not_open_missing_inputs() {
    use pairfinder_core::text_merge::{merge_files, TextMerge};
    use std::sync::atomic::AtomicBool;

    assert_eq!(
        merge_files(
            "missing-base",
            "missing-left",
            "missing-right",
            &AtomicBool::new(true)
        ),
        TextMerge::Cancelled
    );
}

#[test]
fn keeps_agreed_line_changes_next_to_a_one_sided_change() -> io::Result<()> {
    use pairfinder_core::text_merge::{merge_files, MergeChunk, TextMerge};
    use std::sync::atomic::AtomicBool;

    let fixture = tempfile::tempdir()?;
    let base = fixture.path().join("base");
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    fs::write(&base, "first\nsecond\n")?;
    fs::write(&left, "agreed\nleft-only\n")?;
    fs::write(&right, "agreed\nsecond\n")?;

    let TextMerge::Compared { chunks } = merge_files(&base, &left, &right, &AtomicBool::new(false))
    else {
        panic!("expected a complete comparison");
    };
    let merged: String = chunks
        .iter()
        .map(|chunk| match chunk {
            MergeChunk::Unchanged { text }
            | MergeChunk::Change {
                text: Some(text), ..
            } => text,
            _ => panic!("shared changes should never conflict"),
        })
        .cloned()
        .collect();
    assert_eq!(merged, "agreed\nleft-only\n");
    Ok(())
}

#[test]
fn combines_overlapping_deletions_from_both_sides() -> io::Result<()> {
    use pairfinder_core::text_merge::{merge_files, MergeChunk, TextMerge};
    use std::sync::atomic::AtomicBool;

    let fixture = tempfile::tempdir()?;
    let base = fixture.path().join("base");
    let left = fixture.path().join("left");
    let right = fixture.path().join("right");
    for (original, first, second, expected) in [
        (
            "prefix\nfirst\nshared\nlast\nsuffix\n",
            "prefix\nlast\nsuffix\n",
            "prefix\nfirst\nsuffix\n",
            "prefix\nsuffix\n",
        ),
        ("first\nshared\nlast\n", "", "first\n", ""),
    ] {
        fs::write(&base, original)?;
        fs::write(&left, first)?;
        fs::write(&right, second)?;
        for (first, second) in [(&left, &right), (&right, &left)] {
            let TextMerge::Compared { chunks } =
                merge_files(&base, first, second, &AtomicBool::new(false))
            else {
                panic!("expected a complete comparison");
            };
            let merged: String = chunks
                .into_iter()
                .map(|chunk| match chunk {
                    MergeChunk::Unchanged { text }
                    | MergeChunk::Change {
                        text: Some(text), ..
                    } => text,
                    _ => panic!("overlapping deletions should merge without a conflict"),
                })
                .collect();
            assert_eq!(merged, expected);
        }
    }
    Ok(())
}
