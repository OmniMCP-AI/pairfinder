use pairfinder_core::folder_purpose::PurposeStore;
use std::env;
use std::io::{self, Read};
#[cfg(unix)]
use std::path::Path;

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let args: Vec<_> = env::args_os().collect();
    if !(4..=5).contains(&args.len()) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected storage directory, action, folder and optional instruction file",
        ));
    }
    let action = args[2].to_str();
    let source = args.get(4);
    #[cfg(unix)]
    if let (Some("review-instruction"), Some(source)) = (action, source) {
        let review = pairfinder_core::folder_purpose::review_instruction(
            Path::new(&args[3]),
            Path::new(source),
        )?;
        println!(
            "{}",
            serde_json::to_string(&review).map_err(io::Error::other)?
        );
        return Ok(());
    }
    let store = PurposeStore::open(&args[1])?;
    match (action, source) {
        (Some("get"), None) => {
            println!(
                "{}",
                serde_json::to_string(&store.get(&args[3])?).map_err(io::Error::other)?
            );
        }
        (Some("memory"), None) => println!(
            "{}",
            serde_json::to_string(&store.memory(&args[3])?).map_err(io::Error::other)?
        ),
        (Some("set"), None) => {
            let mut purpose = String::new();
            io::stdin().take(1_000_001).read_to_string(&mut purpose)?;
            store.set(&args[3], &purpose)?;
        }
        (Some("reset"), None) => store.reset(&args[3])?,
        (Some("forget"), None) => store.forget_tree(&args[3])?,
        (Some("protect-drafts"), None) => store.set_draft_protection(&args[3], true)?,
        (Some("forget-draft-protection"), None) => store.set_draft_protection(&args[3], false)?,
        #[cfg(unix)]
        (Some("trust-instruction"), Some(source)) => {
            store.trust_instruction(Path::new(&args[3]), Path::new(source))?
        }
        _ => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unknown action",
            ))
        }
    }
    Ok(())
}
