import std;
import json;
import text.unicode;
import aster_core;
import aster_web;

fn test_download_ranges_cover_without_overlap() {
    for size in [1, 4095, 4097, 4194304, 4194305, 9765824, 134217728, 8589934592] {
        for max_connections in 5 {
            let n = download::count(size, max_connections);
            assert(n >= 1 && n <= 4 && (max_connections == 0 || n <= max_connections));
            var cursor = 0;
            for i in n {
                let part = download::range_for(size, n, i);
                assert(part.start == cursor && part.end >= part.start && part.end < size);
                let wire = str("bytes ", part.start, "-", part.end, "/", size);
                let back = download::content_range(wire);
                assert(back.start == part.start && back.end == part.end && back.total == size);
                cursor = part.end + 1;
            }
            assert(cursor == size);
        }
    }
    for bad in ["bytes -2-1/2", "bytes 2-1/3", "bytes 0-3/3", "bytes 0-1/99999999999999", "bytes 0-1/*", "bad"] {
        assert(download::content_range(bad).total == -1);
    }
    assert(download::content_range("bytes */0").total == 0);
    assert(download::validator("ETag: W/\"weak\"\r\nLast-Modified: yesterday\r\n") == "yesterday");
    assert(download::validator("ETag: \"strong\"\r\nLast-Modified: yesterday\r\n") == "\"strong\"");
}

fn test_download_path_inference_is_single_component() {
    assert(download::filename("attachment; filename=name; filename*=UTF-8''a%20%E4%B8%AD.bin", "/file.bin")[..] == "a 中.bin");
    assert(download::filename("attachment; filename=\"a;b.bin\"", "/file.bin")[..] == "a;b.bin");
    assert(download::filename("", "/a?filename=known+file.bin")[..] == "known file.bin");
    assert(download::filename("", "/root/a%20b.bin/")[..] == "a b.bin");
    assert(download::filename("", "/")[..] == "download.bin");
    assert(download::safe_name("con.bin")[..] == "_con.bin");
    assert(download::safe_name("LPT8")[..] == "_LPT8");
    assert(download::safe_name("..")[..] == "download.bin");
    var name = str("../../");
    for _ in 120 { name.append("汉"); }
    name.append(".pdf");
    let safe = download::safe_name(name);
    assert(safe.len <= 240 && !contains(safe[..], '/') && ends_with(safe[..], ".pdf") && unicode::valid_utf8(safe));
}

fn test_download_requires_network_authority_and_valid_parameters() {
    let action = tools::action("download");
    assert(action == 3 && policy::access(3, action, false, false) == 0 && policy::access(3, action, true, true) == -1);
    for url in ["http://127.0.0.1/", "https://example.org/\r\nx: a", "http://user@example.org/", "https://10.0.0.7/",
        "https://localhost/data", "https://example.org/#foo"] { assert(!web::public_url(url)); }
    for field, i in ["\"connections\":3", "\"timeout\":3600", "\"max_bytes\":8589934592", "\"overwrite\":true", "\"connections\":0",
        "\"timeout\":3601","\"max_bytes\":-1","\"expected_sha256\":\"abc\"","\"overwrite\":42","\"file_path\":\"/home\""] {
        var nodes: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let raw = str("{\"url\":\"https://example.org/data\",", field, "}");
        let args, issue = json::parse(raw, nodes, bytes);
        assert(issue.len == 0 && webtool::download_options(args) == (i < 4));
    }
}
