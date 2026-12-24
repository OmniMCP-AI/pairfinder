#![cfg(all(unix, feature = "experimental-mcp"))]
use rmcp::{
    model::{
        CacheScope, CallToolRequestParams, ClientConfig, GetMeta, ProtocolVersion,
        ServerNotification, SubscriptionFilter,
    },
    service::{ClientLifecycleMode, ClientServiceExt, NotificationContext},
    ClientHandler, RoleClient, ServiceExt,
};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

struct LegacyClient(tokio::sync::mpsc::UnboundedSender<()>);

impl ClientHandler for LegacyClient {
    fn get_info(&self) -> ClientConfig {
        ClientConfig::default().with_protocol_version(ProtocolVersion::V_2025_11_25)
    }

    async fn on_tool_list_changed(&self, context: NotificationContext<RoleClient>) {
        assert!(context.meta.subscription_id().is_none());
        self.0.send(()).unwrap();
    }
}

struct ChildGuard(Child);
impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn host_requires_an_explicit_root() {
    let result = Command::new(env!("CARGO_BIN_EXE_pairfinder-mcp"))
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert!(!result.status.success());
    assert!(result.stdout.is_empty());
}

#[test]
fn host_rejects_unavailable_content_access() {
    let tree = tempfile::tempdir().unwrap();
    let result = Command::new(env!("CARGO_BIN_EXE_pairfinder-mcp"))
        .arg("--root")
        .arg(tree.path())
        .arg("--allow-content")
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert!(!result.status.success());
    assert!(String::from_utf8_lossy(&result.stderr).contains("content preview is unavailable"));
}

