use pairfinder_core::exact_duplicates::{
    display_relative_path, find_exact_duplicates, find_review_duplicates,
};
use serde::Deserialize;
use serde_json::json;
use std::env;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let mut args = env::args_os().skip(1);
    let usage = || {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected: pairfinder-duplicates folder [--preview | --review]",
        )
    };
    let root = args.next().ok_or_else(usage)?;
    let cancel = AtomicBool::new(false);
    let (report, group_limit, path_limit) = match args.next() {
        None => (
            find_exact_duplicates(&root, &cancel),
            usize::MAX,
            usize::MAX,
        ),
        Some(flag) if flag == "--preview" && args.next().is_none() => {
            (find_exact_duplicates(&root, &cancel), 100, 8)
        }
        Some(flag) if flag == "--review" && args.next().is_none() => {
            let review = read_review()?;
            (
                find_review_duplicates(
                    &root,
                    &cancel,
                    (review.device, review.inode),
                    &review.paths,
                ),
                1_000,
                1_000,
            )
        }
        _ => return Err(usage()),
    };
    let groups = report
        .groups
        .iter()
        .take(group_limit)
        .map(|group| {
            json!({
                "fileBytes": group.file_bytes,
                "fileCount": group.paths.len(),
                "paths": group.paths.iter().take(path_limit).map(|path| display_relative_path(path)).collect::<Vec<_>>(),
            })
        })
        .collect::<Vec<_>>();
    let errors = report
        .errors
        .iter()
        .map(
            |error| json!({ "path": display_relative_path(&error.path), "message": error.message }),
        )
        .collect::<Vec<_>>();
    let output = json!({
        "complete": report.complete,
        "limit": report.limit,
        "entriesScanned": report.entries_scanned,
        "potentialBytes": report.potential_bytes,
        "verifiedBytes": report.verified_bytes,
        "groupCount": report.groups.len(),
        "groups": groups,
        "skipped": report.skipped,
        "errors": errors,
    });
    let mut writer = io::stdout().lock();
    serde_json::to_writer(&mut writer, &output)?;
    writeln!(writer)
}

#[derive(Deserialize)]
struct Review {
    device: u64,
    inode: u64,
    paths: Vec<PathBuf>,
}

fn read_review() -> io::Result<Review> {
    const MAX_REQUEST: u64 = 2 * 1024 * 1024;
    let mut input = Vec::new();
    io::stdin().take(MAX_REQUEST + 1).read_to_end(&mut input)?;
    if input.len() as u64 > MAX_REQUEST {
        return Err(io::Error::other("review request too large"));
    }
    let review: Review = serde_json::from_slice(&input)?;
    if review.paths.len() > 1_000 || review.paths.iter().any(|path| {
        path.as_os_str().is_empty() || path.components().any(|component| {
            !matches!(component, std::path::Component::Normal(name) if
                name.to_str().is_some_and(|name| !name.starts_with('.') && !name.chars().any(char::is_control)))
        })
    }) {
        return Err(io::Error::other("invalid paths in review request"));
    }
    Ok(review)
}
