use super::*;

#[tokio::test]
async fn stdio_eof_preserves_buffered_input_and_the_protocol_result() {
    use tokio::io::AsyncReadExt as _;
    use tokio_util::compat::FuturesAsyncReadCompatExt as _;

    tokio::task::LocalSet::new()
        .run_until(async {
            let (mut peer, source) = tokio::io::duplex(64);
            tokio::io::AsyncWriteExt::write_all(&mut peer, b"last frame\n")
                .await
                .unwrap();
            drop(peer);
            let (input, input_closed) = track_stdio_input(source);
            let mut input = input.compat();
            let result = wait_for_stdio(
                async {
                    let mut bytes = Vec::new();
                    input.read_to_end(&mut bytes).await.unwrap();
                    assert_eq!(bytes, b"last frame\n");
                    Err(acp::Error::invalid_params().data("protocol result"))
                },
                input_closed,
                std::future::pending(),
            )
            .await;
            assert_eq!(result.unwrap_err().data.unwrap(), "protocol result");
        })
        .await;
}

#[tokio::test]
async fn stdio_eof_releases_a_blocked_output_while_the_peer_stays_open() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    tokio::task::LocalSet::new()
        .run_until(async {
            let (peer_input, source) = tokio::io::duplex(64);
            let (_input, input_closed) = track_stdio_input(source);
            let (mut peer_output, mut output) = tokio::io::duplex(16);
            let written = std::cell::Cell::new(false);
            let connection = wait_for_stdio(
                async {
                    output.write_all(&[42; 1024]).await.unwrap();
                    written.set(true);
                    Ok(())
                },
                input_closed,
                std::future::pending(),
            );
            tokio::pin!(connection);
            tokio::select! {
                result = peer_output.read_u8() => assert_eq!(result.unwrap(), 42),
                _ = &mut connection => panic!("the connection ended before peer stdin closed"),
            }
            drop(peer_input);
            tokio::time::timeout(Duration::from_secs(3), &mut connection)
                .await
                .expect("closed stdin must end the blocked connection")
                .unwrap();
            assert!(!written.get());
        })
        .await;
}

#[tokio::test]
async fn stdio_write_stall_ends_connection_when_saturated_input_hides_eof() {
    use tokio::io::AsyncWriteExt as _;

    tokio::task::LocalSet::new()
        .run_until(async {
            let (mut peer_input, source) = tokio::io::duplex(1024);
            let (_input, input_closed) = track_stdio_input(source);
            peer_input.write_all(&b"{}\n".repeat(96)).await.unwrap();
            drop(peer_input);

            let (_peer_output, output) = tokio::io::duplex(16);
            let (mut output, _, monitor, _) =
                stdio_output::monitor(output, Duration::from_millis(50));
            let result = tokio::time::timeout(
                Duration::from_secs(3),
                wait_for_stdio(
                    async move {
                        output.write_all(&[42; 1024]).await.unwrap();
                        Ok(())
                    },
                    input_closed,
                    monitor,
                ),
            )
            .await
            .expect("a blocked writer must time out without reading stdin");
            assert_eq!(
                result.unwrap_err().data.unwrap(),
                "ACP stdout stopped making progress"
            );
        })
        .await;
}

#[tokio::test]
async fn stdio_write_progress_resets_stall_deadline() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let (_input_alive, input_closed) = oneshot::channel();
    let (mut peer, output) = tokio::io::duplex(1);
    let idle_limit = Duration::from_millis(250);
    let (mut output, _, monitor, _) = stdio_output::monitor(output, idle_limit);
    let started = tokio::time::Instant::now();
    let (result, bytes) = tokio::join!(
        wait_for_stdio(
            async move {
                output.write_all(b"progress").await.unwrap();
                Ok(())
            },
            input_closed,
            monitor,
        ),
        async {
            let mut bytes = Vec::new();
            for _ in b"progress" {
                tokio::time::sleep(Duration::from_millis(50)).await;
                bytes.push(peer.read_u8().await.unwrap());
            }
            bytes
        },
    );
    assert!(started.elapsed() > idle_limit);
    assert_eq!(bytes, b"progress");
    result.unwrap();
}

