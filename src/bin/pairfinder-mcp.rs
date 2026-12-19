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
        return Err("usage: pairfinder-mcp --root PATH [--allow-content]".into());
    }
    let root = args.next().ok_or("missing root")?;
    let content = match args.next() {
        None => false,
        Some(flag) if flag == "--allow-content" => true,
        Some(_) => return Err("unknown argument".into()),
    };
    if args.next().is_some() {
        return Err("too many arguments".into());
    }
    let access = Arc::new(Access::default());
    access.grant(root, content)?;
    Server::new(access)
        .serve(rmcp::transport::stdio())
        .await?
        .waiting()
        .await?;
    Ok(())
}

#[cfg(not(unix))]
fn main() {
    eprintln!("MCP host is not supported on this platform");
    std::process::exit(1);
}
