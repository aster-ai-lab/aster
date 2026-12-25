import std;
import json;
import sync;
import text.unicode;
import aster_core;
import aster_web;

fn test_remote_credential_redaction_and_pagination() {
    let raw = "origin\thttps://fixture:PRIVATE@example.invalid/repo?key=SECRET#TRACE (fetch)\nother\tssh://git:PRIVATE@example.invalid/next?value=SECRET (push)\n";
    var text: u8[>..] = [];
    assert(gitview::rows("remote", listing::Window { limit: 1, .. }, raw, "", text));
    assert(find(text, "https://example.invalid/repo (fetch)") > 0 && find(text, "cursor=1") > 0);
    for token in ["PRIVATE", "SECRET", "TRACE", "fixture", "other"] { assert(find(text, token) < 0); }
    var second: u8[>..] = [];
    assert(gitview::rows("remote", listing::Window { .. }, raw, "other", second));
    assert(second[..] == "Remotes:\nother\tssh://git@example.invalid/next (push)");
    assert(gitview::remote_url("git@example.invalid:repo.git")[..] == "git@example.invalid:repo.git");
    assert(gitview::remote_url("https://private@@example.invalid/path?")[..] == "https://example.invalid/path");
}

fn test_git_page_bounds_and_unicode() {
    var body: u8[>..] = [];
    for _ in 100 { body.append("读"); }
    for opts, i in ["""{"max_bytes":256}""", """{"max_bytes":255}""", """{"byte_offset":2}""", """{"byte_offset":255}"""] {
        var table: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let args, err = json::parse(opts, table, strings);
        assert(err.len == 0);
        var out: u8[>..] = [];
        assert(gitview::diff(args, body, out) == (i == 0 || i == 3));
        assert(unicode::valid_utf8(out));
        if i == 0 { assert(find(out, "byte_offset=255") > 0); }
        if i == 3 { assert(out.len == 45); }
    }
    let paths = "worktree /tmp/repo one\0HEAD hash\0branch refs/heads/tree-a\0\0worktree /tmp/repo two\0detached\0\0";
    assert(gitview::worktrees(paths)[..] == "  /tmp/repo one [tree-a]\0  /tmp/repo two (detached)\0");
    assert(gitops::reference("HEAD~1") && !gitops::reference("--help") && !gitops::reference("unsafe..branch"));
}

fn test_search_proxy_endpoint_and_origin() {
    for input in ["127.0.0.1:6000", "http://proxy.local:80", "socks5://[::1]:8080", "socks5://proxy.example:1080"] {
        var valid = search_proxy::Endpoint { .. };
        assert(search_proxy::parse(input, valid) && (valid.socks == starts_with(input, "socks5:")));
    }
    for input in ["", "http://", "http://foo", "http://user:token@foo:81", "a:0", "a:65536", "[]:7", "socks://proxy:40",
        "https://example.org:8443", "http://bad..label:80", "a:80/", "a:80?para", "a:80\r\nHeader:x", "host:+81"] {
        var invalid = search_proxy::Endpoint { .. };
        assert(!search_proxy::parse(input, invalid));
    }
    assert(search_proxy::allowed("en.wikipedia.org") && !search_proxy::allowed("en.wikipedia.org.other"));
    assert(!search_proxy::allowed("localhost") && !search_proxy::allowed("127.0.0.1"));
}

fn test_html_result_parsers_and_redaction() {
    for engine, i in ["ddg", "brave", "so360", "sogou"] {
        let cards: const u8[:][4] = [
            """<div class="result"><h2 class="result__title"><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fdocs%3Ftoken%3DHIDDEN">Stone</a></h2><a class="result__snippet">Tulip</a></div>""",
            """<div class='snippet' data-type="web"><a href="https://example.org/docs?key=HIDDEN"><span class="search-snippet-title">Stone</span></a><div class='snippet-description'>Tulip</div></div>""",
            """<li class="res-list"><h3><a href="https://www.so.com/link" data-mdurl="https://example.org/docs#HIDDEN">Stone</a></h3><p class="res-desc">Tulip</p></li>""",
            """<div class="vrwrap"><h3><a href="https://name:HIDDEN@example.org/docs">Stone</a></h3><div class='str-text'>Tulip</div></div>"""
        ];
        var hits = web::Hits { plain: false, limit: 4, .. };
        assert(web::html_results(engine, cards[i], hits));
        assert(hits.count == 1 && find(hits.body, "Stone") > 0 && find(hits.body, "Tulip") > 0);
        assert(find(hits.body, "example.org/docs") > 0 && find(hits.body, "HIDDEN") < 0);
    }
    assert(web::source_url("https://127.0.0.1/send").len == 0);
    assert(web::source_url("https://search.brave.com/search?q=thing").len == 0);
    assert(web::clean_urls("A https://name:pass@example.org/docs?token=secret#id. B")[..] == "A https://example.org/docs. B");
}

fn test_search_result_limits_are_utf8_safe() {
    var content: u8[>..] = [];
    for _ in 400 { content.append("文字"); }
    var hits = web::Hits { limit: 2, plain: false, full_bytes: 512, .. };
    web::add(hits, "Sample", "https://example.org/item?test=OMIT", "Title", "Text", content);
    web::add(hits, "Sample", "https://example.org/item?duplicate=OMIT", "Duplicate", "Text", content);
    assert(hits.count == 1 && find(hits.body, "OMIT") < 0 && find(hits.body, "Duplicate") < 0);
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let result, issue = json::parse(hits.body, nodes, strings);
    assert(issue.len == 0 && value::text(result, "full_text").len == 510);
    assert(value::number(result, "discarded_chars") == content.len - 510);
}

