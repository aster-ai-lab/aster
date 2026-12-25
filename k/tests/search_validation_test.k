import std;
import json;
import sync;
import aster_core;

fn check_search_error(raw: const u8[:], expected: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let args, issue = json::parse(raw, nodes, strings);
    assert(issue.len == 0);
    var out: u8[>..] = [];
    var details: u8[>..] = [];
    assert(!webtool::search(args, sync::cancel_token_none(), out, details));
    assert(out[..] == expected && details.len == 0);
}

fn test_invalid_query_errors_precede_transport_settings() {
    check_search_error("""{"proxy":"invalid"}""", "query parameter is required");
    check_search_error("""{"query":false,"proxy":"invalid"}""", "query parameter is required");
    check_search_error("""{"query":"  ","proxy":"invalid"}""", "query must not be empty");
    check_search_error("""{"query":"https://?fixture=discard#fragment","proxy":"invalid","full_text_bytes":7}""",
                       "query must not be empty after URL sanitization");
}

fn test_search_budget_error_precedes_proxy_validation() {
    check_search_error("""{"query":"catalog","proxy":"invalid","full_text_bytes":7}""",
                       "full_text_bytes must be an integer between 512 and 32768");
    check_search_error("""{"query":"catalog","proxy":"invalid","full_text_bytes":512}""",
                       "proxy must include a supported scheme, host, and port");
}

fn test_dispatch_rejects_search_budget_before_lookup() {
    for input in ["7", "32769", "512", "32768", "null", "false", "\"private\"", "512.5"] {
        let raw = str("{\"query\":\"catalog\",\"full_text_bytes\":", input, "}");
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let args, issue = json::parse(raw, nodes, strings);
        assert(issue.len == 0);
        var out: u8[>..] = [];
        let valid = input == "512" || input == "32768";
        assert(webtool::search_budget(args, out) == valid);
        if valid { assert(out.len == 0); continue; }
        assert(starts_with(out, "Invalid arguments for tool 'web_search': /full_text_bytes: "));
        assert(ends_with(out, " [permanent - change the arguments before retrying]"));
        if input == "7" { assert(find(out, "7 is less than the minimum of 512") >= 0); }
        if input == "32769" { assert(find(out, "32769 is greater than the maximum of 32768") >= 0); }
        assert(find(out, "private") < 0);
    }
}
