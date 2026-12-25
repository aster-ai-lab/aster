import std;
import json;
import sync;
import aster_core;
import aster_web;

fn test_lsp_position_and_uri() {
    let text = "A中🍁ßZ\r\nother\n";
    assert(intelligence::valid_position(text, 0, 0));
    assert(intelligence::valid_position(text, 0, 2));
    assert(!intelligence::valid_position(text, 0, 3));
    assert(intelligence::valid_position(text, 0, 4));
    assert(intelligence::valid_position(text, 0, 6));
    assert(!intelligence::valid_position(text, 0, 7));
    assert(intelligence::valid_position(text, 1, 5));
    assert(intelligence::valid_position(text, 2, 0));
    assert(!intelligence::valid_position(text, 3, 0));
    assert(!intelligence::valid_position(text, -1, 0));
    assert(intelligence::uri("/a b/c#d.k")[..] == "file:///a%20b/c%23d.k");
    assert(intelligence::uri("C:\\test\\a b.c")[..] == "file:///C:/test/a%20b.c");
    assert(intelligence::uri("/a%20.k")[..] == "file:///a%2520.k");
    assert(intelligence::language("note.h") == "c");
    assert(intelligence::language("a.d.ts") == "typescript");
    assert(intelligence::language("a.mts") == "typescript");
    assert(intelligence::language("a.cts") == "typescript");
    assert(intelligence::language("a.jsx") == "javascriptreact");
    assert(intelligence::language("a.tsx") == "typescriptreact");
    assert(intelligence::language("a.cjs") == "javascript");
    assert(intelligence::language("a.mjs") == "javascript");
    assert(intelligence::language("a.ts.map").len == 0);
    assert(intelligence::language("note.py").len == 0);
}

fn test_rpc_rejects_invalid_or_ambiguous_headers() {
    assert(rpc::size("Content-Type: application/json\r\nContent-Length: 54") == 54);
    assert(rpc::size("Content-Length: 32\r\nContent-Length: 32") < 0);
    assert(rpc::size("content-length: -1") < 0);
    assert(rpc::size("content-length: 8388609") < 0);
    assert(rpc::size("content-length: 0") < 0);
}

fn test_web_admission() {
    for address in ["https://127.0.0.1/", "https://localhost/", "https://k.local/", "http://127.1",
                    "http://[::1]", "http://0.0.0.0/", "https://example.com:22/", "https://name:pass@example.com/",
                    "https://nested.example.com\\@bad.com/", "http://198.18.0.1/", "https://10.1.0.1/",
                    "http://192.168.1.1/", "http://[::ffff:127.0.0.1]/", "file:///tmp/z", "https://example.com/\r\nX: y",
                    "http://169.254.169.254", "http://[fe80::1]/", "http://test.internal", "http://a.b.lan"] {
        assert(!web::public_url(address));
    }
    for address in ["https://example.com/", "https://a.www.example.net:443?q=two%20things", "http://8.8.8.8"] {
        assert(web::public_url(address));
    }
    assert(web::synthetic("198.18.0.10") && web::synthetic("198.19.255.255"));
    assert(!web::synthetic("198.20.1.1"));
    var answers: u8[>..] = [];
    assert(!web::decode_answers("""{"Status":0,"Answer":[{"type":1,"data":"8.8.8.8"},{"type":1,"data":"127.0.0.1"}]}""", answers));
    answers.clear();
    assert(web::decode_answers("""{"Status":0,"Answer":[{"type":5,"data":"alias.net."},{"type":1,"data":"8.8.8.8"}]}""", answers));
    assert(answers[..] == "8.8.8.8\n");
    var token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    sync::cancel_token_cancel(token);
    var body: u8[>..] = [];
    assert(web::get("https://example.com/", 15000, token, body) < 0 && body.len == 0);
    assert(tools::action("web_search") == 3 && tools::action("web_fetch") == 3);
    for mode in 4 { assert(policy::access(mode, tools::action("web_search"), false, false) != 1); }
}

fn test_web_charset_and_markup() {
    var body: u8[>..] = [];
    web::extract("<HTML><head><title>private</title></head><body><!--hidden--><main><h1>A &amp; B</h1><script>hidden</script><div>one &#x1f341;</div></main><aside>ignore</aside></body></HTML>", true, true, body);
    assert(trim(body[..]) == "# A & B\none 🍁");
    body.clear();
    assert(web::window("甲🍁乙a", 1, 2, body) == 4 && body[..] == "🍁乙");
    var hits = web::Hits { limit: 3, plain: false, .. };
    assert(web::wiki_results("""{"query":{"search":[{"title":"Two steps","snippet":"<span>One</span> step."}]}}""", hits));
    assert(web::rss_results("<rss><channel><item><title>Second</title><link>https://example.org/</link><description><![CDATA[Hello!]]></description></item><item><title>Unsafe</title><link>http://127.0.0.1/</link></item></channel></rss>", hits));
    assert(hits.count == 2);
    assert(find(hits.body[..], "One step.") >= 0 && find(hits.body[..], "Two_steps") >= 0 && find(hits.body[..], "Unsafe") == -1);
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let wrapped = str("[", hits.body[..], "]");
    let data, err = json::parse(wrapped, nodes, strings);
    assert(err.len == 0 && value::is_array(data));
}