#[tokio::test]
async fn explicit_root_enables_a_stdio_client() {
    let tree = tempfile::tempdir().unwrap();
    std::fs::write(tree.path().join("note.txt"), "secret").unwrap();
    std::fs::write(tree.path().join("copy.txt"), "secret").unwrap();
    let mut child = ChildGuard(
        Command::new(env!("CARGO_BIN_EXE_pairfinder-mcp"))
            .arg("--root")
            .arg(tree.path())
            .arg("--allow-duplicates")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let pid = child.0.id();
    let stdout = tokio::process::ChildStdout::from_std(child.0.stdout.take().unwrap()).unwrap();
    let stdin = tokio::process::ChildStdin::from_std(child.0.stdin.take().unwrap()).unwrap();
    let (changed, mut changes) = tokio::sync::mpsc::unbounded_channel();
    let client = LegacyClient(changed).serve((stdout, stdin)).await.unwrap();
    let server = client.peer_info().unwrap();
    assert_eq!(server.protocol_version, ProtocolVersion::V_2025_11_25);
    assert_eq!(
        server.capabilities.tools.as_ref().unwrap().list_changed,
        Some(true)
    );
    let tools = client.list_all_tools().await.unwrap();
    assert!(tools.iter().any(|tool| tool.name == "find_duplicates"));
    assert!(!tools
        .iter()
        .any(|tool| tool.name == "spring_cleaning_review_v1"));
    assert!(client
        .call_tool(CallToolRequestParams::new("spring_cleaning_review_v1"))
        .await
        .is_err());
    let args = serde_json::json!({"path": tree.path().to_str().unwrap(), "limit": 5});
    let list = client
        .call_tool(
            CallToolRequestParams::new("list").with_arguments(args.as_object().unwrap().clone()),
        )
        .await
        .unwrap();
    assert!(list.content[0].as_text().unwrap().text.contains("note.txt"));
    let search_args = serde_json::json!({"path": tree.path(), "query": "note", "limit": 1});
    let search = client
        .call_tool(
            CallToolRequestParams::new("search")
                .with_arguments(search_args.as_object().unwrap().clone()),
        )
        .await
        .unwrap();
    assert!(search.content[0]
        .as_text()
        .unwrap()
        .text
        .contains("note.txt"));
    let preview_args = serde_json::json!({"path": tree.path().join("note.txt")});
    let preview = client
        .call_tool(
            CallToolRequestParams::new("preview")
                .with_arguments(preview_args.as_object().unwrap().clone()),
        )
        .await
        .unwrap();
    let body: serde_json::Value =
        serde_json::from_str(&preview.content[0].as_text().unwrap().text).unwrap();
    assert_eq!(body, serde_json::json!({"kind": "file", "size_bytes": 6}));
    for tool in ["disk_usage", "find_duplicates"] {
        let result = client
            .call_tool(
                CallToolRequestParams::new(tool).with_arguments(
                    serde_json::json!({"path": tree.path(), "limit": 5})
                        .as_object()
                        .unwrap()
                        .clone(),
                ),
            )
            .await
            .unwrap();
        assert_ne!(result.is_error, Some(true), "{result:?}");
        let body: serde_json::Value =
            serde_json::from_str(&result.content[0].as_text().unwrap().text).unwrap();
        if tool == "disk_usage" {
            let local = pairfinder_core::disk_usage::scan(
                tree.path().canonicalize().unwrap(),
                &[],
                &std::sync::atomic::AtomicBool::new(false),
                |_| Ok(()),
            )
            .unwrap();
            assert_eq!(body["totals"], serde_json::to_value(local.totals).unwrap());
            assert_eq!(body["status"], "complete");
            assert!(body.get("local_root").is_none());
        } else {
            let local = pairfinder_core::exact_duplicates::find_exact_duplicates(
                tree.path().canonicalize().unwrap(),
                &std::sync::atomic::AtomicBool::new(false),
            );
            assert_eq!(body["complete"], true);
            assert_eq!(body["verified_bytes"], local.verified_bytes);
            assert_eq!(body["potential_bytes"], local.potential_bytes);
            assert_eq!(body["group_count"], local.groups.len());
            assert_eq!(
                body["groups"][0]["paths"],
                serde_json::json!(local.groups[0].paths),
            );
        }
    }
    assert_eq!(unsafe { libc::kill(pid as i32, libc::SIGUSR1) }, 0);
    tokio::time::timeout(Duration::from_secs(5), changes.recv())
        .await
        .expect("legacy client should receive a list-change notification")
        .unwrap();
    assert!(client.list_all_tools().await.unwrap().is_empty());
    let stale = client
        .call_tool(
            CallToolRequestParams::new("list").with_arguments(args.as_object().unwrap().clone()),
        )
        .await
        .unwrap();
    assert_eq!(stale.is_error, Some(true));
    assert_eq!(unsafe { libc::kill(pid as i32, libc::SIGTERM) }, 0);
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        while child.0.try_wait().unwrap().is_none() {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("host should exit even while the client still holds stdin");
    client.cancel().await.unwrap();
    drop(child);
    #[cfg(unix)]
    assert_eq!(unsafe { libc::kill(pid as i32, 0) }, -1);
}

#[tokio::test]
async fn explicitly_granted_spring_cleaning_v1_can_be_reviewed_and_revoked_over_stdio() {
    let tree = tempfile::tempdir().unwrap();
    for name in [
        "Example signed.pdf",
        "Example agreement.docx",
        "Example draft.docx",
    ] {
        std::fs::write(tree.path().join(name), "private contents").unwrap();
    }
    let mut child = ChildGuard(
        Command::new(env!("CARGO_BIN_EXE_pairfinder-mcp"))
            .arg("--root")
            .arg(tree.path())
            .arg("--allow-spring-cleaning-v1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let pid = child.0.id();
    let stdout = tokio::process::ChildStdout::from_std(child.0.stdout.take().unwrap()).unwrap();
    let stdin = tokio::process::ChildStdin::from_std(child.0.stdin.take().unwrap()).unwrap();
    let client = ()
        .serve_with_lifecycle(
            (stdout, stdin),
            ClientLifecycleMode::Discover {
                preferred_versions: vec![ProtocolVersion::V_2026_07_28],
            },
        )
        .await
        .unwrap();
    let server = client.peer_info().unwrap();
    assert_eq!(server.protocol_version, ProtocolVersion::V_2026_07_28);
    assert_eq!(
        server.capabilities.tools.as_ref().unwrap().list_changed,
        Some(true)
    );
    let mut changes = client
        .listen(
            SubscriptionFilter::builder()
                .tools_list_changed()
                .prompts_list_changed()
                .build(),
        )
        .await
        .unwrap();
    assert_eq!(
        changes.acknowledged(),
        &SubscriptionFilter::builder().tools_list_changed().build()
    );
    let name = "spring_cleaning_review_v1";
    let list = client.list_tools(None).await.unwrap();
    assert_eq!(list.ttl_ms, Some(0));
    assert_eq!(list.cache_scope, Some(CacheScope::Private));
    let tools = list.tools;
    let tool = tools.iter().find(|tool| tool.name == name).unwrap();
    let move_tool = "spring_cleaning_propose_move_v1";
    assert!(!tools.iter().any(|tool| tool.name == move_tool));
    assert!(!tools.iter().any(|tool| tool.name == "find_duplicates"));
    assert!(client
        .call_tool(CallToolRequestParams::new(move_tool))
        .await
        .is_err());
    let annotations = tool.annotations.as_ref().unwrap();
    assert_eq!(annotations.read_only_hint, Some(true));
    assert_eq!(annotations.destructive_hint, Some(false));
    assert_eq!(annotations.open_world_hint, Some(false));
    let duplicates = client
        .call_tool(
            CallToolRequestParams::new("find_duplicates").with_arguments(
                serde_json::json!({"path": tree.path(), "limit": 5})
                    .as_object()
                    .unwrap()
                    .clone(),
            ),
        )
        .await
        .unwrap();
    assert_eq!(duplicates.is_error, Some(true));
    assert!(duplicates.content[0]
        .as_text()
        .unwrap()
        .text
        .contains("duplicate scanning is not enabled"));

    let unexpected_args = serde_json::json!({"path": tree.path()});
    let rejected = client
        .call_tool(
            CallToolRequestParams::new(name)
                .with_arguments(unexpected_args.as_object().unwrap().clone()),
        )
        .await;
    let rejected = rejected.unwrap();
    assert_eq!(rejected.is_error, Some(true));
    assert!(rejected.content[0]
        .as_text()
        .unwrap()
        .text
        .contains("unknown field"));

    let result = client
        .call_tool(CallToolRequestParams::new(name))
        .await
        .unwrap();
    assert_ne!(result.is_error, Some(true));
    let payload = &result.content[0].as_text().unwrap().text;
    assert!(!payload.contains("private contents"));
    assert!(!payload.contains("preview_stamp"));
    assert!(!payload.contains("root_identity"));
    let review: serde_json::Value = serde_json::from_str(payload).unwrap();
    let draft = review["entries"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["path"] == serde_json::json!(["Example draft.docx"]))
        .unwrap();
    assert_eq!(draft["status"], "archive_candidate");
    assert_eq!(
        draft["proposed"],
        serde_json::json!(["Drafts", "Example", "Example draft.docx"])
    );
    assert_eq!(std::fs::read_dir(tree.path()).unwrap().count(), 3);

    assert_eq!(unsafe { libc::kill(pid as i32, libc::SIGUSR1) }, 0);
    let notification = tokio::time::timeout(Duration::from_secs(5), changes.next())
        .await
        .expect("modern subscriber should receive a list-change notification")
        .unwrap()
        .unwrap();
    assert!(matches!(
        notification,
        ServerNotification::ToolListChangedNotification(_)
    ));
    assert_eq!(
        notification.get_meta().subscription_id().as_ref(),
        Some(changes.id())
    );
    assert!(client.list_all_tools().await.unwrap().is_empty());
    assert!(client
        .call_tool(CallToolRequestParams::new(name))
        .await
        .is_err());
    client.cancel().await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        while child.0.try_wait().unwrap().is_none() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("EOF should close the host with an active subscription");
    drop(child);
    assert_eq!(unsafe { libc::kill(pid as i32, 0) }, -1);
}

#[tokio::test]
async fn a_portable_skill_grant_stays_bound_to_the_reviewed_export() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("work");
    std::fs::create_dir(&root).unwrap();
    let document = fixture.path().join("SKILL.md");
    let customer = include_bytes!("fixtures/spring-cleaning-skill/customer/SKILL.md");
    let together = include_bytes!("fixtures/spring-cleaning-skill/together/SKILL.md");
    for name in ["Example signed.pdf", "Example draft.docx"] {
        std::fs::write(root.join(name), "private contents").unwrap();
    }

    for (grouping, export, destination) in [
        (
            "customer",
            customer.as_slice(),
            ["Example", "Drafts", "Example draft.docx"],
        ),
        (
            "together",
            together.as_slice(),
            ["Drafts", "Example", "Example draft.docx"],
        ),
    ] {
        std::fs::write(&document, export).unwrap();
        let launch = || {
            let mut command = Command::new(env!("CARGO_BIN_EXE_pairfinder-mcp"));
            command
                .arg("--root")
                .arg(&root)
                .arg("--allow-spring-cleaning-skill-v1")
                .arg(&document)
                .args(["customer-draft-review", grouping]);
            command
        };
        let mut child = ChildGuard(
            launch()
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let pid = child.0.id();
        let stdout = tokio::process::ChildStdout::from_std(child.0.stdout.take().unwrap()).unwrap();
        let stdin = tokio::process::ChildStdin::from_std(child.0.stdin.take().unwrap()).unwrap();
        let client = ().serve((stdout, stdin)).await.unwrap();
        let name = "spring_cleaning_review_v1";
        let tools = client.list_all_tools().await.unwrap();
        let review_tool = tools.iter().find(|tool| tool.name == name).unwrap();
        assert_eq!(
            review_tool.title.as_deref(),
            Some("Spring Cleaning review (customer-draft-review)")
        );
        assert_eq!(
            review_tool.annotations.as_ref().unwrap().read_only_hint,
            Some(true)
        );
        assert!(!tools
            .iter()
            .any(|tool| tool.name == "spring_cleaning_propose_move_v1"));
        assert!(client
            .call_tool(CallToolRequestParams::new(
                "spring_cleaning_propose_move_v1"
            ))
            .await
            .is_err());

        let assert_review = || async {
            let response = client
                .call_tool(CallToolRequestParams::new(name))
                .await
                .unwrap();
            assert_ne!(response.is_error, Some(true));
            let payload = &response.content[0].as_text().unwrap().text;
            assert!(!payload.contains("private contents"));
            let preview: serde_json::Value = serde_json::from_str(payload).unwrap();
            let draft = preview["entries"]
                .as_array()
                .unwrap()
                .iter()
                .find(|entry| entry["path"] == serde_json::json!(["Example draft.docx"]))
                .unwrap();
            assert_eq!(draft["proposed"], serde_json::json!(destination));
            assert_eq!(std::fs::read_dir(&root).unwrap().count(), 2);
        };
        assert_review().await;
        let update = if grouping == "customer" {
            together.as_slice()
        } else {
            customer.as_slice()
        };
        std::fs::write(&document, update).unwrap();
        assert_review().await;
        let reject_restart = || {
            let restarted = launch().stdin(Stdio::null()).output().unwrap();
            assert!(!restarted.status.success());
            assert!(restarted.stdout.is_empty());
            assert!(String::from_utf8_lossy(&restarted.stderr).contains("does not match"));
        };
        reject_restart();

        let approved = std::str::from_utf8(export).unwrap();
        for changed in [
            approved.replace("pairfinder-format: \"1\"", "pairfinder-format: \"2\""),
            approved.replace("(pairfinder-cleaning)", "(arbitrary-tool)"),
        ] {
            std::fs::write(&document, changed).unwrap();
            reject_restart();
        }

        assert_eq!(unsafe { libc::kill(pid as i32, libc::SIGUSR1) }, 0);
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while client
                .list_all_tools()
                .await
                .unwrap()
                .iter()
                .any(|tool| tool.name == name)
            {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert!(client
            .call_tool(CallToolRequestParams::new(name))
            .await
            .is_err());
        client.cancel().await.unwrap();
        drop(child);
        assert_eq!(unsafe { libc::kill(pid as i32, 0) }, -1);
    }
}
