import std;
import http.client;
import sync;
import channel;
import json;
import aster_core;

const USER = """{"role":"user","content":"inspect"}""";
const CALL = """{"responseId":"a","candidates":[{"index":0,"content":{"role":"model","parts":[{"thought":true,"text":"summary"},{"text":"looking"},{"thoughtSignature":"private-signature","functionCall":{"name":"read","args":{"file_path":"a"}}},{"functionCall":{"id":"n1","name":"ls","args":{"path":"."}}}]}}]}""";
const FINISH = """{"responseId":"a","candidates":[{"finishReason":"STOP"}]}""";
const TOTAL = """{"usageMetadata":{"promptTokenCount":10,"toolUsePromptTokenCount":3,"candidatesTokenCount":6,"thoughtsTokenCount":4,"cachedContentTokenCount":4,"totalTokenCount":23}}""";

fn test_endpoint_and_generation_config() {
    var run = agent::Run { owner: 1, session: "test", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { id: "a/b", max_output: 321, control: config::Control { mode: "thinking_level", levels: "low high", .. }, .. },
        provider: config::Provider { id: "test", protocol: "gemini", url: "http://127.0.0.1/proxy/v1?lang=en&alt=json", key: "test-key", .. },
        role: "", mode: 3, cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, effort: "low", .. };
    defer sync::cancel_token_release(run.cancel);
    var request = http::Request { method: "POST", .. };
    assert(model::prepare(request, run, USER, false));
    assert(request.url[..] == "http://127.0.0.1/proxy/v1/models/a%2Fb:streamGenerateContent?lang=en&alt=sse");
    assert(find(request.headers[..], "x-goog-api-key: test-key\r\n") >= 0);
    assert(find(request.headers[..], "Authorization:") < 0);
    assert(find(request.body[..], "test-key") < 0);
    assert(find(request.body[..], "parametersJsonSchema") > 0);
    assert(find(request.body[..], "\"thinkingLevel\":\"LOW\"") > 0);
    assert(find(request.body[..], "\"maxOutputTokens\":321") > 0);
    assert(find(request.body[..], "\"stream\":") < 0);
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let doc, err = json::parse(request.body, nodes, bytes);
    assert(err.len == 0 && value::is_object(doc));
    var structured = http::Request { method: "POST", .. };
    assert(model::prepare(structured, run, USER, false, false, false, "summarize", false, false, """{"type":"object"}"""));
    assert(ends_with(structured.url[..], ":generateContent?lang=en"));
    assert(find(structured.body[..], "responseJsonSchema") > 0 && find(structured.body[..], "\"tools\"") < 0);
    var standard = http::Request { .. };
    assert(model::gemini_url(standard, "", "test", false));
    assert(standard.url[..] == "https://generativelanguage.googleapis.com/v1beta/models/test:generateContent");
    for endpoint in ["https://k:a@host", "https://host/v1?%6Bey=redacted", "https://host/#frag", "https://host?key=x"] {
        var refused = http::Request { .. };
        assert(!model::gemini_url(refused, endpoint, "model", true));
    }
}

fn test_signed_parallel_functions_and_snapshot_roundtrip() {
    var run = agent::Run { owner: 1, session: "test", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { id: "test", .. }, provider: config::Provider { id: "p", protocol: "gemini", .. },
        role: "", mode: 3, cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    var reply = model::Completion { .. };
    model::bind_response(reply, run);
    assert(model::delta(reply, -1, CALL) && !model::received(reply));
    assert(model::delta(reply, -1, FINISH) && !model::received(reply));
    assert(model::delta(reply, -1, TOTAL) && model::received(reply));
    assert(reply.calls.len == 2 && reply.calls[0].id.len > 0 && reply.calls[1].id[..] == "n1");
    assert(reply.input == 13 && reply.output == 10 && reply.cached == 4);
    assert(reply.thought[..] == "summary" && reply.text[..] == "looking");
    var history = str(USER);
    agent::add_assistant(history, reply);
    agent::add_result(history, reply.calls[0], "hello", 0);
    var partial = http::Request { .. };
    assert(!model::prepare(partial, run, history, false));
    agent::add_result(history, reply.calls[1], "unavailable", 1);
    var request = http::Request { .. };
    assert(model::prepare(request, run, history, false));
    assert(find(request.body[..], "private-signature") > 0);
    assert(find(request.body[..], reply.calls[0].id[..]) < 0);
    assert(find(request.body[..], "\"functionResponse\":{\"name\":\"ls\",\"id\":\"n1\",\"response\":{\"error\":") > 0);
    assert(find(request.body[..], "\"functionResponse\":{\"name\":\"read\",\"response\":{\"output\":") > 0);
    var messages: u8[>..] = [];
    var answer: u8[>..] = [];
    assert(snapshot::messages(history, messages, answer));
    assert(answer[..] == "looking");
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let list, err = json::parse(messages, nodes, bytes);
    guard list else { assert(false); return; }
    assert(err.len == 0);
    var restored: u8[>..] = [];
    json::each(list) { item => assert(store::restore(item, restored)); }
    var again = http::Request { .. };
    assert(model::prepare(again, run, restored, false) && again.body[..] == request.body[..]);
    let start = find(restored[..], "looking");
    assert(start >= 0);
    restored[start] = 'X';
    var changed = http::Request { .. };
    assert(!model::prepare(changed, run, restored, false));
    run.model.id.append("2");
    var foreign = http::Request { .. };
    assert(!model::prepare(foreign, run, history, false));
    run.provider.protocol.clear();
    run.provider.url.append("http://127.0.0.1/v1");
    var chat = http::Request { .. };
    assert(!model::prepare(chat, run, history, false));
}

fn test_invalid_or_conflicting_frames_are_not_accepted() {
    for frame in [
        """{"responseId":"a","response_id":"b"}""",
        """{"candidates":[{},{}]}""",
        """{"candidates":[{"index":1}]}""",
        """{"candidates":[{"content":{"role":"user"}}]}""",
        """{"promptFeedback":{"blockReason":"SAFETY"}}""",
        """{"candidates":[{"finishReason":"MALFORMED_FUNCTION_CALL"}]}""",
        """{"candidates":[{"content":{"parts":[{"text":"hi","functionCall":{"name":"test"}}]}}]}""",
        """{"candidates":[{"content":{"parts":[{"text":"hi","thoughtSignature":false}]}}]}""",
        """{"candidates":[{"content":{"parts":[{"functionCall":{"name":"test","args":[]}}]}}]}""",
        """{"usageMetadata":{"promptTokenCount":10,"cachedContentTokenCount":11,"totalTokenCount":10}}""",
        """{"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":5,"totalTokenCount":11}}"""
    ] {
        var reply = model::Completion { gemini_provider: "p", gemini_model: "test", .. };
        assert(!model::delta(reply, -1, frame));
        assert(!model::complete(reply));
    }
    var partial = model::Completion { gemini_provider: "p", .. };
    assert(model::delta(partial, -1, CALL));
    assert(!model::delta(partial, -1, """{"response_id":"b"}"""));
    assert(!model::complete(partial));
    model::reset_completion(partial);
    assert(model::delta(partial, -1, """{"response_id":"b","candidates":[{"content":{"parts":[{"text":"ok"}]},"finish_reason":"STOP"}],"usage_metadata":{"prompt_token_count":1,"candidates_token_count":1,"total_token_count":2}}"""));
    assert(model::complete(partial) && partial.calls.len == 0 && partial.text[..] == "ok");
}
