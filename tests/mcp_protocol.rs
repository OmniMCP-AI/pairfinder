#![cfg(unix)]
use pairfinder_core::mcp::{Access, Server};
use rmcp::model::CallToolRequestParams;
use rmcp::ServiceExt;
use std::sync::Arc;

#[tokio::test]
async fn cancellation_reaches_an_in_flight_reader() {
    use pairfinder_core::mcp::{ListResult, ReadAccess, SearchResult};
    use rmcp::{model::CallToolRequest, service::PeerRequestOptions};
    use std::{
        io,
        path::Path,
        sync::Mutex,
        time::{Duration, Instant},
    };
    struct WaitingReader {
        entered: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
        cancelled: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
    }
    impl ReadAccess for WaitingReader {
        fn list(&self, _: &Path, _: usize, cancelled: &dyn Fn() -> bool) -> io::Result<ListResult> {
            self.entered
                .lock()
                .unwrap()
                .take()
                .unwrap()
                .send(())
                .unwrap();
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
        fn preview(&self, _: &Path, _: usize, _: &dyn Fn() -> bool) -> io::Result<Vec<u8>> {
            Err(io::ErrorKind::Unsupported.into())
        }
    }
    let (entered_tx, entered_rx) = tokio::sync::oneshot::channel();
    let (cancelled_tx, cancelled_rx) = tokio::sync::oneshot::channel();
    let tree = tempfile::tempdir().unwrap();
    let reader = Arc::new(WaitingReader {
        entered: Mutex::new(Some(entered_tx)),
        cancelled: Mutex::new(Some(cancelled_tx)),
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
    let request = CallToolRequest::new(
        CallToolRequestParams::new("list").with_arguments(args.as_object().unwrap().clone()),
    );
    let handle = client
        .send_cancellable_request(request.into(), PeerRequestOptions::no_options())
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
async fn client_can_read_only_granted_content_and_revocation_takes_effect() {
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
    let file = tree.path().join("note.txt").to_str().unwrap().to_owned();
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
    let preview = client
        .call_tool(call("preview", serde_json::json!({"path":file,"limit":5})))
        .await
        .unwrap();
    assert_eq!(preview.content[0].as_text().unwrap().text, "hello");
    access.revoke(tree.path()).unwrap();
    let denied = client
        .call_tool(call("preview", serde_json::json!({"path":file,"limit":5})))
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
async fn preview_stops_before_an_incomplete_utf8_character() {
    let tree = tempfile::tempdir().unwrap();
    let file = tree.path().join("unicode.txt");
    std::fs::write(&file, "a€b").unwrap();
    let access = Arc::new(Access::default());
    access.grant(tree.path(), true).unwrap();
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move { Server::new(access).serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let args = serde_json::json!({"path": file.to_str().unwrap(), "limit": 3});
    let result = client
        .call_tool(
            CallToolRequestParams::new("preview").with_arguments(args.as_object().unwrap().clone()),
        )
        .await
        .unwrap();
    assert_ne!(result.is_error, Some(true));
    assert_eq!(result.content[0].as_text().unwrap().text, "a");
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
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
