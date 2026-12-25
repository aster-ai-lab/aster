#![cfg(test)]
use super::*;

#[test]
fn refuses_non_object_answers_and_preserves_typed_values() {
    assert!(submitted_values(r#"{"values":[]}"#).is_err());
    assert!(submitted_values(r#"{"values":null}"#).is_err());
    assert_eq!(
        submitted_values(r#"{"values":{"count":3,"ready":true,"topic":"work"}}"#),
        Ok(json!({"count":3,"ready":true,"topic":"work"}))
    );
}

#[tokio::test]
async fn json_render_request_round_trips_without_a_core_session() {
    use std::rc::Rc;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

    let workspace = tempfile::tempdir().expect("empty workspace");
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            // The protocol handler has no providers. Neither session/new nor
            // session/load is invoked: this proof cannot construct a runtime.
            let handler = crate::agent::AsterCodeAgent::new(crate::config::LaunchConfig {
                workspace: workspace.path().to_owned(),
                model_id: String::new(),
                config: aster_core::CodeConfig::default(),
            });
            let (raw_client, agent_end) = tokio::io::duplex(4096);
            let (agent_read, agent_write) = tokio::io::split(agent_end);
            let (connection, io) = agent_client_protocol::AgentSideConnection::new(
                handler,
                agent_write.compat_write(),
                agent_read.compat(),
                |future| {
                    tokio::task::spawn_local(future);
                },
            );
            let io_task = tokio::task::spawn_local(io);
            let connection = Rc::new(connection);
            let spec = r#"{"root":"root","elements":{"root":{"type":"Card","props":{"title":"请填写原因"},"children":["reason","count","ready","submit"]},"reason":{"type":"Input","props":{"label":"原因","value":{"$bindState":"/form/reason"}}},"count":{"type":"Input","props":{"label":"数量","type":"number","value":{"$bindState":"/form/count"}}},"ready":{"type":"Checkbox","props":{"label":"确认","checked":{"$bindState":"/form/ready"}}},"submit":{"type":"Button","props":{"label":"提交","action":"submit"}}},"state":{"form":{"reason":"","count":3,"ready":false}}}"#;
            let exchange = async {
                let raw_reply = async {
                    let (read, mut write) = tokio::io::split(raw_client);
                    let mut reader = BufReader::new(read);
                    let mut line = String::new();
                    assert!(reader.read_line(&mut line).await.expect("request") > 0);
                    let frame: Value = serde_json::from_str(&line).expect("JSON-RPC frame");
                    // ACP prefixes extension methods with an underscore on
                    // the wire; Studio matches exactly `_aster/form/request`.
                    assert_eq!(frame["method"], "_aster/form/request");
                    assert_eq!(frame["params"]["sessionId"], "session-1");
                    assert_eq!(
                        frame["params"],
                        json!({"sessionId":"session-1","formId":"form-1","prompt":"请填写原因","spec":spec,"format":"json-render"})
                    );
                    let reply = json!({
                        "jsonrpc":"2.0",
                        "id":frame["id"],
                        "result":{"values":{"reason":"需要休息","count":3,"ready":true}}
                    });
                    write
                        .write_all(format!("{reply}\n").as_bytes())
                        .await
                        .expect("reply");
                    (reader, write)
                };
                let (values, _raw_client) = tokio::join!(
                    request_form_in_session(&connection, "session-1", "form-1", "请填写原因", spec),
                    raw_reply
                );
                assert_eq!(
                    values,
                    Ok(json!({"reason":"需要休息","count":3,"ready":true}))
                );
            };
            let result = tokio::time::timeout(std::time::Duration::from_secs(2), exchange).await;
            io_task.abort();
            let _ = io_task.await;
            result.expect("bounded protocol exchange");
        })
        .await;
    assert_eq!(
        std::fs::read_dir(workspace.path())
            .expect("workspace")
            .count(),
        0
    );
}

#[test]
fn cancelled_forms_return_an_explicit_error() {
    for reply in [r#"{"outcome":"cancel"}"#, r#"{"outcome":"decline"}"#] {
        assert!(submitted_values(reply).unwrap_err().contains("cancelled"));
    }
}

#[tokio::test]
async fn form_request_with_timeout_carries_meta_and_honors_short_and_never_timeouts() {
    use std::rc::Rc;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

    let workspace = tempfile::tempdir().expect("empty workspace");
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let handler = crate::agent::AsterCodeAgent::new(crate::config::LaunchConfig {
                workspace: workspace.path().to_owned(),
                model_id: String::new(),
                config: aster_core::CodeConfig::default(),
            });
            let (raw_client, agent_end) = tokio::io::duplex(8192);
            let (agent_read, agent_write) = tokio::io::split(agent_end);
            let (connection, io) = agent_client_protocol::AgentSideConnection::new(
                handler,
                agent_write.compat_write(),
                agent_read.compat(),
                |future| {
                    tokio::task::spawn_local(future);
                },
            );
            let io_task = tokio::task::spawn_local(io);
            let connection = Rc::new(connection);
            let spec = r#"{"root":"ready","elements":{"ready":{"type":"Checkbox","props":{"label":"确认","checked":{"$bindState":"/form/ready"},"required":true}}},"state":{"form":{"ready":false}}}"#;

            let (read, mut write) = tokio::io::split(raw_client);
            let mut reader = BufReader::new(read);

            // 1. Finite short timeout: expires cleanly and carries _meta timeoutSecs=1.
            let short_client = async {
                let mut line = String::new();
                assert!(reader.read_line(&mut line).await.expect("short req") > 0);
                let frame: Value = serde_json::from_str(&line).expect("json");
                assert_eq!(frame["method"], "_aster/form/request");
                assert_eq!(
                    frame["params"]["_meta"]["aster/confirmationTimeout"],
                    json!({"timeoutSecs": 1, "neverExpires": false})
                );
                assert_eq!(frame["params"]["_meta"]["aster/formFields"], json!([
                    {"id":"ready","required":true,"schema":{"type":"boolean","title":"确认","default":false}}
                ]));
                // Do not answer — let the 1s timeout fire.
                tokio::time::sleep(std::time::Duration::from_millis(1200)).await;
            };
            let (timed_out, ()) = tokio::join!(
                request_form_in_session_with_timeout(
                    &connection,
                    "session-timeout",
                    "form-short",
                    "请填写",
                    spec,
                    Some(std::time::Duration::from_secs(1)),
                ),
                short_client
            );
            assert!(
                timed_out
                    .as_ref()
                    .is_err_and(|err| err.contains("timed out after 1s")),
                "unexpected result: {timed_out:?}"
            );

            // 2. Never-timeout (`None`): carries neverExpires=true and resolves when client answers.
            let never_client = async {
                let mut line = String::new();
                assert!(reader.read_line(&mut line).await.expect("never req") > 0);
                let frame: Value = serde_json::from_str(&line).expect("json");
                assert_eq!(
                    frame["params"]["_meta"]["aster/confirmationTimeout"],
                    json!({"timeoutSecs": null, "neverExpires": true})
                );
                let reply = json!({
                    "jsonrpc": "2.0",
                    "id": frame["id"],
                    "result": {"values": {"ok": true}}
                });
                write
                    .write_all(format!("{reply}\n").as_bytes())
                    .await
                    .expect("reply");
            };
            let (never_res, ()) = tokio::join!(
                request_form_in_session_with_timeout(
                    &connection,
                    "session-timeout",
                    "form-never",
                    "请填写",
                    spec,
                    None,
                ),
                never_client
            );
            assert_eq!(never_res, Ok(json!({"ok": true})));

            io_task.abort();
            let _ = io_task.await;
        })
        .await;
}

#[test]
fn unexpected_form_outcomes_cannot_commit_values() {
    for outcome in [json!("error"), json!("timeout"), json!(false), Value::Null] {
        let reply = json!({"outcome":outcome, "values":{"ready":true}});
        assert!(submitted_values(&reply.to_string()).is_err());
    }
}
