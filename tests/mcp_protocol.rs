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
    assert_eq!(names, ["list", "preview", "search"]);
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
