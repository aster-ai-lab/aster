import std;
import url;
import aster_core;
import aster_web;

fn test_search_query_sanitized_before_percent_encoding() {
    let raw = "compare https://query-user:query-password@example.com/release?api_key=secret#private, now";
    let want = "compare https://example.com/release, now";
    var encoded: u8[>..] = [];
    var expected: u8[>..] = [];
    url::percent_encode(want, expected);
    assert(web::encode_search(raw, encoded) && encoded[..] == expected[..]);
    assert(web::search_query(raw)[..] == want);
}

fn test_search_query_boundaries() {
    let raw = "文档 (HTTPS://a:b@Example.com/Path?key=42#frag), HTTP://user@site.org?x=y。　后续";
    assert(web::search_query(raw)[..] == "文档 (https://example.com/Path), http://site.org/　后续");
    assert(web::search_query("help https://www.google.com/search?q=abc!")[..] == "help https://www.google.com/search!");
    assert(web::search_query("C++ foo?x=5 #label")[..] == "C++ foo?x=5 #label");
    var encoded: u8[>..] = [];
    assert(!web::encode_search("https://user:pass@?a=b", encoded) && encoded.len == 0);
    assert(!web::encode_search("   ", encoded) && encoded.len == 0);
}