#[tokio::test]
async fn stdio_flush_failure_ends_connection_with_no_more_requests() {
    use tokio::io::AsyncWriteExt as _;

    let (_input_alive, input_closed) = oneshot::channel();
    let (peer, output) = tokio::io::duplex(64);
    drop(peer);
    let output = tokio::io::BufWriter::new(output);
    let (mut output, _, monitor, _) = stdio_output::monitor(output, STDIO_WRITE_STALL_LIMIT);
    let sent = std::cell::Cell::new(false);
    let result = tokio::time::timeout(
        Duration::from_secs(1),
        wait_for_stdio(
            async {
                output.write_all(b"last frame\n").await.unwrap();
                sent.set(true);
                std::future::pending().await
            },
            input_closed,
            monitor,
        ),
    )
    .await
    .expect("must observe a final frame's write error without another request");
    assert!(sent.get());
    assert_eq!(result.unwrap_err().data.unwrap(), "broken pipe");
}

#[tokio::test]
async fn stdio_watched_output_preserves_utf8_at_chunk_boundary() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::compat::FuturesAsyncWriteCompatExt as _;

    let (mut peer, output) = tokio::io::duplex(8 * 1024);
    let (output, _output_stalled) = aster_acp_lib::RetryTransientWrite::new(output.compat_write())
        .with_stall_watch(STDIO_WRITE_STALL_LIMIT);
    let mut output = output.compat_write();
    let text = "a".repeat(4095) + "🧪\n";
    let written = output.write(text.as_bytes()).await.unwrap();
    let mut prefix = vec![0; written];
    peer.read_exact(&mut prefix).await.unwrap();
    assert_eq!(written, 4095);
    assert!(std::str::from_utf8(&prefix).is_ok());
    output.write_all(&text.as_bytes()[written..]).await.unwrap();
    let mut rest = vec![0; text.len() - written];
    peer.read_exact(&mut rest).await.unwrap();
    prefix.extend(rest);
    assert_eq!(prefix, text.as_bytes());
}

fn parse(args: &[&str]) -> Result<Args> {
    parse_args_from(args.iter().map(|arg| arg.to_string()))
}

#[test]
fn a_launch_without_the_flag_stays_interactive() {
    let args = parse(&["--cwd", "/tmp", "--model", "openai/gpt-5"]).expect("args");
    assert!(args.unattended.is_none());
    assert!(parse(&[]).expect("args").unattended.is_none());
}

#[test]
fn configuration_overlays_preserve_base_selection_and_declaration_order() {
    let args = parse(&[
        "--config",
        "host.acl",
        "--config-overlay",
        "first.acl",
        "--config-overlay",
        "第二层.acl",
    ])
    .expect("args");
    assert_eq!(args.config, Some("host.acl".into()));
    assert_eq!(
        args.config_overlays,
        vec![PathBuf::from("first.acl"), PathBuf::from("第二层.acl")]
    );
    assert!(parse(&[]).expect("args").config_overlays.is_empty());
    assert!(parse(&["--config-overlay"]).is_err());
}

#[test]
fn the_unattended_flag_carries_budget_and_result_file() {
    let args = parse(&["--unattended"]).expect("args");
    assert_eq!(
        args.unattended,
        Some(Unattended::new(DEFAULT_EXECUTION_BUDGET_MS, None).expect("profile"))
    );
    let args = parse(&[
        "--unattended",
        "--max-execution-ms",
        "1000",
        "--result-file",
        "/logs/agent/aster.result.json",
    ])
    .expect("args");
    assert_eq!(
        args.unattended,
        Some(Unattended::new(1000, Some("/logs/agent/aster.result.json".into())).expect("profile"))
    );
}

#[test]
fn the_reasoning_effort_defaults_to_max_and_takes_only_host_levels() {
    let base = || Unattended::new(DEFAULT_EXECUTION_BUDGET_MS, None).expect("profile");
    let parsed = |args: &[&str]| parse(args).expect("args").unattended;
    assert_eq!(
        parsed(&["--unattended"]),
        Some(base().with_reasoning_effort("max").expect("max"))
    );
    assert_eq!(
        parsed(&["--unattended", "--reasoning-effort", "high"]),
        Some(base().with_reasoning_effort("high").expect("high"))
    );
    assert_ne!(
        parsed(&["--unattended", "--reasoning-effort", "high"]),
        Some(base())
    );
    assert!(parse(&["--unattended", "--reasoning-effort", "extreme"]).is_err());
    let interactive = parse(&["--reasoning-effort", "medium"]).expect("interactive budget");
    assert!(interactive.unattended.is_none());
    assert_eq!(interactive.reasoning_effort.as_deref(), Some("medium"));
}

