#![cfg(all(unix, feature = "experimental-mcp"))]
use pairfinder_core::mcp::{Access, Server};
use rmcp::model::CallToolRequestParams;
use rmcp::ServiceExt;
use std::sync::Arc;

#[tokio::test]
async fn cancellation_reaches_an_in_flight_reader() {
    use pairfinder_core::mcp::{ListResult, PreviewMetadata, ReadAccess, SearchResult};
    use rmcp::{model::CallToolRequest, service::PeerRequestOptions};
    use std::{
        io,
        path::Path,
        sync::{mpsc, Mutex},
        time::{Duration, Instant},
    };
    struct WaitingReader {
        entered: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
        cancelled: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
        release: Mutex<Option<mpsc::Receiver<()>>>,
    }
    impl ReadAccess for WaitingReader {
        fn list(&self, _: &Path, _: usize, cancelled: &dyn Fn() -> bool) -> io::Result<ListResult> {
            let Some(entered) = self.entered.lock().unwrap().take() else {
                return Ok(ListResult {
                    entries: Vec::new(),
                    truncated: false,
                });
            };
            entered.send(()).unwrap();
            let deadline = Instant::now() + Duration::from_secs(5);
            while !cancelled() && Instant::now() < deadline {
                std::thread::park_timeout(Duration::from_millis(1));
            }
            if cancelled() {
                self.cancelled
                    .lock()
                    .unwrap()
                    .take()
                    .unwrap()
                    .send(())
                    .unwrap();
                let _ = self
                    .release
                    .lock()
                    .unwrap()
                    .take()
                    .unwrap()
                    .recv_timeout(Duration::from_secs(5));
                Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"))
            } else {
                Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "cancellation not received",
                ))
            }
        }
        fn search(
            &self,
            _: &Path,
            _: &str,
            _: usize,
            _: &dyn Fn() -> bool,
        ) -> io::Result<SearchResult> {
            Err(io::ErrorKind::Unsupported.into())
        }
        fn preview_metadata(&self, _: &Path, _: &dyn Fn() -> bool) -> io::Result<PreviewMetadata> {
            Err(io::ErrorKind::Unsupported.into())
        }
    }
    let (entered_tx, entered_rx) = tokio::sync::oneshot::channel();
    let (cancelled_tx, cancelled_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = mpsc::channel();
    let tree = tempfile::tempdir().unwrap();
    let reader = Arc::new(WaitingReader {
        entered: Mutex::new(Some(entered_tx)),
        cancelled: Mutex::new(Some(cancelled_tx)),
        release: Mutex::new(Some(release_rx)),
    });
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move {
        Server::with_reader(reader, 1)
            .serve(server_io)
            .await
            .unwrap()
    });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let tools = client.list_all_tools().await.unwrap();
    let names: Vec<_> = tools.iter().map(|tool| tool.name.as_ref()).collect();
    assert_eq!(names, ["list", "preview", "search"]);
    let args = serde_json::json!({"path": tree.path(), "limit": 1});
    let list =
        || CallToolRequestParams::new("list").with_arguments(args.as_object().unwrap().clone());
    let handle = client
        .send_cancellable_request(
            CallToolRequest::new(list()).into(),
            PeerRequestOptions::no_options(),
        )
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), entered_rx)
        .await
        .unwrap()
        .unwrap();
    handle
        .cancel(Some("test cancellation".into()))
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), cancelled_rx)
        .await
        .unwrap()
        .unwrap();
    let busy = client.call_tool(list()).await.unwrap();
    assert_eq!(busy.is_error, Some(true));
    assert!(busy.content[0].as_text().unwrap().text.contains("busy"));
    release_tx.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let result = client.call_tool(list()).await.unwrap();
            if result.is_error != Some(true) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

