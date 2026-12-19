use pairfinder_core::mcp::{Access, Server};
use rmcp::ServiceExt;
use rmcp::model::CallToolRequestParams;
use std::sync::Arc;

#[tokio::test]
async fn client_sees_only_read_only_tools() {
    let (server_io, client_io) = tokio::io::duplex(8192);
    let server = tokio::spawn(async move { Server::new(Arc::new(Access::default())).serve(server_io).await.unwrap() });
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
    let server = tokio::spawn(async move { Server::new(server_access).serve(server_io).await.unwrap() });
    let client = ().serve(client_io).await.unwrap();
    let running = server.await.unwrap();
    let root = tree.path().to_str().unwrap();
    let file = tree.path().join("note.txt").to_str().unwrap().to_owned();
    let call = |name: &'static str, value: serde_json::Value| CallToolRequestParams::new(name).with_arguments(value.as_object().unwrap().clone());
    let list = client.call_tool(call("list", serde_json::json!({"path":root,"limit":1}))).await.unwrap();
    assert!(list.content[0].as_text().unwrap().text.contains("note.txt"));
    let search = client.call_tool(call("search", serde_json::json!({"path":root,"query":"note","limit":2}))).await.unwrap();
    assert!(search.content[0].as_text().unwrap().text.contains("note.txt"));
    let preview = client.call_tool(call("preview", serde_json::json!({"path":file,"limit":5}))).await.unwrap();
    assert_eq!(preview.content[0].as_text().unwrap().text, "hello");
    access.revoke(tree.path()).unwrap();
    let denied = client.call_tool(call("preview", serde_json::json!({"path":file,"limit":5}))).await.unwrap();
    assert_eq!(denied.is_error, Some(true));
    client.cancel().await.unwrap();
    running.cancel().await.unwrap();
}