#[test]
fn the_engineering_policy_is_named_and_unattended_only() {
    let base = || Unattended::new(DEFAULT_EXECUTION_BUDGET_MS, None).expect("profile");
    assert_eq!(
        parse(&["--unattended", "--engineering-policy", "engineering-v1"])
            .expect("args")
            .unattended,
        Some(
            base()
                .with_engineering_policy("engineering-v1")
                .expect("policy")
        )
    );
    assert!(parse(&["--unattended", "--engineering-policy", "engineering-v9"]).is_err());
    assert!(parse(&["--unattended", "--engineering-policy"]).is_err());
    assert!(parse(&["--engineering-policy", "engineering-v1"]).is_err());
}

#[test]
fn goal_continuation_is_unattended_only() {
    let base = || Unattended::new(DEFAULT_EXECUTION_BUDGET_MS, None).expect("profile");
    assert_eq!(
        parse(&["--unattended", "--goal-continuation"])
            .expect("args")
            .unattended,
        Some(base().with_goal_continuation())
    );
    assert!(parse(&["--goal-continuation"]).is_err());
    let disabled = parse(&[
        "--unattended",
        "--no-goal-continuation",
        "--engineering-policy",
        "none",
    ])
    .expect("disabled")
    .unattended
    .unwrap();
    assert_eq!(
        disabled,
        base()
            .without_goal_continuation()
            .with_engineering_policy("none")
            .unwrap()
    );
    assert!(parse(&["--no-goal-continuation"]).is_err());
}

#[test]
fn unattended_options_are_refused_without_the_flag_or_beside_studio_flags() {
    assert!(parse(&["--max-execution-ms", "1000"]).is_err());
    assert!(parse(&["--result-file", "/tmp/r.json"]).is_err());
    assert!(parse(&["--unattended", "--max-execution-ms", "0"]).is_err());
    assert!(parse(&["--unattended", "--max-execution-ms", "soon"]).is_err());
    assert!(parse(&["--unattended", "--studio-documents"]).is_err());
    assert!(parse(&["--unattended", "--plugin-store", "/tmp/store"]).is_err());
}

#[test]
fn workspace_mcp_review_flags_parse_and_trust_requires_a_selector() {
    assert_eq!(parse(&[]).expect("args").workspace_mcp, None);
    assert_eq!(
        parse(&["--list-workspace-mcp"])
            .expect("args")
            .workspace_mcp,
        Some(WorkspaceMcpCommand::List)
    );
    assert_eq!(
        parse(&["--trust-workspace-mcp", "3fa9"])
            .expect("args")
            .workspace_mcp,
        Some(WorkspaceMcpCommand::Trust("3fa9".to_string()))
    );
    assert!(parse(&["--trust-workspace-mcp"]).is_err());
}

#[test]
fn account_imports_are_off_unless_named_from_the_closed_set() {
    assert!(parse(&[]).expect("args").import_accounts.is_empty());
    assert!(
        parse(&["--deny-account-imports"])
            .unwrap()
            .deny_account_imports
    );
    assert!(parse(&["--deny-account-imports", "--import-accounts", "cursor"]).is_err());
    assert!(parse(&["--import-accounts", "codex", "--deny-account-imports"]).is_err());
    assert_eq!(
        parse(&[
            "--import-accounts",
            "cursor,grok",
            "--import-accounts",
            "codex"
        ])
        .expect("args")
        .import_accounts,
        vec![
            AccountImport::Cursor,
            AccountImport::Grok,
            AccountImport::Codex
        ]
    );
    assert!(parse(&["--import-accounts"]).is_err());
    assert!(parse(&["--import-accounts", "keychain"]).is_err());
    assert!(parse(&["--import-accounts", ""]).is_err());
}

