import std;
import http.client;
import sync;
import channel;
import json;
import aster_core;

fn test_responses_auxiliary_sse_is_independent_of_tool_authority() {
    var run = agent::Run { owner: 1, session: "sample", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { id: "test", .. }, provider: config::Provider { protocol: "responses", url: "http://127.0.0.1/v1", .. },
        role: "", mode: 3, cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    let user = """{"role":"user","content":"test"}""";
    var background = http::Request { method: "POST", .. };
    assert(model::prepare(background, run, user, false, false, false, "Remember evidence.", false, false));
    assert(ends_with(background.url[..], "/responses"));
    assert(find(background.headers[..], "Accept: text/event-stream") >= 0);
    assert(find(background.body[..], "\"stream\":true") > 0);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let body, issue = json::parse(background.body, nodes, decoded);
    assert(issue.len == 0 && value::encode(json::member(body, "tools"))[..] == "[]");
    assert(value::text(body, "tool_choice") == "auto" && value::text(body, "prompt_cache_key") == "sample");
    assert(value::encode(json::member(body, "parallel_tool_calls"))[..] == "false");
    var forced = http::Request { method: "POST", .. };
    let tool = structured::directive(run, "session_title", """{"type":"object"}""");
    assert(model::prepare(forced, run, user, false, false, false, "Title", false, false, tool));
    assert(find(forced.body[..], "\"stream\":true") > 0);
    assert(find(forced.body[..], "\"name\":\"session_title\"") > 0);
    assert(find(forced.body[..], "\"name\":\"read\"") < 0);
    run.provider.protocol.clear();
    var chat = http::Request { method: "POST", .. };
    assert(model::prepare(chat, run, user, false, false, false, "Title", false, false));
    assert(find(chat.headers[..], "Accept: application/json") >= 0);
    assert(find(chat.body[..], "\"stream\":false") > 0);
}

fn test_codex_account_endpoint_cannot_be_redirected_using_provider_url() {
    var run = agent::Run { owner: 1, session: "test-session", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { id: "test", max_output: 1024, .. },
        provider: config::Provider { id: "codex", url: "http://127.0.0.1:7777/fallback", key: "fixture-secret", .. },
        role: "", mode: 3, cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    var req = http::Request { method: "POST", .. };
    assert(model::prepare(req, run, """{"role":"user","content":"hi"}""", false, false, false, "Summarize", false, false));
    assert(req.url[..] == "https://chatgpt.com/backend-api/codex/responses" && !req.allow_private);
    assert(find(req.headers, "Authorization: Bearer fixture-secret\r\n") >= 0);
    assert(find(req.headers, "OpenAI-Beta: responses=experimental\r\n") >= 0);
    assert(find(req.headers, "originator: codex_cli_rs\r\n") >= 0);
    assert(find(req.headers, "session_id: test-session\r\n") >= 0);
    assert(find(req.headers, "Accept: text/event-stream\r\n") >= 0);
    assert(find(req.body, "\"store\":false") > 0 && find(req.body, "\"stream\":true") > 0);
    assert(find(req.body, "max_output_tokens") < 0 && find(req.body, "fixture-secret") < 0);
}

fn test_stable_prefix_precedes_workspace_and_preserves_local_context() {
    var run = agent::Run { owner: 1, session: "sample", workspace: "/tmp/project-one", client_workspace: "", root: "", directory: "",
        model: config::Model { id: "sample", .. }, provider: config::Provider { protocol: "responses", url: "http://127.0.0.1/v1", .. },
        role: "", mode: 3, cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 },
        engineering: 4, effort: "high", instructions: "Local scope marker", recalled: "Historical marker", .. };
    defer sync::cancel_token_release(run.cancel);
    let user = """{"role":"user","content":"test"}""";
    var prefix: u8[>..] = [];
    for workspace in ["/tmp/project-one", "/tmp/project-two"] {
        run.workspace.clear();
        run.workspace.append(workspace);
        var req = http::Request { method: "POST", .. };
        assert(model::prepare(req, run, user, false));
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let body, issue = json::parse(req.body, nodes, decoded);
        assert(issue.len == 0);
        let system = value::text(body, "instructions");
        let policy_at = find(system, "Engineering discipline");
        let literal_at = find(system, "preserve its case and internal separators");
        assert(literal_at > 0 && literal_at < policy_at);
        let budget_at = find(system, "Reasoning budget: thinking_budget=");
        let workspace_at = find(system, str("Workspace: ", workspace));
        assert(policy_at > 0 && policy_at < budget_at && budget_at < workspace_at);
        assert(find(system, "Local scope marker") > workspace_at && find(system, "Historical marker") > workspace_at);
        if prefix.len == 0 { prefix.append(system[..workspace_at]); }
        else { assert(prefix[..] == system[..workspace_at] && find(system, "/tmp/project-one") < 0); }
    }
    var aux = http::Request { method: "POST", .. };
    assert(model::prepare(aux, run, user, false, false, false, "Summarize", false, false));
    assert(find(aux.body, "internal separators") < 0);
    assert(find(aux.body, "/tmp/project") < 0 && find(aux.body, "Historical marker") < 0);
}
