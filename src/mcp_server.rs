use crate::mcp::{Access, ReadAccess};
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
    access: Arc<dyn ReadAccess>,
    slots: Arc<tokio::sync::Semaphore>,
}

#[tool_router]
impl Server {
    pub fn new(access: Arc<Access>) -> Self {
        Self::with_capacity(access, 4)
    }

    pub fn with_capacity(access: Arc<Access>, capacity: usize) -> Self {
        Self::with_reader(access, capacity)
    }

    pub fn with_reader(access: Arc<dyn ReadAccess>, capacity: usize) -> Self {
        Self {
            access,
            slots: Arc::new(tokio::sync::Semaphore::new(capacity.min(4))),
        }
    }

    #[tool(description = "List names in a granted directory, bounded to 1000 entries")]
    async fn list(
        &self,
        Parameters(args): Parameters<PathRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        let permit = match self.slots.clone().try_acquire_owned() {
            Ok(permit) => permit,
            Err(_) => return render(Err("server busy".into())),
        };
        let access = self.access.clone();
        let result = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            access.list(args.path.as_ref(), args.limit, &|| ctx.ct.is_cancelled())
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
        let permit = match self.slots.clone().try_acquire_owned() {
            Ok(permit) => permit,
            Err(_) => return render(Err("server busy".into())),
        };
        let access = self.access.clone();
        let result = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            access.search(args.path.as_ref(), &args.query, args.limit, &|| {
                ctx.ct.is_cancelled()
            })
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
        let permit = match self.slots.clone().try_acquire_owned() {
            Ok(permit) => permit,
            Err(_) => return render(Err("server busy".into())),
        };
        let access = self.access.clone();
        let limit = args.limit.min(65536);
        let result = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            access.preview(args.path.as_ref(), args.limit, &|| ctx.ct.is_cancelled())
        })
        .await;
        render(
            result
                .map_err(|e| e.to_string())
                .and_then(|r| r.map_err(|e| e.to_string()))
                .and_then(|v| decode_preview(v, limit)),
        )
    }
}

fn decode_preview(bytes: Vec<u8>, limit: usize) -> Result<String, String> {
    match String::from_utf8(bytes) {
        Ok(text) => Ok(text),
        Err(error)
            if error.utf8_error().error_len().is_none() && error.as_bytes().len() == limit =>
        {
            let end = error.utf8_error().valid_up_to();
            Ok(String::from_utf8(error.into_bytes()[..end].to_vec()).expect("UTF-8 prefix"))
        }
        Err(error) => Err(error.to_string()),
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
