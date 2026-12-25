import std;
import sync;
import time;
import http.client;
import aster_browser;
import aster_core;

fn test_debugger_is_local_and_origin_only() {
    for allowed in ["http://127.0.0.1:9222", "http://localhost/", "https://[::1]:9222/", "http://127.0.0.3:145"] {
        assert(browser::origin(allowed));
    }
    for invalid in ["", "http://0.0.0.0:9222", "http://localhost.example.org", "http://[::2]/", "https://192.168.1.1", "file:///test",
                    "http://localhost?x", "http://127.0.0.1/#", "http://example.org@localhost/", "http://localhost:66535",
                    "http://localhost:9222/profile", "http://localhost\\@example.com", "http://localhost\r\nCap:test"] {
        assert(!browser::origin(invalid));
    }
    var url = http::ParsedUrl { .. };
    assert(browser::debugger_url("ws://127.0.0.1:9222/devtools/browser/aa-bb", url));
    assert(url.path[..] == "/devtools/browser/aa-bb" && url.port == 9222);
    for invalid in ["ws://127.0.0.1:9222/devtools/browser/", "ws://example.invalid/devtools/browser/1",
                    "ws://localhost:9222/devtools/page/1", "ws://localhost/devtools/browser/a?token=x",
                    "http://127.0.0.1/devtools/browser/a", "ws://localhost@127.0.0.1/devtools/browser/1"] {
        var parsed = http::ParsedUrl { .. };
        assert(!browser::debugger_url(invalid, parsed));
    }
}

fn test_websocket_upgrade_requires_bound_key_and_supported_features() {
    let key = "dGhlIHNhbXBsZSBub25jZQ==";
    let header = "HTTP/1.1 101 Switching Protocols\r\nConnection: keep-alive, Upgrade\r\nUpgrade: WebSocket\r\n";
    let accept = "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n";
    let valid = str(header, accept, "\r\n");
    assert(browser::upgraded(valid, key));
    assert(!browser::upgraded(valid, "modified"));
    assert(!browser::upgraded(str(header, "\r\n"), key));
    assert(!browser::upgraded(str(header, accept, accept, "\r\n"), key));
    assert(!browser::upgraded(str(header, accept, "Sec-WebSocket-Extensions: permessage-deflate\r\n\r\n"), key));
    assert(!browser::upgraded(str(header, accept, "Sec-WebSocket-Protocol: custom\r\n\r\n"), key));
}

fn test_page_snapshots_require_single_monotone_answer() {
    var out: u8[>..] = [];
    assert(browser::inspect_answer("""{"count":0}""", out) == 0);
    for invalid in ["", "null", "{}", """{"count":1,"complete":true,"text":" "}""", """{"count":2,"text":"first"}"""] {
        var other: u8[>..] = [];
        assert(browser::inspect_answer(invalid, other) == -1);
    }
    assert(browser::inspect_answer("""{"count":1,"text":"温"}""", out) == 0);
    assert(browser::inspect_answer("""{"count":0}""", out) == -1);
    assert(browser::inspect_answer("""{"count":1,"text":"别"}""", out) == -1);
    assert(browser::inspect_answer("""{"count":1,"text":"温度","complete":true}""", out) == 1);
    assert(out[..] == "温度");
}

fn test_cancel_and_size_limit_precede_discovery() {
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    let until = time::monotonic_ns() + 1000000000;
    let endpoint = "http://127.0.0.1:1";
    var out: u8[>..] = [];
    var big: u8[>..] = [];
    big.resize(1048577, 'a');
    assert(!browser::quark(endpoint, big, token, until, out));
    assert(!browser::quark(endpoint, "", token, until, out));
    sync::cancel_token_cancel(token);
    assert(!browser::quark(endpoint, "unused", token, until, out));
    assert(out.len == 0);
}

fn test_synthetic_browser_model_requires_separate_import() {
    var catalog = config::Catalog { .. };
    assert(config::protocol_name("quark").len == 0);
    assert(!accounts::quark(catalog, "http://10.2.3.1:9222", true));
    assert(catalog.providers.len == 0 && catalog.models.len == 0);
    assert(accounts::quark(catalog, "http://127.0.0.1:9222", false));
    assert(catalog.providers.len == 1 && config::protocol_of(catalog.providers[0]) == "quark");
    assert(catalog.models.len == 1 && catalog.models[0].text_only && catalog.preferred[..] == "quark/kbot");
}

fn test_provider_path_versions_do_not_duplicate_endpoints() {
    var p = config::Provider { id: "local", url: "http://127.0.0.1:2345/v1", .. };
    assert(model::api_url(p, "openai", false)[..] == "http://127.0.0.1:2345/v1/chat/completions");
    assert(model::api_url(p, "anthropic", true)[..] == "http://127.0.0.1:2345/v1/models");
    p.url = "http://127.0.0.1:2345/api/paas/v4";
    assert(model::api_url(p, "glm", false)[..] == "http://127.0.0.1:2345/api/paas/v4/chat/completions");
    p.url = "http://127.0.0.1:2345/v1/responses";
    assert(model::api_url(p, "openai-responses", true)[..] == "http://127.0.0.1:2345/v1/models");
    p.url = "http://127.0.0.1:2345/v2/chat/completions";
    assert(model::api_url(p, "openai", true)[..] == "http://127.0.0.1:2345/v2/models");
}