#[tokio::test]
async fn client_sees_only_tools_for_current_grants() {
    let metadata = tempfile::tempdir().unwrap();
    let duplicates = tempfile::tempdir().unwrap();
    let access = Arc::new(Access::default());
    let server_access = access.clone();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server =
        tokio::spawn(async move { Server::new(server_access).serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let names = || async {
        client
            .list_all_tools()
            .await
            .unwrap()
            .into_iter()
            .map(|tool| tool.name.into_owned())
            .collect::<Vec<_>>()
    };

    assert!(names().await.is_empty());
    access.grant(metadata.path(), false).unwrap();
    assert_eq!(names().await, ["disk_usage", "list", "preview", "search"]);
    access.grant_with_duplicates(duplicates.path()).unwrap();
    assert_eq!(
        names().await,
        ["disk_usage", "find_duplicates", "list", "preview", "search"]
    );
    access.revoke(duplicates.path()).unwrap();
    assert_eq!(names().await, ["disk_usage", "list", "preview", "search"]);
    access.revoke_all();
    assert!(names().await.is_empty());

    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

#[tokio::test]
async fn client_can_read_granted_metadata_and_revocation_takes_effect() {
    let tree = tempfile::tempdir().unwrap();
    std::fs::write(tree.path().join("note.txt"), "hello world").unwrap();
    let access = Arc::new(Access::default());
    access.grant(tree.path(), true).unwrap();
    let server_access = access.clone();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server =
        tokio::spawn(async move { Server::new(server_access).serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let root = tree.path().to_str().unwrap();
    let call = |name: &'static str, value: serde_json::Value| {
        CallToolRequestParams::new(name).with_arguments(value.as_object().unwrap().clone())
    };
    let list = client
        .call_tool(call("list", serde_json::json!({"path":root,"limit":1})))
        .await
        .unwrap();
    assert!(list.content[0].as_text().unwrap().text.contains("note.txt"));
    let search = client
        .call_tool(call(
            "search",
            serde_json::json!({"path":root,"query":"note","limit":2}),
        ))
        .await
        .unwrap();
    assert!(search.content[0]
        .as_text()
        .unwrap()
        .text
        .contains("note.txt"));
    let preview_args = serde_json::json!({"path": tree.path().join("note.txt")});
    let preview = client
        .call_tool(call("preview", preview_args.clone()))
        .await
        .unwrap();
    let body: serde_json::Value =
        serde_json::from_str(&preview.content[0].as_text().unwrap().text).unwrap();
    assert_eq!(body, serde_json::json!({"kind": "file", "size_bytes": 11}));
    access.revoke(tree.path()).unwrap();
    let denied = client
        .call_tool(call("preview", preview_args))
        .await
        .unwrap();
    assert_eq!(denied.is_error, Some(true));
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

#[tokio::test]
async fn client_can_see_when_a_list_is_truncated() {
    let tree = tempfile::tempdir().unwrap();
    std::fs::write(tree.path().join("one"), "1").unwrap();
    std::fs::write(tree.path().join("two"), "2").unwrap();
    let access = Arc::new(Access::default());
    access.grant(tree.path(), false).unwrap();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move { Server::new(access).serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let args = serde_json::json!({"path": tree.path().to_str().unwrap(), "limit": 1});
    let result = client
        .call_tool(
            CallToolRequestParams::new("list").with_arguments(args.as_object().unwrap().clone()),
        )
        .await
        .unwrap();
    let body: serde_json::Value =
        serde_json::from_str(&result.content[0].as_text().unwrap().text).unwrap();
    assert_eq!(body["entries"].as_array().unwrap().len(), 1);
    assert_eq!(body["truncated"], true);
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

#[tokio::test]
async fn revoking_a_retargeted_alias_twice_preserves_the_other_grant() {
    use std::{fs, os::unix::fs::symlink};
    let parent = tempfile::tempdir().unwrap();
    let first = parent.path().join("first");
    let second = parent.path().join("second");
    let alias = parent.path().join("alias");
    fs::create_dir(&first).unwrap();
    fs::create_dir(&second).unwrap();
    fs::write(second.join("note"), "hello").unwrap();
    symlink(&first, &alias).unwrap();
    let access = Arc::new(Access::default());
    access.grant(&alias, false).unwrap();
    access.grant(&second, false).unwrap();
    let server_access = access.clone();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server =
        tokio::spawn(async move { Server::new(server_access).serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    fs::remove_file(&alias).unwrap();
    symlink(&second, &alias).unwrap();
    access.revoke(&alias).unwrap();
    access.revoke(&alias).unwrap();
    let args = serde_json::json!({"path": second.join("note")});
    let result = client
        .call_tool(
            CallToolRequestParams::new("preview").with_arguments(args.as_object().unwrap().clone()),
        )
        .await
        .unwrap();
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
    assert_ne!(result.is_error, Some(true));
    let body: serde_json::Value =
        serde_json::from_str(&result.content[0].as_text().unwrap().text).unwrap();
    assert_eq!(body, serde_json::json!({"kind": "file", "size_bytes": 5}));
}

#[tokio::test]
async fn client_receives_busy_when_worker_capacity_is_exhausted() {
    let tree = tempfile::tempdir().unwrap();
    let access = Arc::new(Access::default());
    access.grant(tree.path(), false).unwrap();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move {
        Server::with_capacity(access, 0)
            .serve(server_io)
            .await
            .unwrap()
    });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let args = serde_json::json!({"path": tree.path().to_str().unwrap(), "limit": 1});
    let result = client
        .call_tool(
            CallToolRequestParams::new("list").with_arguments(args.as_object().unwrap().clone()),
        )
        .await
        .unwrap();
    assert_eq!(result.is_error, Some(true));
    assert!(result.content[0].as_text().unwrap().text.contains("busy"));
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

fn scan_request(name: &'static str, path: &std::path::Path, limit: usize) -> CallToolRequestParams {
    let args = serde_json::json!({"path": path, "limit": limit});
    CallToolRequestParams::new(name).with_arguments(args.as_object().unwrap().clone())
}

#[tokio::test]
async fn disk_tools_reject_ungranted_missing_linked_and_revoked_directories() {
    let tree = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    std::fs::write(outside.path().join("outside.txt"), "ungranted").unwrap();
    let link = tree.path().join("link");
    std::os::unix::fs::symlink(outside.path(), &link).unwrap();
    let access = Arc::new(Access::default());
    access.grant_with_duplicates(tree.path()).unwrap();
    let host = Server::new(access.clone());
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move { host.serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();

    for tool in ["disk_usage", "find_duplicates"] {
        for path in [outside.path(), &link, &tree.path().join("missing")] {
            let result = client
                .call_tool(scan_request(tool, path, 10))
                .await
                .unwrap();
            assert_eq!(result.is_error, Some(true));
            assert_eq!(
                result.content[0].as_text().unwrap().text,
                "path unavailable or outside granted roots",
            );
        }
        let result = client
            .call_tool(scan_request(tool, tree.path(), 10))
            .await
            .unwrap();
        assert_ne!(result.is_error, Some(true));
        assert!(!result.content[0]
            .as_text()
            .unwrap()
            .text
            .contains("outside"));
    }

    access.revoke(tree.path()).unwrap();
    for tool in ["disk_usage", "find_duplicates"] {
        let result = client
            .call_tool(scan_request(tool, tree.path(), 10))
            .await
            .unwrap();
        assert_eq!(result.is_error, Some(true));
    }

    access.grant(tree.path(), true).unwrap();
    let result = client
        .call_tool(scan_request("find_duplicates", tree.path(), 10))
        .await
        .unwrap();
    assert_eq!(result.is_error, Some(true));
    assert!(result.content[0]
        .as_text()
        .unwrap()
        .text
        .contains("not enabled"));
    let result = client
        .call_tool(scan_request("disk_usage", tree.path(), 10))
        .await
        .unwrap();
    assert_ne!(result.is_error, Some(true));

    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

#[tokio::test]
async fn disk_tools_report_partial_scans_and_bound_details_with_totals() {
    let tree = tempfile::tempdir().unwrap();
    for index in 0..101 {
        std::fs::write(tree.path().join(format!("copy-{index}")), "duplicate").unwrap();
    }
    let mut nested = tree.path().to_path_buf();
    for _ in 0..65 {
        nested.push("child");
    }
    std::fs::create_dir_all(&nested).unwrap();
    std::fs::write(nested.join("too_deep"), "another file").unwrap();
    let access = Arc::new(Access::default());
    access.grant_with_duplicates(tree.path()).unwrap();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move { Server::new(access).serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();

    let disk = client
        .call_tool(scan_request("disk_usage", tree.path(), 1_000))
        .await
        .unwrap();
    let body: serde_json::Value =
        serde_json::from_str(&disk.content[0].as_text().unwrap().text).unwrap();
    assert_eq!(body["status"], "partial");
    assert_eq!(body["truncated"], true);
    assert_eq!(body["entries"].as_array().unwrap().len(), 100);
    assert_eq!(body["totals"]["logical_bytes"], 909);
    assert_eq!(body["totals"]["gaps"], 1);

    let duplicates = client
        .call_tool(scan_request("find_duplicates", tree.path(), 1))
        .await
        .unwrap();
    let body: serde_json::Value =
        serde_json::from_str(&duplicates.content[0].as_text().unwrap().text).unwrap();
    assert_eq!(body["complete"], false);
    assert_eq!(body["truncated"], true);
    assert_eq!(body["skipped"]["depth_limit"], 1);
    assert_eq!(body["group_count"], 1);
    assert_eq!(body["groups"][0]["file_count"], 101);
    assert_eq!(body["groups"][0]["paths"].as_array().unwrap().len(), 8);
    assert_eq!(body["verified_bytes"], 900);

    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

#[tokio::test]
async fn client_can_cancel_running_disk_tools_and_the_reviewed_skill() {
    use pairfinder_core::mcp::SpringCleaningV1Grant;
    use rmcp::{
        model::{CallToolRequest, CancelledNotification, CancelledNotificationParam},
        service::PeerRequestOptions,
        ServiceError,
    };
    use std::time::Duration;

    let tree = tempfile::tempdir().unwrap();
    for index in 0..2_048 {
        std::fs::create_dir(tree.path().join(index.to_string())).unwrap();
    }
    let access = Arc::new(Access::default());
    access.grant_with_duplicates(tree.path()).unwrap();
    let grant = SpringCleaningV1Grant::approve(tree.path()).unwrap();
    let server_grant = grant.clone();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move {
        Server::with_capacity(access, 1)
            .with_spring_cleaning_v1(server_grant)
            .serve(server_io)
            .await
            .unwrap()
    });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let probe = || scan_request("list", tree.path(), 0);

    let recipe = || CallToolRequestParams::new("spring_cleaning_review_v1");
    for args in [
        scan_request("disk_usage", tree.path(), 0),
        scan_request("find_duplicates", tree.path(), 0),
        recipe(),
    ] {
        let request = CallToolRequest::new(args);
        let handle = client
            .send_cancellable_request(request.into(), PeerRequestOptions::no_options())
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let result = client.call_tool(probe()).await.unwrap();
                if result.content[0].as_text().unwrap().text == "server busy" {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("scan should be running");

        let cancel = CancelledNotification::new(CancelledNotificationParam::new(
            Some(handle.id.clone()),
            Some("test cancellation".into()),
        ));
        client.send_notification(cancel.into()).await.unwrap();
        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(5), handle.await_response())
                .await
                .expect("cancellation should reach the client"),
            Err(ServiceError::Cancelled { .. }),
        ));

        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let result = client.call_tool(probe()).await.unwrap();
                if result.is_error != Some(true) {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("cancelled scan should release its slot");
    }

    grant.revoke();
    assert!(client.call_tool(recipe()).await.is_err());
    assert_ne!(
        client.call_tool(probe()).await.unwrap().is_error,
        Some(true)
    );
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn saved_skill_move_needs_local_approval_and_can_be_undone_from_history() {
    check_saved_skill_move(false).await;
    check_saved_skill_move(true).await;
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
async fn check_saved_skill_move(portable_customer_skill: bool) {
    use pairfinder_core::{cleaning_plan, mcp::SpringCleaningV1Grant};
    use std::sync::{atomic::AtomicBool, atomic::Ordering, Mutex};

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().canonicalize().unwrap().join("work");
    let journal = fixture.path().canonicalize().unwrap().join("journal");
    std::fs::create_dir(&root).unwrap();
    let source = root.join("Example draft.docx");
    let (destination_parts, creates) = if portable_customer_skill {
        (
            ["Example", "Drafts", "Example draft.docx"],
            serde_json::json!([["Example"], ["Example", "Drafts"]]),
        )
    } else {
        (
            ["Drafts", "Example", "Example draft.docx"],
            serde_json::json!([["Drafts"], ["Drafts", "Example"]]),
        )
    };
    let destination = root.join(destination_parts.iter().collect::<std::path::PathBuf>());
    let new_folder = root.join(destination_parts[0]);
    std::fs::write(&source, b"private draft").unwrap();
    std::fs::write(root.join("Example signed.pdf"), b"signed agreement").unwrap();
    let access = Arc::new(Access::default());
    access.grant(&root, false).unwrap();
    let grant = if portable_customer_skill {
        let document = fixture.path().join("SKILL.md");
        std::fs::write(
            &document,
            include_bytes!("fixtures/spring-cleaning-skill/customer/SKILL.md"),
        )
        .unwrap();
        let grant = SpringCleaningV1Grant::approve_export(
            &root,
            &document,
            "customer-draft-review",
            "customer",
        )
        .unwrap();
        std::fs::write(
            &document,
            include_bytes!("fixtures/spring-cleaning-skill/together/SKILL.md"),
        )
        .unwrap();
        grant
    } else {
        SpringCleaningV1Grant::approve(&root).unwrap()
    };
    let approve = Arc::new(AtomicBool::new(false));
    let change_source = Arc::new(AtomicBool::new(false));
    let decisions = Arc::new(Mutex::new(Vec::new()));
    let local_approve = approve.clone();
    let local_change = change_source.clone();
    let local_decisions = decisions.clone();
    let local_source = source.clone();
    let server = Server::new(access)
        .with_spring_cleaning_v1_moves(grant, journal.clone(), move |review, _cancelled| {
            local_decisions
                .lock()
                .unwrap()
                .push(serde_json::to_value(review).unwrap());
            if local_change.swap(false, Ordering::AcqRel) {
                std::fs::write(&local_source, b"edited after review")?;
            }
            Ok(local_approve.load(Ordering::Acquire))
        })
        .unwrap();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let running = tokio::spawn(async move { server.serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = running.await.unwrap();
    let name = "spring_cleaning_propose_move_v1";
    let tools = client.list_all_tools().await.unwrap();
    assert!(tools.iter().any(|tool| tool.name == name));
    assert!(!tools.iter().any(|tool| tool.name.contains("approve")));
    let request = |arguments: serde_json::Value| {
        CallToolRequestParams::new(name).with_arguments(arguments.as_object().unwrap().clone())
    };
    for arguments in [
        serde_json::json!({"source": ["Example draft.docx"], "approved": true}),
        serde_json::json!({"source": ["Example draft.docx"], "destination": ["changed.docx"]}),
        serde_json::json!({"source": ["Example signed.pdf"]}),
    ] {
        let rejected = client.call_tool(request(arguments)).await.unwrap();
        assert_eq!(rejected.is_error, Some(true));
    }
    assert!(decisions.lock().unwrap().is_empty());

    let refused = client
        .call_tool(request(
            serde_json::json!({"source": ["Example draft.docx"]}),
        ))
        .await
        .unwrap();
    assert_eq!(refused.is_error, Some(true));
    assert!(source.exists());
    assert!(!new_folder.exists());
    assert!(!journal.exists());
    assert_eq!(
        *decisions.lock().unwrap(),
        [serde_json::json!({
            "root": root,
            "source": ["Example draft.docx"],
            "destination": destination_parts,
            "creates": creates,
        })],
    );

    approve.store(true, Ordering::Release);
    change_source.store(true, Ordering::Release);
    let stale = client
        .call_tool(request(
            serde_json::json!({"source": ["Example draft.docx"]}),
        ))
        .await
        .unwrap();
    assert_eq!(stale.is_error, Some(true));
    assert_eq!(std::fs::read(&source).unwrap(), b"edited after review");
    assert!(!new_folder.exists());
    assert!(!journal.exists());

    let applied = client
        .call_tool(request(
            serde_json::json!({"source": ["Example draft.docx"]}),
        ))
        .await
        .unwrap();
    assert_ne!(applied.is_error, Some(true), "{applied:?}");
    let applied: serde_json::Value =
        serde_json::from_str(&applied.content[0].as_text().unwrap().text).unwrap();
    assert_eq!(applied["status"], "completed");
    assert!(!source.exists());
    assert_eq!(std::fs::read(&destination).unwrap(), b"edited after review");
    assert_eq!(
        std::fs::read(root.join("Example signed.pdf")).unwrap(),
        b"signed agreement"
    );

    let history = cleaning_plan::history(&journal).unwrap();
    let [batch] = history.as_slice() else {
        panic!("expected one batch")
    };
    assert_eq!(applied["batch_id"], batch.id);
    cleaning_plan::undo(&journal, &batch.id).unwrap();
    assert_eq!(std::fs::read(&source).unwrap(), b"edited after review");
    assert!(!new_folder.exists());
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn a_pending_local_move_approval_stops_on_client_cancellation_or_grant_revocation() {
    use pairfinder_core::mcp::SpringCleaningV1Grant;
    use rmcp::{model::CallToolRequest, service::PeerRequestOptions};
    use std::{
        sync::Mutex,
        time::{Duration, Instant},
    };

    for revoke in [false, true] {
        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path().canonicalize().unwrap().join("work");
        let journal = fixture.path().canonicalize().unwrap().join("journal");
        std::fs::create_dir(&root).unwrap();
        std::fs::write(root.join("Example draft.docx"), b"draft").unwrap();
        std::fs::write(root.join("Example signed.pdf"), b"signed").unwrap();
        let access = Arc::new(Access::default());
        access.grant(&root, false).unwrap();
        let grant = SpringCleaningV1Grant::approve(&root).unwrap();
        let (entered, waiting) = tokio::sync::oneshot::channel();
        let (stopped, observed) = tokio::sync::oneshot::channel();
        let channels = Mutex::new(Some((entered, stopped)));
        let server = Server::with_capacity(access, 1)
            .with_spring_cleaning_v1_moves(grant.clone(), journal.clone(), move |_, cancelled| {
                let (entered, stopped) = channels.lock().unwrap().take().unwrap();
                let _ = entered.send(());
                let deadline = Instant::now() + Duration::from_secs(5);
                while !cancelled() && Instant::now() < deadline {
                    std::thread::sleep(Duration::from_millis(5));
                }
                let _ = stopped.send(cancelled());
                // A late approval must still pass the grant and request checks.
                Ok(true)
            })
            .unwrap();
        let (server_io, client_io) = tokio::io::duplex(8192);
        let running = tokio::spawn(async move { server.serve(server_io).await.unwrap() });
        let client = ().serve(client_io).await.unwrap();
        let running = running.await.unwrap();
        let name = "spring_cleaning_propose_move_v1";
        let request = || {
            CallToolRequestParams::new(name).with_arguments(
                serde_json::json!({"source": ["Example draft.docx"]})
                    .as_object()
                    .unwrap()
                    .clone(),
            )
        };
        let pending = client
            .send_cancellable_request(
                CallToolRequest::new(request()).into(),
                PeerRequestOptions::no_options(),
            )
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(5), waiting)
            .await
            .unwrap()
            .unwrap();
        if revoke {
            grant.revoke();
            let list = client.list_all_tools().await.unwrap();
            assert!(!list
                .iter()
                .any(|tool| tool.name.starts_with("spring_cleaning_")));
            assert!(client.call_tool(request()).await.is_err());
            assert!(pending.await_response().await.is_ok());
        } else {
            pending
                .cancel(Some("no longer needed".into()))
                .await
                .unwrap();
        }
        assert!(tokio::time::timeout(Duration::from_secs(5), observed)
            .await
            .unwrap()
            .unwrap());
        // A successful read through the sole worker slot establishes that
        // the stopped move released it before we inspect the fixture.
        tokio::time::timeout(Duration::from_secs(5), async {
            while client
                .call_tool(scan_request("list", &root, 1))
                .await
                .unwrap()
                .is_error
                == Some(true)
            {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert!(root.join("Example draft.docx").exists());
        assert!(!root.join("Drafts").exists());
        assert!(!journal.exists());
        client.cancel().await.unwrap();
        running.cancel().await.unwrap();
    }
}
