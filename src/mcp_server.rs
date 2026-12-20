use crate::mcp::{Access, ReadAccess};
use rmcp::{
    handler::server::wrapper::Parameters,
    model::{CallToolResult, ContentBlock, ServerCapabilities, ServerConfig},
    schemars,
    service::RequestContext,
    tool, tool_handler, tool_router, RoleServer, ServerHandler,
};
use serde::{Deserialize, Serialize};
use std::{io, path::Path, sync::Arc};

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

#[derive(Deserialize, schemars::JsonSchema)]
pub struct PreviewRequest {
    path: String,
}

#[derive(Clone)]
pub struct Server {
    access: Reader,
    slots: Arc<tokio::sync::Semaphore>,
}

#[derive(Clone)]
enum Reader {
    Granted(Arc<Access>),
    Trusted(Arc<dyn ReadAccess>),
}

#[tool_router]
impl Server {
    pub fn new(access: Arc<Access>) -> Self {
        Self::with_capacity(access, 4)
    }

    pub fn with_capacity(access: Arc<Access>, capacity: usize) -> Self {
        Self {
            access: Reader::Granted(access),
            slots: Arc::new(tokio::sync::Semaphore::new(capacity.min(4))),
        }
    }

    pub fn with_reader(access: Arc<dyn ReadAccess>, capacity: usize) -> Self {
        Self {
            access: Reader::Trusted(access),
            slots: Arc::new(tokio::sync::Semaphore::new(capacity.min(4))),
        }
    }

    #[tool(description = "List names in a granted directory, bounded to 1000 entries")]
    async fn list(
        &self,
        Parameters(args): Parameters<PathRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        self.read(args.path, ctx, move |reader, path, cancelled| {
            reader.list(path, args.limit, cancelled)
        })
        .await
    }

    #[tool(description = "Search names under a granted directory with bounded traversal")]
    async fn search(
        &self,
        Parameters(args): Parameters<SearchRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        self.read(args.path, ctx, move |reader, path, cancelled| {
            reader.search(path, &args.query, args.limit, cancelled)
        })
        .await
    }

    #[tool(description = "Preview the size of one regular file in a granted root")]
    async fn preview(
        &self,
        Parameters(args): Parameters<PreviewRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        self.read(args.path, ctx, |reader, path, cancelled| {
            let metadata = reader.preview_metadata(path, cancelled)?;
            Ok(serde_json::json!({"kind": "file", "size_bytes": metadata.size_bytes}))
        })
        .await
    }

    async fn read<T: Serialize>(
        &self,
        path: String,
        ctx: RequestContext<RoleServer>,
        operation: impl FnOnce(&dyn ReadAccess, &Path, &dyn Fn() -> bool) -> io::Result<T>
            + Send
            + 'static,
    ) -> CallToolResult {
        let permit = match self.slots.clone().try_acquire_owned() {
            Ok(permit) => permit,
            Err(_) => return render(Err("server busy".into())),
        };
        let access = self.access.clone();
        let cancelled = ctx.ct.clone();
        let result = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let path = Path::new(&path);
            let (reader, grant): (&dyn ReadAccess, _) = match &access {
                Reader::Granted(access) => (
                    access.as_ref(),
                    Some(access.response_grant(path).map_err(|e| e.to_string())?),
                ),
                Reader::Trusted(reader) => (reader.as_ref(), None),
            };
            let result =
                operation(reader, path, &|| cancelled.is_cancelled()).map_err(|e| e.to_string())?;
            let payload = serde_json::to_string(&result).map_err(|e| e.to_string())?;
            Ok::<_, String>((grant, payload))
        })
        .await;
        render(
            result
                .map_err(|e| e.to_string())
                .and_then(|r| r)
                .and_then(|(grant, payload)| {
                    if ctx.ct.is_cancelled() {
                        return Err("cancelled".into());
                    }
                    if let Some(grant) = grant {
                        grant.check_active().map_err(|e| e.to_string())?;
                    }
                    Ok(payload)
                }),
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
