import std;
import json;
import aster_core;

fn test_cursor_host_selects_only_an_origin_and_validates_credentials() {
    assert(accounts::cursor_origin("http://127.0.0.1:1717/path?value=1#part")[..] == "http://127.0.0.1:1717");
    assert(accounts::cursor_origin("https://account.example.invalid/v1")[..] == "https://account.example.invalid");
    for invalid in ["", "file:///tmp/sample", "https://a@b.example.invalid/", "http://host:99999/", "https://a\r\nx:test"] {
        assert(accounts::cursor_origin(invalid)[..] == "https://api2.cursor.sh");
    }
    assert(accounts::cursor_usable("local-fixture-token"));
    assert(accounts::cursor_usable("header.eyJleHAiOjQxMDI0NDQ4MDB9.end"));
    assert(!accounts::cursor_usable("header.eyJleHAiOjF9.end"));
    assert(!accounts::cursor_usable("header.e30.end"));
    assert(!accounts::cursor_usable("line\nbreak"));
    assert(!accounts::cursor_usable(""));
}

fn test_only_authenticated_catalog_options_become_headers() {
    var nodes: json::Node[>..] = [];
    var data: u8[>..] = [];
    let login, err = json::parse("""{"authInfo":{"userId":"sample"},"privacyCache":{"ghostMode":false}}""", nodes, data);
    assert(err.len == 0 && accounts::cursor_identity(login));
    var headers: u8[..4096] = "";
    accounts::cursor_options(login, "fixture-2", headers);
    assert(find(headers, "x-ghost-mode: false\r\n") >= 0 && find(headers, "x-cursor-client-version: fixture-2\r\n") >= 0);
    var empty: json::Node[>..] = [];
    var other: u8[>..] = [];
    let bad, issue = json::parse("""{"authInfo":{"email":" "},"privacyCache":{"ghostMode":"false"}}""", empty, other);
    assert(issue.len == 0 && !accounts::cursor_identity(bad));
    headers.clear();
    accounts::cursor_options(bad, "x\r\nanother: header", headers);
    assert(find(headers, "another") < 0 && find(headers, "x-ghost-mode: true\r\n") >= 0);
}

fn test_cursor_catalog_uses_concrete_model_and_preserves_order() {
    var catalog = config::Catalog { .. };
    let p = accounts::provider(catalog, "cursor", "http://127.0.0.1:7777", "fixture", "cursor");
    assert(p == 0);
    accounts::cursor_catalog(catalog, p, "Available models\nauto - Auto\n\x1b[33mactive\x1b[0m - Active (current, default)\nactive - Repeated\n");
    assert(catalog.models.len == 2 && catalog.preferred[..] == "cursor/active");
    assert(config::model_label(catalog, 1)[..] == "cursor · Active");
    assert(catalog.models[1].control.mode[..] == "preset");
    accounts::cursor_catalog(catalog, p, """{"models":[{"modelId":"canonical","displayModelId":" alias ","displayName":" Name "},{"modelId":"not valid"}]}""");
    assert(catalog.models.len == 3 && config::model_id(catalog, 2)[..] == "cursor/alias");
    assert(config::model_label(catalog, 2)[..] == "cursor · Name");
}

fn test_history_counts_all_messages_separately_from_turns() {
    let history = """{"role":"user","content":"a"},{"role":"assistant","content":"b"},{"role":"tool","content":"c","tool_call_id":"m"},{"role":"assistant","content":"d"}""";
    let turns, count = commands::counts(history);
    assert(turns == 1 && count == 4);
    var out: u8[>..] = [];
    var answer: u8[>..] = [];
    var reported = 0;
    assert(snapshot::project_messages(history, out, answer, reported) && reported == count);
    assert(answer[..] == "d");
    let empty, zero = commands::counts("");
    assert(empty == 0 && zero == 0);
}
