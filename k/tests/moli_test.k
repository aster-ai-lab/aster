import aster_core;
import aster_web;
import json;
import std;
import os;
import aster_moli;
import aster_office;
import aster_os;
import archive.tar;
import archive.zip;
import compress.gzip;
import sync;
import time;

fn test_moli_release_targets_and_sidecars() {
    for system in ["darwin", "linux", "windows"] {
        for arch in ["arm64", "amd64"] {
            let platform = moli::target_for(system, arch, false);
            assert(moli::pinned(platform).len == 64);
            assert(moli::pin("1.1.1", platform, "")[..] == moli::pinned(platform));
            assert(moli::pin("1.1.2", platform, "").len == 0);
        }
    }
    assert(moli::target_for("linux", "amd64", true).len == 0);
    assert(moli::target_for("linux", "other", false).len == 0);
    assert(!moli::valid_version("..") && !moli::valid_version("../dir"));
    assert(moli::version(" v1.1.1 ") == "1.1.1");
    var root: u8[>..] = [];
    assert(create_temp_dir("moli-probe", root));
    defer remove_dir_all(root);
    let cli = str(root[..], "/bin/aster");
    let packaged = str(root[..], "/bin/moli/", moli::binary_name());
    assert(make_dir_all(str(root[..], "/bin/moli")));
    assert(write_file(packaged, "fixture") && chmod(packaged, 448));
    assert(moli::layout(cli)[..] == packaged[..]);
}

fn test_moli_pinned_archive_receipt_and_lock() {
    var root: u8[>..] = [];
    assert(create_temp_dir("moli-cache", root));
    defer remove_dir_all(root);
    let platform = moli::target();
    let dir = str(root[..], "/", moli::VERSION, "/", platform[..]);
    assert(moli::prepare(root) && moli::prepare(str(root[..], "/", moli::VERSION)) && moli::prepare(dir));
    var tarball: u8[>..] = [];
    assert(tar::add_file(tarball, "fixture/moli", "fixture"));
    tar::finish(tarball);
    var gz: u8[>..] = [];
    assert(gzip::compress(tarball, 6, gz));
    var zipfile = zip::Writer { .. };
    assert(zip::writer_add_stored(zipfile, "fixture/moli.exe", "fixture"));
    var zipped: u8[>..] = [];
    zip::writer_finish(zipfile, zipped);
    var extracted: u8[>..] = [];
    assert(moli::extract(gz, false, extracted) && extracted[..] == "fixture");
    extracted.clear();
    assert(moli::extract(zipped, true, extracted) && extracted[..] == "fixture");
    var invalid: u8[>..] = [];
    assert(tar::add_file(invalid, "bin/moli", "first") && tar::add_file(invalid, "moli", "second"));
    tar::finish(invalid);
    var duplicate: u8[>..] = [];
    assert(gzip::compress(invalid, 6, duplicate));
    extracted.clear();
    assert(!moli::extract(duplicate, false, extracted) && extracted.len == 0);
    if platform.len == 0 { return; }
    let raw = if moli::windows() { zipped[..] } else { gz[..] };
    let expected = moli::digest(raw);
    let token = sync::cancel_token_none();
    let handle = moli::acquire(root, time::monotonic_ns() + 1000000000, token);
    assert(handle != 0);
    defer filelock::release(handle);
    assert(moli::acquire(root, time::monotonic_ns() + 10000000, token) == 0);
    assert(!moli::publish(dir, moli::VERSION, platform, "wrong", raw));
    assert(moli::publish(dir, moli::VERSION, platform, expected, raw));
    assert(moli::cached(dir, moli::VERSION, platform, expected));
    assert(!moli::cached(dir, "other", platform, expected));
    let file = str(dir[..], "/", moli::binary_name());
    assert(write_file(file, "modified"));
    assert(!moli::cached(dir, moli::VERSION, platform, expected));
    let options = moli::Options { browser_path: file[..], auto_download_moli: false, .. };
    var resolved: u8[>..] = [];
    assert(moli::ensure(options, 1000, token, resolved) && resolved[..] == file[..]);
}

fn test_moli_cancel_and_explicit_failure() {
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var root: u8[>..] = [];
    assert(create_temp_dir("moli-explicit", root));
    defer remove_dir_all(root);
    let file = str(root[..], "/", moli::binary_name());
    let options = moli::Options { browser_path: file[..], auto_download_moli: false, .. };
    var out: u8[>..] = [];
    assert(!moli::ensure(options, 1000, token, out) && out.len == 0);
    assert(write_file(file, "fixture") && chmod(file, 448));
    sync::cancel_token_cancel(token);
    assert(!moli::ensure(options, 1000, token, out) && out.len == 0);
    assert(moli::ensure(options, 1000, sync::cancel_token_none(), out) && out[..] == file[..]);
    assert(moli::pin("1.1.1", "aarch64-apple-darwin", "123").len == 0);
    assert(moli::cache_root("../relative").len == 0);
}

