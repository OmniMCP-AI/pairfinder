use crate::mcp::Access;
use rmcp::{
    handler::server::wrapper::Parameters,
    model::{CallToolResult, ContentBlock, ServerCapabilities, ServerConfig},
    schemars,
    service::RequestContext,
    tool, tool_handler, tool_router, RoleServer, ServerHandler,
};
use serde::Deserialize;
use std::sync::Arc;

#[derive(Deserialize, schemars::JsonSchema)]
pub struct PathRequest {
    path: String,
    limit: usize,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct SearchRequest {
    path: String,
    query: String,
    limit: usize,
}

#[derive(Clone)]
pub struct Server {
    access: Arc<Access>,
}

#[tool_router]
impl Server {
    pub fn new(access: Arc<Access>) -> Self {
        Self { access }
    }

    #[tool(description = "List names in a granted directory, bounded to 1000 entries")]
    async fn list(
        &self,
        Parameters(args): Parameters<PathRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        let access = self.access.clone();
        let result = tokio::task::spawn_blocking(move || {
            access.list_with(args.path, args.limit, || ctx.ct.is_cancelled())
        })
        .await;
        render(
            result
                .map_err(|e| e.to_string())
                .and_then(|r| r.map_err(|e| e.to_string()))
                .and_then(|v| {
                    serde_json::to_string(
                        &serde_json::json!({"entries": v.entries, "truncated": v.truncated}),
                    )
                    .map_err(|e| e.to_string())
                }),
        )
    }

    #[tool(description = "Search names under a granted directory with bounded traversal")]
    async fn search(
        &self,
        Parameters(args): Parameters<SearchRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        let access = self.access.clone();
        let result = tokio::task::spawn_blocking(move || {
            access.search_with(args.path, &args.query, args.limit, || ctx.ct.is_cancelled())
        })
        .await;
        render(
            result
                .map_err(|e| e.to_string())
                .and_then(|r| r.map_err(|e| e.to_string()))
                .and_then(|v| {
                    serde_json::to_string(
                        &serde_json::json!({"entries": v.entries, "truncated": v.truncated}),
                    )
                    .map_err(|e| e.to_string())
                }),
        )
    }

    #[tool(description = "Preview explicitly permitted UTF-8 content, bounded to 65536 bytes")]
    async fn preview(
        &self,
        Parameters(args): Parameters<PathRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        let access = self.access.clone();
        let result = tokio::task::spawn_blocking(move || {
            access.preview_with(args.path, args.limit, || ctx.ct.is_cancelled())
        })
        .await;
        render(
            result
                .map_err(|e| e.to_string())
                .and_then(|r| r.map_err(|e| e.to_string()))
                .and_then(|v| String::from_utf8(v).map_err(|e| e.to_string())),
        )
    }
}

fn render(result: Result<String, String>) -> CallToolResult {
    match result {
        Ok(value) => CallToolResult::success(vec![ContentBlock::text(value)]),
        Err(error) => CallToolResult::error(vec![ContentBlock::text(error)]),
    }
}

#[tool_handler]
impl ServerHandler for Server {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
    }
}
