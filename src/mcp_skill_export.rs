use rustix::fs::{fstat, openat, FileType, Mode, OFlags};
use std::{
    fs::File,
    io::{self, Read},
    path::Path,
};

#[derive(Clone)]
pub(super) struct SpringCleaningExportV1 {
    pub(super) name: String,
    pub(super) drafts_with_customers: bool,
}

impl SpringCleaningExportV1 {
    pub(super) fn verify(document: &Path, name: &str, grouping: &str) -> io::Result<Self> {
        if name.len() > 64
            || !name.split('-').all(|part| {
                !part.is_empty()
                    && part
                        .bytes()
                        .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
            })
        {
            return Err(invalid("Invalid approved Spring Cleaning skill name."));
        }
        let (drafts_with_customers, instruction) = match grouping {
            "customer" => (true, "Keep drafts under each customer."),
            "together" => (false, "Group drafts together."),
            _ => {
                return Err(invalid(
                    "Approved draft grouping must be customer or together.",
                ))
            }
        };
        // Match the same exact export as Swift's SpringCleaningSkill.matchingExport.
        let expected = format!(
            r#"---
name: "{name}"
description: Preview a read-only Spring Cleaning review of a folder selected by the user.
metadata:
  pairfinder-format: "1"
  pairfinder-grouping: "{grouping}"
---

# Spring Cleaning review

1. Ask the user to approve a local folder for a metadata-only review.
2. Identify signed records, editable sources and likely drafts by filename.
3. {instruction}
4. Show the original and proposed trees and identify unchecked or ambiguous items. Leave the files in place.

## Required tool

Use PairFinder's built-in Spring Cleaning reviewer (pairfinder-cleaning).

## Sample input

A folder with Example signed.pdf and Example draft.docx.
"#
        );
        if document.file_name().and_then(|name| name.to_str()) != Some("SKILL.md") {
            return Err(invalid("Select an exported Spring Cleaning SKILL.md."));
        }
        let parent = document
            .parent()
            .filter(|path| !path.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let directory = crate::spring_cleaning::open_local_root(parent)?;
        let opened = openat(
            &directory,
            "SKILL.md",
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        if FileType::from_raw_mode(fstat(&opened)?.st_mode) != FileType::RegularFile {
            return Err(invalid("Choose a regular Spring Cleaning SKILL.md file."));
        }
        let mut bytes = Vec::new();
        File::from(opened)
            .take(expected.len() as u64 + 1)
            .read_to_end(&mut bytes)?;
        if bytes != expected.as_bytes() {
            return Err(invalid(
                "SKILL.md does not match the approved Spring Cleaning v1 name and grouping.",
            ));
        }
        Ok(Self {
            name: name.to_owned(),
            drafts_with_customers,
        })
    }
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}
