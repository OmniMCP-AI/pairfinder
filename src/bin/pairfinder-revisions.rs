#[cfg(unix)]
fn main() {
    use pairfinder_core::document_revisions::{
        compare_document_files, compare_reviewed_body, compare_word, compare_word_files,
        review_body_content, review_folder, review_word_content,
    };
    use std::{
        env,
        io::{self, Write},
        os::unix::ffi::OsStrExt,
        path::Path,
    };

    let result = (|| {
        let args: Vec<_> = env::args_os().skip(1).collect();
        let mut output = io::stdout().lock();
        match args.as_slice() {
            [root] => serde_json::to_writer(&mut output, &review_folder(Path::new(root))?)?,
            [flag, root, scope] if flag == "--word-evidence" => {
                let scope = serde_json::from_slice(scope.as_bytes())?;
                serde_json::to_writer(&mut output, &review_word_content(Path::new(root), &scope)?)?;
            }
            [flag, root, scope] if flag == "--body-evidence" => {
                let scope = serde_json::from_slice(scope.as_bytes())?;
                serde_json::to_writer(&mut output, &review_body_content(Path::new(root), &scope)?)?;
            }
            [flag, root, selection] if flag == "--compare-word" => {
                let pair = serde_json::from_slice(selection.as_bytes())?;
                serde_json::to_writer(&mut output, &compare_word(Path::new(root), &pair)?)?;
            }
            [flag, root, selection] if flag == "--compare-reviewed-body" => {
                let pair = serde_json::from_slice(selection.as_bytes())?;
                serde_json::to_writer(
                    &mut output,
                    &compare_reviewed_body(Path::new(root), &pair)?,
                )?;
            }
            [flag, left, right] if flag == "--compare-word-files" => {
                serde_json::to_writer(
                    &mut output,
                    &compare_word_files(Path::new(left), Path::new(right)),
                )?;
            }
            [flag, left, right] if flag == "--compare-document-files" => {
                serde_json::to_writer(
                    &mut output,
                    &compare_document_files(Path::new(left), Path::new(right)),
                )?;
            }
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "expected: pairfinder-revisions folder, --word-evidence folder scope, --body-evidence folder scope, --compare-word folder selection, --compare-reviewed-body folder selection, --compare-word-files left right, or --compare-document-files left right",
                ));
            }
        }
        writeln!(output)
    })();
    if let Err(error) = result {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[cfg(not(unix))]
fn main() {
    eprintln!("Document revisions are unavailable on this platform.");
    std::process::exit(1);
}
