import std;
import channel;
import sync;
import json;
import aster_core;

fn test_artifact_scope_validation() {
    assert(artifacts::target("aster://tool-output") == 1);
    assert(artifacts::target("aster://tool-output/") == 1);
    assert(artifacts::target("aster://tool-output/shell_a-8") == 2);
    let name = artifacts::uri("bash", "abc");
    assert(name[..] == "aster://tool-output/bash/ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    assert(artifacts::target(name) == 3);
    assert(artifacts::target(name[..name.len - 1]) == 0);
    assert(artifacts::target(str(name[..name.len - 1], "D")) == 0);
    assert(artifacts::target(str(name[..], "/")) == 0);
    assert(artifacts::target("aster://tool-output//") == 0);
    assert(artifacts::target("aster://tool-output/../secrets") == 0);
    assert(artifacts::target("aster://tool-output/工具") == 0);
    assert(artifacts::target("aster://tool-output/bash?secret") == 0);
    assert(artifacts::target("aster://tool-outputX") == 0);
    assert(artifacts::target("file:///tmp") == 0);
}

fn test_artifact_integrity_retention_and_capacity() {
    var bag = artifacts::Bag { .. };
    let name = artifacts::uri("bash", "abc");
    var source = str("{\"retained_artifact_uris\":[\"", name[..], "\"],\"artifacts\":[");
    let prefix = str("{\"artifact_uri\":\"", name[..], "\",\"artifact_id\":\"", artifacts::identifier(name)[..],
        "\",\"tool_name\":\"bash\",\"original_bytes\":3,\"shown_bytes\":0,\"content\":");
    let input = str(source[..], prefix[..], "\"abc\"}]}");
    assert(artifacts::load(input, bag));
    assert(bag.live == 1 && bag.used == 3 && bag.entries[0].pinned);
    assert(artifacts::add(bag, "bash", name, "abc", 0, false, false));
    assert(!artifacts::add(bag, "bash", name, "abd", 0, false, false));
    for invalid in ["\"abd\"", "\"ab\"", "null", "1", "[]"] {
        var bad = artifacts::Bag { .. };
        assert(!artifacts::load(str(source[..], prefix[..], invalid, "}]}"), bad));
    }
    var twice = artifacts::Bag { .. };
    assert(!artifacts::load(str(source[..], prefix[..], "\"abc\"},", prefix[..], "\"abc\"}]}"), twice));
    for i in 256 {
        let bytes = str("value-", i);
        let key = artifacts::uri("bash", bytes);
        assert(artifacts::add(bag, "bash", key, bytes, 0, false, false));
    }
    assert(!bag.entries[0].evicted && bag.entries[1].evicted && !bag.entries[2].evicted && bag.live == 256);
    var encoded: u8[>..] = [];
    artifacts::array_json(bag, encoded);
    var copy_bag = artifacts::Bag { .. };
    assert(artifacts::load(str(source[..source.len - 1], encoded[..], "}"), copy_bag));
    assert(copy_bag.live == bag.live && copy_bag.used == bag.used && copy_bag.entries[0].pinned);
    assert(policy::room_for_output(255, 16777215, 1));
    assert(!policy::room_for_output(256, 0, 0));
    assert(!policy::room_for_output(0, 1, 16777216));
    assert(!policy::room_for_output(0, 0, -1));
}

fn test_artifact_intent_grep_bm25_and_reopen() {
    var run = agent::Run { owner: 1, session: "sample", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3,
        cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 },
        outputs: channel::open_bytes(1, store::MAX_HISTORY), output_lock: sync::mutex_new(), .. };
    defer { sync::cancel_token_release(run.cancel); sync::mutex_free(run.output_lock); channel::release(run.outputs); }
    var output: u8[>..] = [];
    for i in 701 {
        if i == 75 { output.append("anchor=birch-209\n"); }
        else if i == 400 { output.append("window=jacaranda-281\n"); }
        else { format(output, "packet number ", i, " collected successfully\n"); }
    }
    let expected = artifacts::uri("bash", output);
    artifact_view::filter(run, "bash", "jacaranda", output);
    assert(output.len <= 16384 && find(output, expected) > 0 && find(output, "jacaranda-281") > 0);
    assert(find(output, "birch-209") < 0);
    var serial = str("{\"artifacts\":");
    assert(artifacts::snapshot_array(run, serial));
    serial.push('}');
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, issue = json::parse(serial, nodes, decoded);
    assert(issue.len == 0);
    channel::release(run.outputs);
    run.outputs = channel::open_bytes(1, store::MAX_HISTORY);
    var empty: u8[>..] = [];
    assert(!artifact_view::read(run, expected, null, empty));
    assert(artifacts::restore(root, run.outputs));
    var anchor_table: json::Node[>..] = [];
    var anchor_bytes: u8[>..] = [];
    let anchored, error = json::parse("""{"mode":"grep","query":"^anchor=birch-[0-9]+$"}""", anchor_table, anchor_bytes);
    assert(error.len == 0);
    var exact: u8[>..] = [];
    assert(artifact_view::search(run, "aster://tool-output/bash", anchored, exact));
    assert(find(exact, "birch-209") >= 0 && find(exact, "jacaranda") < 0);
    for mode in ["grep", "bm25", "read"] {
        var table: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let req = str("{\"mode\":\"", mode, "\",\"query\":\"anchor\",\"offset\":75,\"limit\":1,\"context\":0}");
        let args, parse_error = json::parse(req, table, strings);
        assert(parse_error.len == 0);
        var out: u8[>..] = [];
        if mode == "read" { assert(artifact_view::read(run, expected, args, out)); }
        else { assert(artifact_view::search(run, "aster://tool-output/bash", args, out)); }
        assert(find(out, "birch-209") >= 0 && find(out, "jacaranda-281") < 0);
    }
}