fn test_moli_zip_does_not_relax_office_xml_validation() {
    for xml in ["<Types/>", "<!DOCTYPE Types><Types/>", "<!ENTITY x 'y'><Types/>"] {
        var zipfile = zip::Writer { .. };
        assert(zip::writer_add_stored(zipfile, "[Content_Types].xml", xml));
        assert(zip::writer_add_stored(zipfile, "_rels/.rels", "<Relationships/>"));
        var data: u8[>..] = [];
        zip::writer_finish(zipfile, data);
        var generic = opc::Book { .. };
        assert(opc::open_archive(data, generic, data.len, 512));
        var small = opc::Book { .. };
        assert(!opc::open_archive(data, small, data.len - 1, 512));
        var inflated = opc::Book { .. };
        assert(!opc::open_archive(data, inflated, data.len, 1));
        var office = opc::Book { .. };
        assert(opc::open(data, office) == (xml == "<Types/>"));
    }
}

fn test_moli_renderer_host_boundary() {
    for url in ["http://127.0.0.1:4321/fixture", "https://127.0.0.1/", "file:///etc/hosts", "https://invalid.local/", "https://user@example.com/"] {
        var args: u8[>..] = [];
        assert(!moli::arguments(moli::Request { address: url, .. }, args));
    }
    for url in ["http://127.0.0.1:80/", "http://127.0.0.1:65536/", "http://127.0.0.1:8888@evil.test/", "http://127.0.0.1:8080/a\0b"] {
        assert(!moli::local_origin(url));
    }
    var local: u8[>..] = [];
    assert(moli::arguments(moli::Request { address: "http://127.0.0.1:4321/fixture", allow_loopback: true, .. }, local));
    let endpoint = "https://example.com/";
    for wait in ["load", "domcontentloaded", "networkidle", "selector", "delay"] {
        var args: u8[>..] = [];
        let req = moli::Request { address: endpoint, wait: wait, selector: if wait == "selector" { "#ready" } else { "" },
            delay_ms: if wait == "delay" { 20 } else { 0 }, .. };
        assert(moli::arguments(req, args));
        assert(starts_with(args[..], "fetch\0--dump\0html\0--wait-until\0"));
        assert(ends_with(args[..], "https://example.com/\0\0"));
    }
    for selector in ["", "  ", "--timeout", "a\0b", "a\nb"] {
        var args: u8[>..] = [];
        assert(!moli::arguments(moli::Request { address: endpoint, wait: "selector", selector: selector, .. }, args));
    }
}

fn test_browser_search_engines_have_distinct_sources() {
    let raw = """{"engines":["google","g","bing_browser","brave_browser","baidu","bing","brave"]}""";
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let root, err = json::parse(raw, nodes, bytes);
    var plan: u8[>..] = [];
    assert(err.len == 0 && webtool::search_plan(json::member(root, "engines"), plan));
    assert(plan[..] == "g bing_browser brave_browser baidu bing brave");
    assert(web::source_index("bing_browser") != web::source_index("bing"));
    assert(web::source_index("brave_browser") != web::source_index("brave"));
}

fn test_moli_rendered_engine_cards() {
    let samples: const u8[:][4] = [
        """<div class="g"><a href="https://example.org/docs?t=HIDDEN"><span>crumb</span><h3>Stone</h3></a><div data-sncf="1">Tulip</div></div>""",
        """<div class="result"><h3><a href="https://example.org/docs">Stone</a></h3><div class="c-abstract">Tulip</div></div>""",
        """<li class="b_algo"><h2><a href="https://www.bing.com/ck/a?x=7&amp;u=a1aHR0cHM6Ly9leGFtcGxlLm9yZy9kb2Nz">Stone</a></h2><p>Tulip</p></li>""",
        """<div class="snippet" data-type="web"><a href="https://example.org/docs"><span class="search-snippet-title">Stone</span></a><div class="snippet-description">Tulip</div></div>"""
    ];
    for engine,i in ["g", "baidu", "bing_browser", "brave_browser"] {
        var hits = web::Hits { plain: false, limit: 4, .. };
        assert(web::html_results(engine, samples[i], hits));
        assert(hits.count == 1 && find(hits.body, "example.org/docs") > 0);
        assert(find(hits.body, "Stone") > 0 && find(hits.body, "Tulip") > 0);
        assert(find(hits.body, "HIDDEN") < 0 && find(hits.body, "crumb") < 0);
        var empty = web::Hits { plain: false, limit: 4, .. };
        assert(!web::html_results(engine, """<a href="https://example.org/">Login</a>""", empty));
    }
    assert(web::bing_link("https://bing.com/ck/a?u=a1!!").len == 0);
}

