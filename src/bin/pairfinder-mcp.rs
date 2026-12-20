//! Experimental opt-in stdio host. See the security limitations in docs/mcp-experimental.md.
#[cfg(unix)]
use pairfinder_core::mcp::{Access, Server, SpringCleaningV1Grant};
#[cfg(unix)]
use rmcp::ServiceExt;
#[cfg(unix)]
use std::{ffi::OsString, sync::Arc};

#[cfg(unix)]
#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args_os().skip(1);
    if args.next() != Some(OsString::from("--root")) {
        return Err(
            "usage: pairfinder-mcp --root PATH [--allow-duplicates] [--allow-spring-cleaning-v1]"
                .into(),
        );
    }
    let root = std::path::PathBuf::from(args.next().ok_or("missing root")?);
    let mut allow_duplicates = false;
    let mut allow_spring_cleaning_v1 = false;
    for flag in args {
        match flag.to_str() {
            Some("--allow-duplicates") if !allow_duplicates => allow_duplicates = true,
            Some("--allow-spring-cleaning-v1") if !allow_spring_cleaning_v1 => {
                allow_spring_cleaning_v1 = true;
            }
            Some("--allow-content") => return Err("content preview is unavailable".into()),
            _ => return Err("unknown argument".into()),
        }
    }
    let access = Arc::new(Access::default());
    if allow_duplicates {
        access.grant_with_duplicates(&root)?;
    } else {
        access.grant(&root, false)?;
    }
    let skill_grant = allow_spring_cleaning_v1
        .then(|| SpringCleaningV1Grant::approve(&root))
        .transpose()?;
    let mut server = Server::new(access.clone());
    if let Some(grant) = &skill_grant {
        server = server.with_spring_cleaning_v1(grant.clone());
    }
    let mut revoke_signal =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::user_defined1())?;
    let service = server.serve(rmcp::transport::stdio()).await?;
    let signal_task = tokio::spawn(async move {
        if revoke_signal.recv().await.is_some() {
            if let Some(grant) = skill_grant {
                grant.revoke();
            }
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
