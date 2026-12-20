//! Experimental opt-in stdio host. See the security limitations in docs/mcp-experimental.md.
#[cfg(unix)]
use pairfinder_core::mcp::{Access, Server};
#[cfg(unix)]
use rmcp::ServiceExt;
#[cfg(unix)]
use std::{ffi::OsString, sync::Arc};

#[cfg(unix)]
#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args_os().skip(1);
    if args.next() != Some(OsString::from("--root")) {
        return Err("usage: pairfinder-mcp --root PATH [--allow-duplicates]".into());
    }
    let root = std::path::PathBuf::from(args.next().ok_or("missing root")?);
    let allow_duplicates = match args.next() {
        None => false,
        Some(flag) if flag == "--allow-duplicates" && args.next().is_none() => true,
        Some(flag) if flag == "--allow-content" => {
            return Err("content preview is unavailable".into())
        }
        Some(_) => return Err("unknown argument".into()),
    };
    let access = Arc::new(Access::default());
    if allow_duplicates {
        access.grant_with_duplicates(&root)?;
    } else {
        access.grant(&root, false)?;
    }
    let mut revoke_signal =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::user_defined1())?;
    let service = Server::new(access.clone())
        .serve(rmcp::transport::stdio())
        .await?;
    let signal_task = tokio::spawn(async move {
        if revoke_signal.recv().await.is_some() {
            let _ = access.revoke(root);
        }
    });
    let result = service.waiting().await;
    signal_task.abort();
    result?;
    Ok(())
}

#[cfg(not(unix))]
fn main() {
    eprintln!("MCP host is not supported on this platform");
    std::process::exit(1);
}