#[test]
fn retired_account_import_is_rejected_before_launch() {
    assert!(parse(&["--import-accounts", "cc-switch"]).is_err());
    assert!(parse(&["--import-accounts", "cursor,cc-switch"]).is_err());
    assert!(parse(&[
        "--import-accounts",
        "cursor",
        "--import-accounts",
        "cc-switch"
    ])
    .is_err());
}

#[test]
fn provider_settings_only_expose_connection_metadata() {
    let args = parse_args_from(["--list-provider-settings".to_owned()].into_iter()).unwrap();
    assert!(args.list_provider_settings);
    let config = aster_core::CodeConfig::from_acl(
        r#"
        providers "gateway" {
          protocol = "openai-responses"
          base_url = "https://example.invalid/v1"
          api_key = "synthetic-secret"
          models "test" {}
        }
    "#,
    )
    .unwrap();
    let mut p = config.providers[0].clone();
    p.headers.insert("X-Key".into(), "secret-header".into());
    let public = provider_settings(&p).unwrap();
    assert_eq!(public["endpoint"], "https://example.invalid/v1");
    assert_eq!(public["protocol"], "openai-responses");
    assert_eq!(public["hasHeaders"], true);
    assert!(!public.to_string().contains("secret"));
    p.base_url = Some("https://example.invalid/?key=secret".into());
    assert!(provider_settings(&p).is_none());
}

#[test]
fn settings_can_inspect_an_orphan_default_without_allowing_launch() {
    let home = tempfile::tempdir().unwrap();
    let path = home.path().join("配置 file.acl");
    let acl = r#"default_model = "deepseek/deepseek-flash"
providers "gateway" {
    protocol = "openai"
    models "vendor/available" {}
}
"#;
    std::fs::write(&path, acl).unwrap();
    let providers = aster_acp::load_provider_settings(home.path(), Some(&path), &[], &[]).unwrap();
    assert_eq!(providers.len(), 1);
    assert_eq!(providers[0].models[0].id, "vendor/available");
    assert!(aster_acp::load_launch_config(home.path().into(), Some(path.clone())).is_err());
    assert_eq!(std::fs::read_to_string(&path).unwrap(), acl);
    std::fs::write(&path, "providers {").unwrap();
    assert!(aster_acp::load_provider_settings(home.path(), Some(&path), &[], &[]).is_err());
}

#[test]
fn configured_catalog_and_session_default_agree() {
    let dir = tempfile::tempdir().unwrap();
    let acl = dir.path().join("configured.acl");
    for mask in 0..8 {
        for default in 0..3 {
            let mut text = format!("default_model = \"p{default}/same\"\n");
            let mut expected = Vec::new();
            for index in 0..3 {
                let key = if mask & (1 << index) != 0 {
                    expected.push(format!("p{index}/same"));
                    if index == 2 {
                        ""
                    } else {
                        "api_key = \"synthetic\""
                    }
                } else {
                    ""
                };
                let model_key = if index == 2 && mask & 4 != 0 {
                    "api_key = \"synthetic\""
                } else {
                    ""
                };
                text.push_str(&format!(
                    "providers \"p{index}\" {{ {key} models \"same\" {{ {model_key} }} }}\n"
                ));
            }
            std::fs::write(&acl, text).unwrap();
            let (base, _) = aster_acp::load_launch_config_with_overlays(
                dir.path().into(),
                Some(acl.clone()),
                &[],
                &[],
            )
            .unwrap();
            for pinned in [false, true] {
                let mut launch = base.clone();
                let result = select_configured_models(&mut launch, pinned);
                if pinned && mask & (1 << default) == 0 {
                    assert!(result.is_err());
                    continue;
                }
                result.unwrap();
                let actual: Vec<_> = launch
                    .config
                    .list_models()
                    .into_iter()
                    .map(|(p, m)| format!("{}/{}", p.name, m.id))
                    .collect();
                assert_eq!(actual, expected);
                let chosen = if mask & (1 << default) != 0 {
                    Some(&base.model_id)
                } else {
                    expected.first()
                };
                assert_eq!(launch.config.default_model.as_ref(), chosen);
                assert_eq!(launch.model_id, chosen.cloned().unwrap_or_default());
            }
        }
    }
}
