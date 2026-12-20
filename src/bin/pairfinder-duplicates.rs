use pairfinder_core::exact_duplicates::find_exact_duplicates;
use serde_json::json;
use std::env;
use std::io::{self, Write};
use std::path::Path;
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
            "expected: pairfinder-duplicates folder [--preview]",
        )
    };
    let root = args.next().ok_or_else(usage)?;
    let (group_limit, path_limit) = match args.next() {
        None => (usize::MAX, usize::MAX),
        Some(flag) if flag == "--preview" && args.next().is_none() => (100, 8),
        _ => return Err(usage()),
    };
    let report = find_exact_duplicates(&root, &AtomicBool::new(false));
    let groups = report
        .groups
        .iter()
        .take(group_limit)
        .map(|group| {
            json!({
                "fileBytes": group.file_bytes,
                "fileCount": group.paths.len(),
                "paths": group.paths.iter().take(path_limit).map(|path| display_path(path)).collect::<Vec<_>>(),
            })
        })
        .collect::<Vec<_>>();
    let errors = report
        .errors
        .iter()
        .map(|error| json!({ "path": display_path(&error.path), "message": error.message }))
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

fn display_path(path: &Path) -> String {
    if path.as_os_str().is_empty() {
        return ".".to_owned();
    }
    path.iter()
        .map(|component| match component.to_str() {
            Some(name) => name.to_owned(),
            None => {
                let hex: String = component
                    .as_encoded_bytes()
                    .iter()
                    .map(|byte| format!("{byte:02x}"))
                    .collect();
                format!("[non-UTF-8: {hex}]")
            }
        })
        .collect::<Vec<_>>()
        .join("/")
}