fn test_artifact_fallback_and_fenced_blocks() {
    var idx = retrieval::Index { chunks: [], paths: [], texts: [], terms: [], vectors: [], owner: [], fingerprint: [], generation: [], .. };
    var source: u8[>..] = [];
    for _ in 38 { source.append("first lines\n"); }
    source.append("~~~txt\n");
    for _ in 46 { source.append("漩涡星系\n"); }
    source.append("<<<%%%>>>\n~~~\n");
    artifact_rank::chunks(idx, "log", source);
    assert(idx.chunks.len == 2);
    var hits: retrieval::Rank[>..] = [];
    assert(artifact_rank::rank(idx, "%%%", hits) == "trigram" && hits.len == 1 && hits[0].doc == 1);
    var no_hits: retrieval::Rank[>..] = [];
    assert(artifact_rank::rank(idx, "zzz", no_hits) == "fallback_head_tail" && no_hits.len == 0);
    var fuzzy_hits: retrieval::Rank[>..] = [];
    assert(artifact_rank::rank(idx, "fst", fuzzy_hits) == "fuzzy" && fuzzy_hits.len == 1);
    var preview: u8[>..] = [];
    assert(artifact_rank::preview("六七八九十一二三", preview, 4, 7) == 9);
    assert(starts_with(preview, "六") && ends_with(preview, "二三"));
}

fn test_listing_cursor_and_patterns() {
    assert(listing::glob_path("**/*.k", "a/b/c.k"));
    assert(listing::glob_path("**/*.k", "c.k"));
    assert(!listing::glob_path("*.k", "a/b/c.k"));
    assert(!listing::glob_path("a/?.k", "a/bb.k"));
    assert(listing::glob_path("x/*/*.k", "x/a/c.k"));
    for input in ["""{"limit":0}""", """{"cursor":"-1"}""", """{"cursor":"-"}""", """{"cursor":-5}"""] {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let node, err = json::parse(input, nodes, buf);
        var page = listing::Window { .. };
        var reason: u8[>..] = [];
        assert(err.len == 0 && !listing::page(node, page, reason) && reason.len > 0);
    }
    assert(!policy::on_page(10, 8, 2) && policy::on_page(9,8,2));
}
