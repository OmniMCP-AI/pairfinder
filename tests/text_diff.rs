#![cfg(unix)]

use pairfinder_core::text_diff::{diff_files, DiffKind, TextDiff};
use std::fs;
use std::io;
use std::sync::atomic::AtomicBool;

#[test]
fn aligns_changes_with_original_line_numbers() -> io::Result<()> {
    let directory = tempfile::tempdir()?;
    let left = directory.path().join("left.txt");
    let right = directory.path().join("right.txt");
    fs::write(&left, "first\nold\nlast\n")?;
    fs::write(&right, "first\nnew\nextra\nlast\n")?;

    let TextDiff::Compared { identical, rows } = diff_files(&left, &right, &AtomicBool::new(false))
    else {
        panic!("expected a complete comparison");
    };
    assert!(!identical);
    let cells = rows
        .iter()
        .map(|row| {
            (
                row.kind,
                row.left
                    .as_ref()
                    .map(|line| (line.number, line.text.as_str())),
                row.right
                    .as_ref()
                    .map(|line| (line.number, line.text.as_str())),
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(
        cells,
        [
            (DiffKind::Equal, Some((1, "first")), Some((1, "first"))),
            (DiffKind::Replace, Some((2, "old")), Some((2, "new"))),
            (DiffKind::Insert, None, Some((3, "extra"))),
            (DiffKind::Equal, Some((3, "last")), Some((4, "last"))),
        ],
    );
    Ok(())
}

#[test]
fn preserves_blank_lines_and_distinguishes_line_endings() -> io::Result<()> {
    use pairfinder_core::text_diff::LineEnding;

    let directory = tempfile::tempdir()?;
    let left = directory.path().join("left.txt");
    let right = directory.path().join("right.txt");
    let cancel = AtomicBool::new(false);
    fs::write(&left, "café\r\n\nlast")?;
    fs::copy(&left, &right)?;
    let TextDiff::Compared { identical, rows } = diff_files(&left, &right, &cancel) else {
        panic!("expected an identical comparison");
    };
    assert!(identical);
    assert!(rows
        .iter()
        .all(|row| row.kind == DiffKind::Equal && row.left == row.right));
    let lines = rows
        .iter()
        .map(|row| {
            let line = row.left.as_ref().unwrap();
            (line.text.as_str(), &line.ending)
        })
        .collect::<Vec<_>>();
    assert_eq!(
        lines,
        [
            ("café", &LineEnding::Crlf),
            ("", &LineEnding::Lf),
            ("last", &LineEnding::NoNewline),
        ]
    );

    fs::write(&right, "café\n\nlast\n")?;
    let TextDiff::Compared { identical, rows } = diff_files(&left, &right, &cancel) else {
        panic!("expected a complete comparison");
    };
    assert!(!identical);
    assert_eq!(
        rows.iter().map(|row| row.kind).collect::<Vec<_>>(),
        [DiffKind::Replace, DiffKind::Equal, DiffKind::Replace,]
    );
    Ok(())
}

#[test]
fn reports_oversized_and_binary_inputs_on_their_respective_sides() -> io::Result<()> {
    use pairfinder_core::text_diff::DiffSide;

    let directory = tempfile::tempdir()?;
    let left = directory.path().join("large.txt");
    let right = directory.path().join("binary");
    fs::File::create(&left)?.set_len(524_289)?;
    fs::write(&right, b"data\xff")?;

    let TextDiff::Skipped { inputs } = diff_files(&left, &right, &AtomicBool::new(false)) else {
        panic!("expected both inputs to be skipped");
    };
    assert_eq!(inputs.len(), 2);
    assert_eq!(inputs[0].side, DiffSide::Left);
    assert!(inputs[0].reason.contains("524289 bytes"));
    assert_eq!(inputs[1].side, DiffSide::Right);
    assert!(inputs[1].reason.contains("Expected UTF-8"));
    Ok(())
}

#[test]
fn reports_the_long_line_and_excess_line_count() -> io::Result<()> {
    let directory = tempfile::tempdir()?;
    let left = directory.path().join("long-line.txt");
    let right = directory.path().join("many-lines.txt");
    fs::write(&left, format!("short\n{}\n", "x".repeat(8_193)))?;
    fs::write(&right, "\n".repeat(2_001))?;

    let TextDiff::Skipped { inputs } = diff_files(&left, &right, &AtomicBool::new(false)) else {
        panic!("expected both inputs to be skipped");
    };
    assert_eq!(inputs.len(), 2);
    assert!(inputs[0].reason.contains("Line 2 has 8193 bytes"));
    assert!(inputs[1].reason.contains("2000-line limit"));
    Ok(())
}

#[test]
fn rejects_symlinks_and_returns_cancelled_without_opening_inputs() -> io::Result<()> {
    let directory = tempfile::tempdir()?;
    let left = directory.path().join("link");
    let right = directory.path().join("target.txt");
    fs::write(&right, "target contents\n")?;
    std::os::unix::fs::symlink(&right, &left)?;

    let TextDiff::Skipped { inputs } = diff_files(&left, &right, &AtomicBool::new(false)) else {
        panic!("expected the symlink to be skipped");
    };
    assert_eq!(inputs.len(), 1);
    assert!(inputs[0].reason.contains("regular file"));
    assert_eq!(
        diff_files(
            &left,
            directory.path().join("missing"),
            &AtomicBool::new(true)
        ),
        TextDiff::Cancelled
    );
    Ok(())
}
