#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("Protected conversion is available on macOS.");
    std::process::exit(1);
}

#[cfg(target_os = "macos")]
mod local_destination;

#[cfg(target_os = "macos")]
fn main() {
    if let Err(error) = macos::run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use super::local_destination::mutable_path;
    use pairfinder_core::operation_journal::protect_journal_path;
    use pairfinder_core::reviewed_copy::{
        protected_conversion::ProtectedConversion, CopyConfirmation,
    };
    use serde_json::{json, Value};
    use std::ffi::OsString;
    use std::io::{self, Write};
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicBool, Ordering};

    static INTERRUPTED: AtomicBool = AtomicBool::new(false);

    extern "C" fn interrupt(_: libc::c_int) {
        INTERRUPTED.store(true, Ordering::Relaxed);
    }

    fn cancelled() -> bool {
        // The app keeps a dedicated pipe open for this approval session. An EOF
        // from app exit or cancellation lets us kill and reap the child first.
        let mut descriptor = libc::pollfd {
            fd: 0,
            events: libc::POLLIN,
            revents: 0,
        };
        let ready = unsafe { libc::poll(&mut descriptor, 1, 0) };
        INTERRUPTED.load(Ordering::Relaxed)
            || (ready > 0
                && descriptor.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0)
    }

    pub(super) fn run() -> io::Result<()> {
        let mut arguments = std::env::args_os().skip(1);
        let invalid = || {
            io::Error::new(io::ErrorKind::InvalidInput,
            "Use preview SOURCE DESTINATION POINTS, preview-html SOURCE DESTINATION POINTS, preview-gzip SOURCE DESTINATION LEVEL, preview-gunzip SOURCE DESTINATION, preview-plist-json SOURCE DESTINATION or apply EVIDENCE, followed by optional --protect PATH pairs.")
        };
        let subcommand = arguments.next().ok_or_else(invalid)?;
        let output = match subcommand.to_str() {
            Some(
                operation @ ("preview" | "preview-html" | "preview-gzip" | "preview-gunzip"
                | "preview-plist-json"),
            ) => {
                let source = mutable_path(&PathBuf::from(arguments.next().ok_or_else(invalid)?))?;
                let destination =
                    mutable_path(&PathBuf::from(arguments.next().ok_or_else(invalid)?))?;
                let setting: Option<u8> =
                    if matches!(operation, "preview-gunzip" | "preview-plist-json") {
                        None
                    } else {
                        let value = arguments
                            .next()
                            .and_then(|value| {
                                let text = value.to_str()?;
                                if !text.bytes().all(|byte| byte.is_ascii_digit()) {
                                    return None;
                                }
                                text.parse().ok()
                            })
                            .ok_or_else(|| match operation {
                                "preview-gzip" => io::Error::other(
                                    "Enter a whole-number compression level from 1 to 9.",
                                ),
                                _ => io::Error::other(
                                    "Enter a whole-number font size from 8 to 48 points.",
                                ),
                            })?;
                        Some(value)
                    };
                let protected = protected_paths(arguments)?;
                authorize(&source, &destination, &protected)?;
                let (conversion, content) = match (operation, setting) {
                    ("preview-plist-json", None) => {
                        let (conversion, sample, size) =
                            ProtectedConversion::preview_plist_json(&source, &destination)?;
                        (conversion, json!({"sampleJson": sample, "jsonBytes": size}))
                    }
                    ("preview-gunzip", None) => {
                        let (conversion, compressed_bytes, expanded_bytes) =
                            ProtectedConversion::preview_gunzip(&source, &destination)?;
                        (
                            conversion,
                            json!({"compressedBytes": compressed_bytes, "expandedBytes": expanded_bytes}),
                        )
                    }
                    ("preview-gzip", Some(level)) => {
                        let (conversion, original_bytes, compressed_bytes) =
                            ProtectedConversion::preview_gzip(&source, &destination, level)?;
                        (
                            conversion,
                            json!({"originalBytes": original_bytes, "compressedBytes": compressed_bytes}),
                        )
                    }
                    ("preview-html", Some(points)) => {
                        let (conversion, html) =
                            ProtectedConversion::preview_html(&source, &destination, points)?;
                        (conversion, json!({"sampleHtml": html}))
                    }
                    ("preview", Some(points)) => {
                        let (conversion, sample) =
                            ProtectedConversion::preview(&source, &destination, points)?;
                        let content = json!({"sample": sample, "sampleRtf": conversion.preview_rtf(&sample)?});
                        (conversion, content)
                    }
                    _ => return Err(invalid()),
                };
                let mut preview = content;
                preview["argv"] = json!(conversion.argv()?);
                preview["destination"] = json!(destination);
                preview["evidence"] = json!(serde_json::to_string(&conversion)?);
                preview
            }
            Some("apply") => {
                let approved = arguments.next().ok_or_else(invalid)?;
                let conversion: ProtectedConversion =
                    serde_json::from_str(approved.to_str().ok_or_else(invalid)?)?;
                let protected = protected_paths(arguments)?;
                let (source, destination) = conversion.paths()?;
                let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
                action.sa_sigaction = interrupt as *const () as usize;
                unsafe {
                    libc::sigemptyset(&mut action.sa_mask);
                    if libc::sigaction(libc::SIGTERM, &action, std::ptr::null_mut()) != 0
                        || libc::sigaction(libc::SIGINT, &action, std::ptr::null_mut()) != 0
                    {
                        return Err(io::Error::last_os_error());
                    }
                }
                let outcome = authorize(&source, &destination, &protected)
                    .and_then(|()| conversion.apply(cancelled));
                apply_output(outcome, &destination)?
            }
            _ => return Err(invalid()),
        };
        let stdout = io::stdout();
        let mut out = stdout.lock();
        serde_json::to_writer(&mut out, &output)?;
        writeln!(out)
    }

    fn protected_paths(mut arguments: impl Iterator<Item = OsString>) -> io::Result<Vec<PathBuf>> {
        let mut paths = Vec::new();
        let invalid = || io::Error::other("Expected --protect PATH.");
        while let Some(flag) = arguments.next() {
            if flag != "--protect" {
                return Err(invalid());
            }
            paths.push(PathBuf::from(arguments.next().ok_or_else(invalid)?));
        }
        Ok(paths)
    }

    fn authorize(source: &Path, destination: &Path, protected: &[PathBuf]) -> io::Result<()> {
        for path in [source, destination] {
            if mutable_path(path)? != path {
                return Err(io::Error::other(
                    "Reviewed location changed. Preview it again.",
                ));
            }
            for root in protected {
                protect_journal_path(root, path)?;
            }
        }
        Ok(())
    }

    fn apply_output(
        outcome: io::Result<CopyConfirmation>,
        destination: &Path,
    ) -> io::Result<Value> {
        let (status, message, undo) = match outcome {
            Ok(CopyConfirmation::Copied(receipt)) => {
                ("copied", None, Some(serde_json::to_string(&receipt)?))
            }
            Ok(CopyConfirmation::NeedsInspection(error)) => {
                ("inspect", Some(error.to_string()), None)
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => ("cancelled", None, None),
            Err(error) => ("blocked", Some(error.to_string()), None),
        };
        Ok(json!({"status": status, "message": message, "destination": destination, "undo": undo }))
    }
}
