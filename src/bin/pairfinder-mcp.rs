//! Experimental opt-in stdio host. See the security limitations in docs/mcp-experimental.md.
#[cfg(unix)]
use pairfinder_core::mcp::{Access, Server, SpringCleaningV1Grant};
#[cfg(unix)]
use rmcp::ServiceExt;
#[cfg(unix)]
use std::{ffi::OsString, sync::Arc};

#[cfg(target_os = "macos")]
#[path = "mcp_local_approval/mod.rs"]
mod local_approval;

#[cfg(unix)]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let result = runtime.block_on(run());
    // Tokio's stdio reader can stay blocked while a client holds stdin open.
    // Give cancelled workers time to reap their own child before exiting.
    runtime.shutdown_timeout(std::time::Duration::from_secs(2));
    result
}

#[cfg(unix)]
async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args_os().skip(1);
    if args.next() != Some(OsString::from("--root")) {
        return Err(concat!(
            "usage: pairfinder-mcp --root PATH [--allow-duplicates] [--allow-spring-cleaning-v1]",
            " [--allow-spring-cleaning-move-v1 JOURNAL (macOS)]"
        )
        .into());
    }
    let root = std::path::PathBuf::from(args.next().ok_or("missing root")?);
    let mut allow_duplicates = false;
    let mut allow_spring_cleaning_v1 = false;
    #[cfg(target_os = "macos")]
    let mut move_journal = None;
    while let Some(flag) = args.next() {
        match flag.to_str() {
            Some("--allow-duplicates") if !allow_duplicates => allow_duplicates = true,
            Some("--allow-spring-cleaning-v1") if !allow_spring_cleaning_v1 => {
                allow_spring_cleaning_v1 = true;
            }
            #[cfg(target_os = "macos")]
            Some("--allow-spring-cleaning-move-v1") if move_journal.is_none() => {
                move_journal = Some(std::path::PathBuf::from(
                    args.next().ok_or("missing journal")?,
                ));
            }
            Some("--allow-content") => return Err("content preview is unavailable".into()),
            _ => return Err("unknown argument".into()),
        }
    }
    #[cfg(target_os = "macos")]
    let allow_spring_cleaning_v1 = allow_spring_cleaning_v1 || move_journal.is_some();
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
        #[cfg(target_os = "macos")]
        if let Some(journal) = move_journal {
            server = server.with_spring_cleaning_v1_moves(
                grant.clone(),
                journal,
                local_approval::decide,
            )?;
        }
    }
    use tokio::signal::unix::{signal, SignalKind};
    let mut revoke_signal = signal(SignalKind::user_defined1())?;
    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let revoke_skill = skill_grant.clone();
    let signal_task = tokio::spawn(async move {
        if revoke_signal.recv().await.is_some() {
            if let Some(grant) = revoke_skill {
                grant.revoke();
            }
            let _ = access.revoke(root);
        }
    });
    let serve = async {
        let service = server.serve(rmcp::transport::stdio()).await?;
        service.waiting().await?;
        Ok::<_, Box<dyn std::error::Error>>(())
    };
    let result = tokio::select! {
        result = serve => result,
        _ = terminate.recv() => Ok(()),
        _ = interrupt.recv() => Ok(()),
    };
    if let Some(grant) = skill_grant {
        grant.revoke();
    }
    signal_task.abort();
    result?;
    Ok(())
}

#[cfg(not(unix))]
fn main() {
    eprintln!("MCP host is not supported on this platform");
    std::process::exit(1);
}
