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
async fn client_sees_only_read_only_tools() {
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move {
        Server::new(Arc::new(Access::default()))
            .serve(server_io)
            .await
            .unwrap()
    });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let tools = client.list_all_tools().await.unwrap();
    let names: Vec<_> = tools.iter().map(|tool| tool.name.as_ref()).collect();
    assert_eq!(
        names,
        ["disk_usage", "find_duplicates", "list", "preview", "search"]
    );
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
