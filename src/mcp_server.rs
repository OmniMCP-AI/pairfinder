use crate::mcp::{
    Access, AuthorizedRead, ListResult, PreviewMetadata, ReadAccess, SearchResult,
    SpringCleaningV1Grant,
};
use rmcp::{
    handler::server::{router::tool::ToolRouter, wrapper::Parameters},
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

#[derive(Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
struct SpringCleaningRequest {}

#[derive(Clone)]
pub struct Server {
    access: Reader,
    spring_cleaning_v1: Option<SpringCleaningV1Grant>,
    slots: Arc<tokio::sync::Semaphore>,
}

#[derive(Clone)]
enum Reader {
    Granted(Arc<Access>),
    Trusted(Arc<dyn ReadAccess>),
}

enum ReadTarget {
    Path(String),
    SpringCleaningV1(SpringCleaningV1Grant),
}

enum ReadRequest<'a> {
    Granted(AuthorizedRead),
    Trusted(&'a dyn ReadAccess, &'a Path),
}

impl ReadRequest<'_> {
    fn list(&self, limit: usize, cancelled: &dyn Fn() -> bool) -> io::Result<ListResult> {
        match self {
            Self::Granted(grant) => grant.list(limit, cancelled),
            Self::Trusted(reader, path) => reader.list(path, limit, cancelled),
        }
    }

    fn search(
        &self,
        query: &str,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<SearchResult> {
        match self {
            Self::Granted(grant) => grant.search(query, limit, cancelled),
            Self::Trusted(reader, path) => reader.search(path, query, limit, cancelled),
        }
    }

    fn preview_metadata(&self, cancelled: &dyn Fn() -> bool) -> io::Result<PreviewMetadata> {
        match self {
            Self::Granted(grant) => grant.preview_metadata(cancelled),
            Self::Trusted(reader, path) => reader.preview_metadata(path, cancelled),
        }
    }
}

#[tool_router]
impl Server {
    pub fn new(access: Arc<Access>) -> Self {
        Self::with_capacity(access, 4)
    }

    pub fn with_capacity(access: Arc<Access>, capacity: usize) -> Self {
        Self {
            access: Reader::Granted(access),
            spring_cleaning_v1: None,
            slots: Arc::new(tokio::sync::Semaphore::new(capacity.min(4))),
        }
    }

    pub fn with_reader(access: Arc<dyn ReadAccess>, capacity: usize) -> Self {
        Self {
            access: Reader::Trusted(access),
            spring_cleaning_v1: None,
            slots: Arc::new(tokio::sync::Semaphore::new(capacity.min(4))),
        }
    }

    /// Enable the reviewed skill on the server instance for the approved connection.
    pub fn with_spring_cleaning_v1(mut self, grant: SpringCleaningV1Grant) -> Self {
        self.spring_cleaning_v1 = Some(grant);
        self
    }

    fn available_tools(&self) -> ToolRouter<Self> {
        let mut router = Self::tool_router();
        if matches!(self.access, Reader::Trusted(_)) {
            router.remove_route("disk_usage");
            router.remove_route("find_duplicates");
        }
        if !self
            .spring_cleaning_v1
            .as_ref()
            .is_some_and(SpringCleaningV1Grant::is_active)
        {
            router.remove_route("spring_cleaning_review_v1");
        }
        router
    }

    #[tool(description = "List names in a granted directory, bounded to 1000 entries")]
    async fn list(
        &self,
        Parameters(args): Parameters<PathRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        self.read(
            ReadTarget::Path(args.path),
            ctx,
            move |request, cancelled| request.list(args.limit, cancelled),
        )
        .await
    }

    #[tool(description = "Search names under a granted directory with bounded traversal")]
    async fn search(
        &self,
        Parameters(args): Parameters<SearchRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        self.read(
            ReadTarget::Path(args.path),
            ctx,
            move |request, cancelled| request.search(&args.query, args.limit, cancelled),
        )
        .await
    }

