import std;
import json;
import aster_core;

fn test_event_stream_same_origin() {
    let base = "https://a.invalid/v1/sse";
    var out: u8[>..] = [];
    assert(bridge_http::same_origin(base, "/messages?ticket=1", out));
    assert(out[..] == "https://a.invalid/messages?ticket=1");
    assert(bridge_http::same_origin(base, "https://A.invalid:443/next", out));
    for endpoint in [
        "http://a.invalid/messages", "https://a.invalid:444/messages", "//b.invalid/messages",
        "https://a.invalid.example/", "https://user@a.invalid/path", "/fragments#x", "/bad\\path",
        "https://a.invalid/\r\nInjected: yes"
    ] {
        var resolved: u8[>..] = [];
        assert(!bridge_http::same_origin(base, endpoint, resolved));
    }
    assert(bridge_http::token_ok("abc:23"));
    assert(!bridge_http::token_ok(""));
    assert(!bridge_http::token_ok("abc\r\nOther: header"));
}

fn test_connector_headers_and_arguments() {
    for entry, i in [
        """[{"name":"a","type":"sse","url":"https://a.invalid/network","headers":[{"name":"X-Trusted","value":"yes"}]}]""",
        """[{"name":"b","command":"tool","args":["--safe"],"env":[{"name":"TAG","value":"main"}]}]""",
        """[{"name":"c","type":"http","url":"http://a.invalid/path","_meta":{"aster/toolTimeoutSecs":1}}]""",
        """[{"name":"a","command":"tool"},{"name":"a","command":"other"}]""",
        """[{"name":"a","command":"tool","args":[42]}]""",
        """[{"name":"a","command":"tool","env":[{"name":"9x","value":"bad"}]}]""",
        """[{"name":"a","type":"api","command":"tool"}]""",
        """[{"name":"a","type":"http","url":"https://a.invalid","command":"tool"}]""",
        """[{"name":"a","type":"http","url":"https://a.invalid","_meta":{"aster/toolTimeoutSecs":0}}]""",
        """[{"name":"a","type":"http","url":"https://a.invalid","headers":[{"name":"X","value":"\nInjected"}]}]""",
        """[{"name":"a","type":"http","url":"https://a.invalid","headers":[{"name":"X","value":"one"},{"name":"x","value":"two"}]}]""",
        """[{"name":"foo__bar","command":"tool"}]"""
    ] {
        var nodes: json::Node[>..] = [];
        var data: u8[>..] = [];
        var peers: connector::Declaration[>..] = [];
        let items, err = json::parse(entry, nodes, data);
        assert(err.len == 0 && connector::session(items, peers) == (i < 3));
        if i < 3 { assert(peers.len == 1); }
        for peer in peers {
            assert(peer.host);
            if i == 0 { assert(peer.legacy && peer.headers == "X-Trusted: yes\r\n"); }
            if i == 2 { assert(!peer.legacy && peer.timeout == 1); }
        }
    }
    for name in ["Host", "Connection", "content-lEngth", "MCP-session-Id", "Accept", "Trailer", "TE", "X:Y", "X Y"] {
        var items: connector::Pair[>..] = [];
        assert(!connector::add_pair(items, name, "any", true));
    }
}

fn test_cleanup_scope() {
    for other in ["../other/a/file", "../../private/a/file", "../private/", "../private/file",
            "../private/x/..", "../private/x/*", "../private/x/../x/item", "../private/x/a*b"] {
        assert(!shell_risk::private_cleanup("/tmp/work", "/tmp/private", other));
    }
    assert(!shell_risk::private_cleanup("/tmp/work", "/else/private", "../private/x/item"));
    assert(!shell_risk::private_cleanup("/tmp/work", "/tmp/work", "../work/x/item"));
}
