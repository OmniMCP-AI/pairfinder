use crate::mcp::{
    Access, AuthorizedRead, ListResult, PreviewMetadata, ReadAccess, SearchResult,
    SpringCleaningV1Grant,
};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use crate::mcp::{SpringCleaningMove, SpringCleaningMoveAccess};
use rmcp::{
    handler::server::{router::tool::ToolRouter, wrapper::Parameters},
    model::{
        CacheScope, CallToolResult, ContentBlock, ListToolsResult, PaginatedRequestParams,
        ProtocolVersion, ServerCapabilities, ServerConfig, SubscriptionFilter,
    },
    schemars,
    service::{NotificationContext, RequestContext, SubscriptionContext},
    tool, tool_handler, tool_router, RoleServer, ServerHandler,
};
use serde::{Deserialize, Serialize};
use std::{
    io,
    path::Path,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};
use tokio::sync::watch;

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

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[derive(Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
struct SpringCleaningMoveRequest {
    /// Root-relative components of one file from the Spring Cleaning v1 review.
    source: Vec<String>,
}

#[derive(Clone)]
pub struct Server {
    access: Reader,
    spring_cleaning_v1: Option<SpringCleaningV1Grant>,
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    spring_cleaning_moves_v1: Option<Arc<SpringCleaningMoveAccess>>,
    slots: Arc<tokio::sync::Semaphore>,
    tool_list_changes: Option<ToolListChanges>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum ToolListConnection {
    Open,
    Revoked,
    Closed,
}

#[derive(Clone)]
struct ToolListChanges {
    connection: watch::Receiver<ToolListConnection>,
    legacy_initialized: Arc<AtomicBool>,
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

enum ReadRequest {
    Granted(AuthorizedRead),
    Trusted(Arc<dyn ReadAccess>, String),
}

impl ReadRequest {
    fn list(&self, limit: usize, cancelled: &dyn Fn() -> bool) -> io::Result<ListResult> {
        match self {
            Self::Granted(grant) => grant.list(limit, cancelled),
            Self::Trusted(reader, path) => reader.list(Path::new(path), limit, cancelled),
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
            Self::Trusted(reader, path) => reader.search(Path::new(path), query, limit, cancelled),
        }
    }

    fn preview_metadata(&self, cancelled: &dyn Fn() -> bool) -> io::Result<PreviewMetadata> {
        match self {
            Self::Granted(grant) => grant.preview_metadata(cancelled),
            Self::Trusted(reader, path) => reader.preview_metadata(Path::new(path), cancelled),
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
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            spring_cleaning_moves_v1: None,
            slots: Arc::new(tokio::sync::Semaphore::new(capacity.min(4))),
            tool_list_changes: None,
        }
    }

    pub fn with_reader(access: Arc<dyn ReadAccess>, capacity: usize) -> Self {
        Self {
            access: Reader::Trusted(access),
            spring_cleaning_v1: None,
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            spring_cleaning_moves_v1: None,
            slots: Arc::new(tokio::sync::Semaphore::new(capacity.min(4))),
            tool_list_changes: None,
        }
    }

    /// Enable tool-list notifications for a standalone connection, after its grants are revoked.
    pub fn with_tool_list_changes(
        mut self,
        connection: watch::Receiver<ToolListConnection>,
    ) -> Self {
        self.tool_list_changes = Some(ToolListChanges {
            connection,
            legacy_initialized: Arc::new(AtomicBool::new(false)),
        });
        self
    }

    /// Enable the reviewed skill on the server instance for the approved connection.
    pub fn with_spring_cleaning_v1(mut self, grant: SpringCleaningV1Grant) -> Self {
        self.spring_cleaning_v1 = Some(grant);
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        {
            self.spring_cleaning_moves_v1 = None;
        }
        self
    }

    /// Let this client request one recipe move at a time. Only the trusted local
    /// decision callback can authorize it. It must show the exact changes and
    /// observe the supplied stop signal while waiting for a user decision.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub fn with_spring_cleaning_v1_moves(
        self,
        grant: SpringCleaningV1Grant,
        journal: std::path::PathBuf,
        decide: impl Fn(&SpringCleaningMove<'_>, &dyn Fn() -> bool) -> io::Result<bool>
            + Send
            + Sync
            + 'static,
    ) -> io::Result<Self> {
        let mut server = self.with_spring_cleaning_v1(grant.clone());
        server.spring_cleaning_moves_v1 = Some(Arc::new(SpringCleaningMoveAccess::new(
            grant, journal, decide,
        )?));
        Ok(server)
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
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        if !self
            .spring_cleaning_moves_v1
            .as_ref()
            .is_some_and(|access| access.grant.is_active())
        {
            router.remove_route("spring_cleaning_propose_move_v1");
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
        let drafts_with_customers = grant.drafts_with_customers();
        self.read(
            ReadTarget::SpringCleaningV1(grant.clone()),
            ctx,
            move |request, cancelled| match request {
                ReadRequest::Granted(grant) => {
                    grant.spring_cleaning_review_v1(drafts_with_customers, cancelled)
                }
                ReadRequest::Trusted(..) => Err(io::ErrorKind::Unsupported.into()),
            },
        )
        .await
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[tool(
        description = "Request a local approval to move one draft to its Spring Cleaning v1 destination. The local user sees the exact move and any folders it would create.",
        annotations(
            read_only_hint = false,
            destructive_hint = true,
            open_world_hint = false
        )
    )]
    async fn spring_cleaning_propose_move_v1(
        &self,
        Parameters(args): Parameters<SpringCleaningMoveRequest>,
        ctx: RequestContext<RoleServer>,
    ) -> CallToolResult {
        let Some(access) = self.spring_cleaning_moves_v1.clone() else {
            return render(Err("Spring Cleaning v1 moves are not enabled".into()));
        };
        let result = self
            .worker(&ctx, move |cancelled| {
                let result = access
                    .propose(&args.source, cancelled)
                    .map_err(|e| e.to_string())?;
                serde_json::to_string(&result).map_err(|e| e.to_string())
            })
            .await;
        render(result)
    }

    async fn read<T: Serialize>(
        &self,
        target: ReadTarget,
        ctx: RequestContext<RoleServer>,
        operation: impl FnOnce(&ReadRequest, &dyn Fn() -> bool) -> io::Result<T> + Send + 'static,
    ) -> CallToolResult {
        let request = match (target, &self.access) {
            (ReadTarget::SpringCleaningV1(grant), _) => grant.authorize().map(ReadRequest::Granted),
            (ReadTarget::Path(path), Reader::Granted(access)) => {
                access.authorize(Path::new(&path)).map(ReadRequest::Granted)
            }
            (ReadTarget::Path(path), Reader::Trusted(reader)) => {
                Ok(ReadRequest::Trusted(reader.clone(), path))
            }
        };
        let request = match request {
            Ok(request) => request,
            Err(error) => return render(Err(error.to_string())),
        };
        let revoked = match &request {
            ReadRequest::Granted(grant) => Some(grant.revoked()),
            ReadRequest::Trusted(..) => None,
        };
        let work = self.worker(&ctx, move |cancelled| {
            let result = operation(&request, cancelled).map_err(|e| e.to_string())?;
            let payload = serde_json::to_string(&result).map_err(|e| e.to_string())?;
            let grant = match request {
                ReadRequest::Granted(grant) => {
                    grant.revalidate(cancelled).map_err(|e| e.to_string())?;
                    Some(grant)
                }
                ReadRequest::Trusted(..) => None,
            };
            Ok((grant, payload))
        });
        let result = if let Some(revoked) = revoked {
            tokio::select! {
                biased;
                _ = revoked => Err("grant revoked".into()),
                result = work => result,
            }
        } else {
            work.await
        };
        render(result.and_then(|(grant, payload)| {
            if ctx.ct.is_cancelled() {
                return Err("cancelled".into());
            }
            if let Some(grant) = grant {
                grant.check_active().map_err(|e| e.to_string())?;
            }
            Ok(payload)
        }))
    }

    async fn worker<T: Send + 'static>(
        &self,
        ctx: &RequestContext<RoleServer>,
        run: impl FnOnce(&dyn Fn() -> bool) -> Result<T, String> + Send + 'static,
    ) -> Result<T, String> {
        if ctx.ct.is_cancelled() {
            return Err("cancelled".into());
        }
        let permit = self
            .slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| "server busy")?;
        let token = ctx.ct.child_token();
        // The transport can drop a handler without sending a cancellation request.
        let _cancel_worker_on_drop = token.clone().drop_guard();
        let worker = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            if token.is_cancelled() {
                return Err("cancelled".into());
            }
            run(&|| token.is_cancelled())
        });
        tokio::select! {
            biased;
            _ = ctx.ct.cancelled() => Err("cancelled".into()),
            result = worker => result.map_err(|e| e.to_string())?,
        }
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
    async fn list_tools(
        &self,
        request: Option<PaginatedRequestParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, rmcp::ErrorData> {
        rmcp::handler::server::common::reject_cursor(request.as_ref())?;
        let mut tools = self.available_tools().list_all();
        if let Reader::Granted(access) = &self.access {
            let (metadata, duplicates) = access.read_capabilities();
            tools.retain(|tool| match tool.name.as_ref() {
                "list" | "search" | "preview" | "disk_usage" => metadata,
                "find_duplicates" => duplicates,
                _ => true,
            });
        }
        if let Some(name) = self
            .spring_cleaning_v1
            .as_ref()
            .and_then(SpringCleaningV1Grant::export_name)
        {
            for tool in &mut tools {
                let action = match tool.name.as_ref() {
                    "spring_cleaning_review_v1" => "review",
                    "spring_cleaning_propose_move_v1" => "move proposal",
                    _ => continue,
                };
                tool.title = Some(format!("Spring Cleaning {action} ({name})"));
            }
        }
        let mut result = ListToolsResult::with_all_items(tools);
        if context
            .protocol_version()
            .is_some_and(|version| version >= ProtocolVersion::V_2026_07_28)
        {
            result.ttl_ms = Some(0);
            result.cache_scope = Some(CacheScope::Private);
        }
        Ok(result)
    }

    fn get_info(&self) -> ServerConfig {
        let capabilities = ServerCapabilities::builder().enable_tools();
        let capabilities = if self.tool_list_changes.is_some() {
            capabilities.enable_tool_list_changed()
        } else {
            capabilities
        };
        ServerConfig::new(capabilities.build())
    }

    async fn on_initialized(&self, context: NotificationContext<RoleServer>) {
        let Some(changes) = &self.tool_list_changes else {
            return;
        };
        if !context
            .peer
            .peer_info()
            .is_some_and(|info| info.protocol_version < ProtocolVersion::V_2026_07_28)
            || changes.legacy_initialized.swap(true, Ordering::Relaxed)
        {
            return;
        }
        let revoked = changes
            .connection
            .clone()
            .wait_for(|state| *state != ToolListConnection::Open)
            .await
            .is_ok_and(|state| *state == ToolListConnection::Revoked);
        if revoked {
            let _ = context.peer.notify_tool_list_changed().await;
        }
    }

    fn accepted_subscription_filter(
        &self,
        requested: &SubscriptionFilter,
    ) -> Option<SubscriptionFilter> {
        let changes = self.tool_list_changes.as_ref()?;
        let mut accepted = SubscriptionFilter::default();
        if *changes.connection.borrow() == ToolListConnection::Open {
            accepted.tools_list_changed = requested.tools_list_changed;
        }
        Some(accepted)
    }

    async fn listen(&self, context: SubscriptionContext) -> Result<(), rmcp::ErrorData> {
        let Some(changes) = &self.tool_list_changes else {
            return Ok(());
        };
        let mut connection = changes.connection.clone();
        let listen = async {
            if context.accepted().tools_list_changed == Some(true) {
                // Retain the change if a signal arrives while the SDK is sending the acknowledgment.
                let revoked = connection
                    .wait_for(|state| *state != ToolListConnection::Open)
                    .await
                    .is_ok_and(|state| *state == ToolListConnection::Revoked);
                if revoked {
                    let _ = context.sink().notify_tool_list_changed().await;
                }
            }
            let _ = connection
                .wait_for(|state| *state == ToolListConnection::Closed)
                .await;
        };
        tokio::select! {
            biased;
            _ = context.cancelled() => {},
            _ = listen => {},
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rmcp::{model::RequestId, ServiceExt};
    use std::time::{Duration, Instant};
    use tokio::sync::oneshot;

    #[tokio::test]
    async fn revoking_a_read_releases_the_request_while_the_worker_is_still_blocked() {
        let tree = tempfile::tempdir().unwrap();
        let first = tree.path().join("first");
        let second = tree.path().join("second");
        std::fs::create_dir(&first).unwrap();
        std::fs::create_dir(&second).unwrap();
        let access = Arc::new(Access::default());
        access.grant(&first, false).unwrap();
        access.grant(&second, false).unwrap();
        let server = Server::with_capacity(access.clone(), 1);
        let (server_io, client_io) = tokio::io::duplex(8192);
        let serve = tokio::spawn(server.clone().serve(server_io));
        let client = ().serve(client_io).await.unwrap();
        let running = serve.await.unwrap().unwrap();
        let ctx = RequestContext::new(RequestId::Number(1), running.peer().clone());
        let parent_token = ctx.ct.clone();
        let (entered_tx, entered_rx) = oneshot::channel();
        let (released_tx, released_rx) = std::sync::mpsc::channel();
        let (stopped_tx, stopped_rx) = oneshot::channel();
        let request = tokio::spawn({
            let server = server.clone();
            let path = first.to_str().unwrap().to_owned();
            async move {
                server
                    .read(ReadTarget::Path(path), ctx, move |_, cancelled| {
                        entered_tx.send(()).unwrap();
                        let _ = released_rx.recv_timeout(Duration::from_secs(5));
                        let _ = stopped_tx.send(cancelled());
                        Ok("stale response")
                    })
                    .await
            }
        });
        tokio::time::timeout(Duration::from_secs(2), entered_rx)
            .await
            .unwrap()
            .unwrap();
        access.revoke(&first).unwrap();
        let response = tokio::time::timeout(Duration::from_secs(2), request)
            .await
            .expect("revocation should complete the request before the worker exits")
            .unwrap();
        assert_eq!(response.is_error, Some(true));
        assert!(response.content[0]
            .as_text()
            .unwrap()
            .text
            .contains("grant revoked"));
        assert!(!parent_token.is_cancelled());

        let list = || {
            let args = serde_json::json!({"path": second, "limit": 1});
            rmcp::model::CallToolRequestParams::new("list")
                .with_arguments(args.as_object().unwrap().clone())
        };
        let busy = client.call_tool(list()).await.unwrap();
        assert_eq!(busy.is_error, Some(true));
        assert!(busy.content[0].as_text().unwrap().text.contains("busy"));
        released_tx.send(()).unwrap();
        assert!(stopped_rx.await.unwrap());
        tokio::time::timeout(Duration::from_secs(2), async {
            while client.call_tool(list()).await.unwrap().is_error == Some(true) {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();
        client.cancel().await.unwrap();
        running.cancel().await.unwrap();
    }

    #[tokio::test]
    async fn dropping_the_handler_stops_its_worker() {
        let server = Server::with_capacity(Arc::new(Access::default()), 1);
        let (server_io, client_io) = tokio::io::duplex(8192);
        let serve = tokio::spawn(server.clone().serve(server_io));
        let client = ().serve(client_io).await.unwrap();
        let running = serve.await.unwrap().unwrap();
        let ctx = RequestContext::new(RequestId::Number(1), running.peer().clone());
        let parent_token = ctx.ct.clone();
        let (started_tx, started_rx) = oneshot::channel();
        let (stopped_tx, stopped_rx) = oneshot::channel();
        let task = tokio::spawn(async move {
            server
                .worker(&ctx, move |stopped| {
                    started_tx.send(()).unwrap();
                    let deadline = Instant::now() + Duration::from_secs(5);
                    while !stopped() && Instant::now() < deadline {
                        std::thread::park_timeout(Duration::from_millis(5));
                    }
                    let _ = stopped_tx.send(stopped());
                    Ok(())
                })
                .await
        });
        tokio::time::timeout(Duration::from_secs(5), started_rx)
            .await
            .unwrap()
            .unwrap();
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        assert!(!parent_token.is_cancelled());
        assert!(tokio::time::timeout(Duration::from_secs(6), stopped_rx)
            .await
            .unwrap()
            .unwrap());
        client.cancel().await.unwrap();
        running.cancel().await.unwrap();
    }
}
