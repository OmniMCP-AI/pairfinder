use pairfinder_core::folder_purpose::PurposeStore;
use std::env;
use std::io::{self, Read};

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let args: Vec<_> = env::args_os().collect();
    if args.len() != 4 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected storage directory, action and folder",
        ));
    }
    let store = PurposeStore::open(&args[1])?;
    match args[2].to_str() {
        Some("get") => {
            println!(
                "{}",
                serde_json::to_string(&store.get(&args[3])?).map_err(io::Error::other)?
            );
        }
        Some("memory") => println!(
            "{}",
            serde_json::to_string(&store.memory(&args[3])?).map_err(io::Error::other)?
        ),
        Some("set") => {
            let mut purpose = String::new();
            io::stdin().take(1_000_001).read_to_string(&mut purpose)?;
            store.set(&args[3], &purpose)?;
        }
        Some("reset") => store.reset(&args[3])?,
        Some("forget") => store.forget_tree(&args[3])?,
        Some("protect-drafts") => store.set_draft_protection(&args[3], true)?,
        Some("forget-draft-protection") => store.set_draft_protection(&args[3], false)?,
        _ => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unknown action",
            ))
        }
    }
    Ok(())
}