fn test_moli_search_host_authority() {
    let body = """
    search { timeout = 18 health { max_failures = 4 } headless {
      backend = "moli" browser_path = "/opt/moli" max_tabs = 2
      auto_download_moli = false moli_version = "1.1.1" moli_download_timeout_secs = 45
      moli_cache_dir = "/var/cache/moli" proxy_url = "http://127.0.0.1:7890"
      launch_args = ["--disable-gpu"]
    } engine { duckduckgo { enabled = true } } }
    """;
    var cat = config::Catalog { .. };
    if !moli::windows() {
        assert(config::parse(body, cat, true));
        assert(!cat.headless.download && cat.headless.tabs == 2 && cat.headless.timeout_sec == 45);
        assert(cat.headless.binary[..] == "/opt/moli" && cat.headless.cache[..] == "/var/cache/moli");
        assert(cat.headless.proxy[..] == "http://127.0.0.1:7890");
    }
    var local = config::Catalog { .. };
    assert(config::parse(body, local, false));
    assert(local.withheld != 0 && local.headless.binary.len == 0 && local.headless.proxy.len == 0);
    assert(!config::parse("""search { headless { browser_path = "./moli" } }""", cat, true));
    assert(!config::parse("""search { headless { autoDownloadMoli = "maybe" } }""", cat, true));
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let args, err = json::parse("""{"query":"Synthetic","engines":"g, wiki"}""", nodes, bytes);
    assert(err.len == 0 && webtool::browser_request(args));
    var out: u8[>..] = [];
    var details: u8[>..] = [];
    let disabled = config::Headless { backend: "lightpanda", .. };
    assert(!webtool::search(args, sync::cancel_token_none(), out, details, disabled));
    assert(find(out, "not available") > 0);
}

fn test_baidu_redirects_keep_distinct_results_with_private_urls() {
    for scheme in ["http", "https"] {
        check_baidu_redirects(scheme);
    }
}

fn check_baidu_redirects(scheme: const u8[:]) {
    var html: u8[>..] = [];
    for target, i in ["PRIVATE1", "PRIVATE2", "PRIVATE1#more"] {
        let title = if i == 0 { "First" } else if i == 1 { "Second" } else { "Duplicate" };
        format(html, "<div class='result'><h3><a href=\"", scheme, "://www.baidu.com/link?url=",
               target, "\">", title, "</a></h3></div>");
    }
    var cards = web::Hits { plain: false, limit: 10, .. };
    assert(web::html_results("baidu", html, cards) && cards.count == 2);
    assert(find(cards.body, "PRIVATE") < 0);
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let raw = str("[", cards.body[..], "]");
    let rows, err = json::parse(raw, nodes, bytes);
    var rank = web::Ranking { .. };
    assert(err.len == 0 && web::merge_rows(rank, web::source_index("baidu"), rows) == 2);
    var output = web::Hits { plain: false, limit: 10, .. };
    let health = web::render_window(rank, output);
    assert(health.usable == 2 && health.hosts == 1 && output.count == 2);
    assert(find(output.body, "First") >= 0 && find(output.body, "Second") >= 0);
    assert(find(output.body, "Duplicate") < 0 && find(output.body, "PRIVATE") < 0);
    assert(find(output.body, "_redirect") < 0 && find(output.sources, "?") < 0);
}

fn test_browser_approval_policy_is_scoped_to_host_selection() {
    for selected in [false, true] {
        for automatic in [false, true] {
            assert(!policy::public_web(false, true, selected, automatic, false));
            assert(!policy::public_web(true, true, selected, automatic, true));
            assert(policy::public_web(true, false, selected, automatic, false));
            let routine = policy::public_web(true, true, selected, automatic, false);
            assert(routine == (selected && !automatic));
            let effect = if routine { 0 } else { 3 };
            assert(policy::access(0, effect, true, true) == -1);
            assert(policy::access(0, effect, false, false) == (if routine { 1 } else { 0 }));
        }
    }
}