fn test_explicit_search_plan_is_never_silently_broadened() {
    for text, index in ["""{}""", """{"engines":" WiKi, dDG, 360,so360,, " }""",
        """{"engines":["wiki","ddg","360","DDG"]}""", """{"engines":[]}""", """{"engines":" , "}""",
        """{"engines":["wiki",2]}""", """{"engines":["bogus","bing"]}""", """{"engines":null}""",
        """{"engines":"https://secret.example/"}"""] {
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let body, issue = json::parse(text, nodes, strings);
        assert(issue.len == 0);
        var plan: u8[>..] = [];
        assert(webtool::search_plan(json::member(body, "engines"), plan) == (index < 3));
        if index == 0 { assert(plan.len == 0); }
        if index == 1 || index == 2 { assert(plan[..] == "wiki ddg 360"); }
    }
}

fn test_search_explicit_full_text_budget_rejected_before_transport() {
    let cancel = sync::cancel_token_new();
    defer sync::cancel_token_release(cancel);
    for input in ["7", "0", "511", "32769", "false", "null", "512.5", "\"512\""] {
        let raw = str("{\"query\":\"synthetic\",\"engines\":[\"wiki\"],\"full_text_bytes\":", input, "}");
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let args, error = json::parse(raw, nodes, strings);
        assert(error.len == 0);
        var out: u8[>..] = [];
        var details: u8[>..] = [];
        assert(!webtool::search(args, cancel, out, details));
        assert(starts_with(out, "full_text_bytes") && details.len == 0);
    }
}

fn test_search_reports_actual_engine_outcomes() {
    for code, index in [429, 404, 408, 503, 403, 302, 202, 200, -1, -2, -3, -4, -5] {
        let expected: const u8[:][13] = ["rate_limited", "not_found", "http_unavailable", "http_unavailable",
            "permission_denied", "http_status", "http_status", "parse", "permission_denied", "network",
            "invalid_response", "timeout", "http_decode"];
        assert(web::failure_kind(code) == expected[index]);
        var log = web::SearchLog { .. };
        log.selected.append("\"ddg\",\"wiki\"");
        web::outcome(log, "ddg", code, false, 0, 100);
        var hits = web::Hits { limit: 2, plain: false, .. };
        var failed: u8[>..] = [];
        assert(!web::search_metadata(log, hits, true, false, failed));
        assert(find(failed, "\"status\":\"failed\"") >= 0 && find(log.note, expected[index]) > 0);
        web::add(hits, "Wikipedia", "https://example.org/path?token=SECRET", "Title", "Summary");
        web::outcome(log, "wiki", 200, true, 1, 320);
        var partial: u8[>..] = [];
        assert(web::search_metadata(log, hits, true, false, partial));
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let body, issue = json::parse(partial, nodes, strings);
        assert(issue.len == 0 && value::text(body, "status") == "partial" && value::number(body, "returned_result_count") == 1);
        assert(find(partial, "SECRET") < 0 && find(partial, "\"kind\":\"success\"") > 0);
        var cancelled: u8[>..] = [];
        assert(!web::search_metadata(log, hits, true, true, cancelled));
    }
}

fn test_ranking_preserves_consensus_and_domain_quorum() {
    var r = web::Ranking { .. };
    assert(web::contribute(r, 6, 1, "http://www.EXAMPLE.org/a?token=hidden", "A", "Short"));
    assert(!web::contribute(r, 6, 2, "https://example.org/a/", "A", "Richer note"));
    assert(web::contribute(r, 1, 2, "https://example.org/a", "A title", "Short"));
    assert(web::contribute(r, 1, 1, "https://example.org/b", "B", ""));
    assert(web::contribute(r, 6, 2, "https://example.org/c", "C", ""));
    assert(web::contribute(r, 6, 3, "https://two.org/d", "D", ""));
    assert(web::contribute(r, 6, 4, "https://three.org/e", "E", ""));
    assert(!web::contribute(r, 6, 5, "file:///etc/hosts", "Omit", ""));
    web::rank(r);
    assert(r.rows.len == 5 && r.rows[0].sources == 2 && r.rows[0].score > 1.9);
    assert(web::part(r.text, r.rows[0].link) == "https://example.org/a");
    assert(web::part(r.text, r.rows[0].content) == "Richer note");
    assert(web::source_names(r.rows[0], false)[..] == "\"Bing\",\"Wikipedia\"");
    var chosen: i64[>..] = [];
    let pool = web::choose(r.rows, 3, chosen);
    assert(pool.usable == 5 && pool.hosts == 3 && pool.engines == 2 && pool.consensus == 1);
    assert(chosen.len == 3 && chosen[0] == 0 && chosen[1] == 3 && chosen[2] == 4);
    assert(web::deficit(web::observe(r.rows, chosen), 3) == 0);
    assert(web::deficit(pool, 8) == 0 && find(r.text, "hidden") < 0);
}

fn test_sparse_pool_keeps_rank_when_no_better_window_exists() {
    var ranking = web::Ranking { .. };
    for i in 10 {
        assert(web::contribute(ranking, 4, i+1, str("https://www.example.org/", i), "Entry", ""));
    }
    web::rank(ranking);
    var selected: i64[>..] = [];
    let health = web::choose(ranking.rows, 8, selected);
    assert(health.hosts == 1 && health.engines == 1 && health.usable == 10);
    assert(web::deficit(health, 8) == 3 && selected.len == 8);
    for n,i in selected { assert(n == i); }
}