    #[tool(description = "Preview the size of one regular file in a granted root")]
    async fn preview(
        &self,
        Parameters(args): Parameters<PreviewRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        self.read(ReadTarget::Path(args.path), ctx, |request, cancelled| {
            let metadata = request.preview_metadata(cancelled)?;
            Ok(serde_json::json!({"kind": "file", "size_bytes": metadata.size_bytes}))
        })
        .await
    }

    #[tool(
        description = "Count bytes and files within a granted directory, with bounded traversal and results"
    )]
    async fn disk_usage(
        &self,
        Parameters(args): Parameters<PathRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        self.read(
            ReadTarget::Path(args.path),
            ctx,
            move |request, cancelled| match request {
                ReadRequest::Granted(grant) => grant.disk_usage(args.limit, cancelled),
                ReadRequest::Trusted(..) => Err(io::ErrorKind::Unsupported.into()),
            },
        )
        .await
    }

    #[tool(
        description = "Find byte-identical files within a grant that enables duplicate scanning"
    )]
    async fn find_duplicates(
        &self,
        Parameters(args): Parameters<PathRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        self.read(
            ReadTarget::Path(args.path),
            ctx,
            move |request, cancelled| match request {
                ReadRequest::Granted(grant) => grant.find_duplicates(args.limit, cancelled),
                ReadRequest::Trusted(..) => Err(io::ErrorKind::Unsupported.into()),
            },
        )
        .await
    }

    #[tool(
        description = "Review the approved folder with the saved Spring Cleaning v1 recipe. Returns relative names, sizes, and suggested organization from file metadata. Performs no changes.",
        annotations(
            read_only_hint = true,
            destructive_hint = false,
            open_world_hint = false
        )
    )]
    async fn spring_cleaning_review_v1(
        &self,
        Parameters(_): Parameters<SpringCleaningRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        let Some(grant) = &self.spring_cleaning_v1 else {
            return render(Err("Spring Cleaning v1 is not enabled".into()));
        };
        self.read(
            ReadTarget::SpringCleaningV1(grant.clone()),
            ctx,
            |request, cancelled| match request {
                ReadRequest::Granted(grant) => grant.spring_cleaning_review_v1(cancelled),
                ReadRequest::Trusted(..) => Err(io::ErrorKind::Unsupported.into()),
            },
        )
        .await
    }

    async fn read<T: Serialize>(
        &self,
        target: ReadTarget,
        ctx: RequestContext<RoleServer>,
        operation: impl FnOnce(&ReadRequest<'_>, &dyn Fn() -> bool) -> io::Result<T> + Send + 'static,
    ) -> CallToolResult {
        if ctx.ct.is_cancelled() {
            return render(Err("cancelled".into()));
        }
        let permit = match self.slots.clone().try_acquire_owned() {
            Ok(permit) => permit,
            Err(_) => return render(Err("server busy".into())),
        };
        let access = self.access.clone();
        let token = ctx.ct.clone();
        let worker = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let cancelled = || token.is_cancelled();
            if cancelled() {
                return Err("cancelled".into());
            }
            let request = match (&target, &access) {
                (ReadTarget::SpringCleaningV1(grant), _) => {
                    ReadRequest::Granted(grant.authorize().map_err(|e| e.to_string())?)
                }
                (ReadTarget::Path(path), Reader::Granted(access)) => ReadRequest::Granted(
                    access
                        .authorize(Path::new(path))
                        .map_err(|e| e.to_string())?,
                ),
                (ReadTarget::Path(path), Reader::Trusted(reader)) => {
                    ReadRequest::Trusted(reader.as_ref(), Path::new(path))
                }
            };
            let result = operation(&request, &cancelled).map_err(|e| e.to_string())?;
            let payload = serde_json::to_string(&result).map_err(|e| e.to_string())?;
            let grant = match request {
                ReadRequest::Granted(grant) => {
                    grant.revalidate(&cancelled).map_err(|e| e.to_string())?;
                    Some(grant)
                }
                ReadRequest::Trusted(..) => None,
            };
            Ok::<_, String>((grant, payload))
        });
        let result = tokio::select! {
            biased;
            _ = ctx.ct.cancelled() => return render(Err("cancelled".into())),
            result = worker => result,
        };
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

#[tool_handler(router = self.available_tools())]
impl ServerHandler for Server {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
    }
}
