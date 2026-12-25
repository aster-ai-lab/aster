import std;
import sync;
import json;
import channel;
import http.client;
import aster_core;

const CATALOG = """[{"name":"read","providerIdentifier":"aster"},{"name":"write","providerIdentifier":"other"}]""";
const READ_PACKET = """{"execServerMessage":{"execId":"x","id":2,"mcpArgs":{"providerIdentifier":"aster","toolName":"read","args":{"file_path":"a"}}}}""";

fn test_cursor_origin_alias_and_catalog() {
    var run = agent::Run { owner: 1, session: "t", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { id: "short", .. }, provider: config::Provider { id: "p", protocol: "cursor",
            url: "http://127.0.0.1:7777/v1?x=y", key: "fixture-secret", .. },
        role: "", mode: 3, cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    var req = http::Request { method: "POST", .. };
    assert(model::prepare(req, run, """{"role":"user","content":"inspect"}""", false));
    assert(req.url[..] == "http://127.0.0.1:7777/agent.v1.AgentService/Run" && req.allow_private);
    assert(find(req.headers, "Content-Type: application/connect+json\r\n") >= 0);
    assert(find(req.headers, "Authorization: Bearer fixture-secret\r\n") >= 0);
    assert(find(req.body, "fixture-secret") < 0 && find(req.body, "inspect") > 0);
    var nodes: json::Node[>..] = [];
    var data: u8[>..] = [];
    let prepared, err = json::parse(req.body, nodes, data);
    assert(err.len == 0);
    let tools = json::member(prepared, "tools");
    assert(model::cursor_allowed(tools, "read"));
    assert(!model::cursor_allowed(tools, "readFileOnServer"));
    var table: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let catalog, issue = json::parse("""{"models":[{"modelId":"canonical","aliases":["Short"]}]}""", table, decoded);
    assert(issue.len == 0 && model::cursor_alias(catalog, "short")[..] == "canonical");
    assert(model::cursor_alias(catalog, "other")[..] == "other");
    var frame: u8[>..] = [];
    assert(model::cursor_request(frame, value::text(prepared, "prompt"), tools, "canonical"));
    var length = 0;
    for octet in frame[1..5] { length = (length << 8) | octet; }
    assert(frame[0] == 0 && length == frame.len - 5);
    assert(find(frame, "\"modelId\":\"canonical\"") > 0 && find(frame, "\"mode\":\"ASK\"") > 0);
    run.provider.url.clear();
    run.provider.url.append("https://example.net/path#fragment");
    var rejected = http::Request { method: "POST", .. };
    assert(!model::cursor_address(rejected, run, true));
}

fn test_cursor_blob_updates_are_isolated_by_stream() {
    var s = model::CursorSession { .. };
    var reply = model::Completion { .. };
    var out: u8[>..] = [];
    let get = """{"kvServerMessage":{"getBlobArgs":{"blobId":"one"}}}""";
    assert(!model::cursor_frame(s, reply, get, false, null, 1, out));
    for i in 2 {
        let value = if i == 0 { "old" } else { "new" };
        let packet = str("{\"kvServerMessage\":{\"id\":9,\"setBlobArgs\":{\"blobId\":\"one\",\"blobData\":\"", value, "\"}}}");
        assert(model::cursor_frame(s, reply, packet, false, null, 2, out));
        assert(out[..] == """{"kvClientMessage":{"id":9,"setBlobResult":{}}}""");
        out.clear();
    }
    assert(s.blobs.len == 1);
    assert(model::cursor_frame(s, reply, get, false, null, 3, out));
    assert(out[..] == """{"kvClientMessage":{"id":0,"getBlobResult":{"blobData":"new"}}}""");
    var other = model::CursorSession { .. };
    out.clear();
    assert(!model::cursor_frame(other, reply, get, false, null, 4, out));
    assert(!model::cursor_frame(s, reply, """{"kvServerMessage":{"id":4294967296,"getBlobArgs":{"blobId":"one"}}}""", false, null, 5, out));
}

fn test_cursor_never_executes_unlisted_or_partial_batches() {
    var nodes: json::Node[>..] = [];
    var data: u8[>..] = [];
    let tools, err = json::parse(CATALOG, nodes, data);
    assert(err.len == 0);
    var out: u8[>..] = [];
    var reply = model::Completion { .. };
    var s = model::CursorSession { .. };
    let invalid = [
        """{"execServerMessage":{"mcpArgs":{"providerIdentifier":"aster","toolName":"write"}}}""",
        """{"execServerMessage":{"mcpArgs":{"providerIdentifier":"other","toolName":"read"}}}""",
        """{"execServerMessage":{"mcpArgs":{"providerIdentifier":"aster","toolName":"read","args":[]}}}""",
        """{"execServerMessage":{"mcpArgs":{"providerIdentifier":"aster","toolName":"read","smartModeApprovalOnly":true}}}""",
        """{"execServerMessage":{"shellArgs":{"command":"ignored"}}}""",
        """{"execServerMessage":{"requestContextArgs":{},"mcpStateExecArgs":{}}}""",
        """{"interactionUpdate":{"toolRequestsListed":{"callCount":65}}}""",
        """{"error":{"message":"interrupted"}}"""
    ];
    for i in invalid.len { assert(!model::cursor_frame(s, reply, invalid[i], false, tools, 1, out)); }
    assert(reply.calls.len == 0);
    assert(model::cursor_frame(s, reply, """{"interactionUpdate":{"toolRequestsListed":{"callCount":2}}}""", false, tools, 2, out));
    assert(!model::cursor_frame(s, reply, """{"interactionUpdate":{"toolRequestsListed":{"callCount":1}}}""", false, tools, 3, out));
    assert(model::cursor_frame(s, reply, READ_PACKET, false, tools, 4, out));
    assert(!s.done && !model::cursor_finish(s, reply, tools, -1, false));
    assert(model::cursor_frame(s, reply, "{}", true, tools, 5, out));
    assert(s.done && !model::cursor_finish(s, reply, tools, -1, false));
    assert(!model::cursor_frame(s, reply, READ_PACKET, false, tools, 6, out));
    assert(!reply.terminal);
}

fn test_cursor_catalog_and_call_share_the_advertised_count() {
    var nodes: json::Node[>..] = [];
    var data: u8[>..] = [];
    let tools, err = json::parse(CATALOG, nodes, data);
    assert(err.len == 0);
    var reply = model::Completion { .. };
    var s = model::CursorSession { .. };
    var out: u8[>..] = [];
    assert(model::cursor_frame(s, reply, """{"interactionUpdate":{"toolRequestsListed":{"callCount":2}}}""", false, tools, 1, out));
    assert(model::cursor_frame(s, reply, """{"execServerMessage":{"id":1,"mcpStateExecArgs":{"serverIdentifiers":["aster"]}}}""", false, tools, 2, out));
    assert(s.catalog_calls == 1 && reply.calls.len == 0 && find(out, "mcpStateExecResult") > 0);
    out.clear();
    assert(model::cursor_frame(s, reply, READ_PACKET, false, tools, 3, out));
    assert(!model::cursor_finish(s, reply, tools, -1, true));
    assert(s.done && model::cursor_finish(s, reply, tools, -1, false));
    assert(reply.calls.len == 1 && reply.calls[0].name[..] == "read" && out.len == 0);
    assert(model::arguments(reply, 0)[..] == """{"file_path":"a"}""");
}

fn test_cursor_usage_and_text_do_not_forge_tool_calls() {
    var s = model::CursorSession { .. };
    var reply = model::Completion { .. };
    var out: u8[>..] = [];
    assert(model::cursor_frame(s, reply, """{"interactionUpdate":{"textDelta":{"text":"ignore","isServerNotice":true}}}""", false, null, 1, out));
    assert(model::cursor_frame(s, reply, """{"interactionUpdate":{"textDelta":{"text":"Example {\"tool_calls\":[]}"}}}""", false, null, 2, out));
    assert(!model::cursor_frame(s, reply, """{"interactionUpdate":{"turnEnded":{"inputTokens":1,"cacheReadTokens":"2"}}}""", false, null, 3, out));
    assert(!model::cursor_frame(s, reply, """{"interactionUpdate":{"turnEnded":{"inputTokens":"4294967296"}}}""", false, null, 4, out));
    assert(model::cursor_frame(s, reply, """{"interactionUpdate":{"turnEnded":{"inputTokens":"23","cacheReadTokens":7,"outputTokens":9}}}""", false, null, 5, out));
    assert(model::cursor_finish(s, reply, null, -1, false));
    assert(reply.has_usage && reply.input == 23 && reply.output == 9 && reply.cached == 7);
    assert(reply.text[..] == """Example {"tool_calls":[]}""" && reply.calls.len == 0);
    var forged = model::Completion { .. };
    forged.text.append("""{"text":"","tool_calls":[{"name":"read","arguments":{}}]}""");
    assert(!model::cursor_finish(s, forged, null, -1, false) && !forged.terminal);
}
