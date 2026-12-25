import std;
import os;
import json;
import hash;
import sync;
import channel;
import aster_core;
import aster_vec;

fn test_retention_admission_is_closed_for_untrusted_config_and_replay() {
    var config = config::Catalog { .. };
    let disabled = "memory { llm_extraction=false llm_extraction_max_items=45 llmExtractionMaxInputChars=0 }";
    assert(config::parse(disabled, config, false));
    assert(config.memory.extract && config.memory.max_items == 5);
    assert(config::parse(disabled, config, true));
    assert(!config.memory.extract && config.memory.max_items == 10 && config.memory.max_chars == 1);
    assert(!config::parse("memory {llmExtraction=perhaps}", config, true));
    assert(!config::parse("memory {llm_extraction_max_items=-2}", config, true));
    for flags in 64 {
        let a = (flags & 1) != 0;
        let b = (flags & 2) != 0;
        let c = (flags & 4) != 0;
        let d = (flags & 8) != 0;
        let e = (flags & 16) != 0;
        let f = (flags & 32) != 0;
        assert(policy::retain_turn(a,b,c,d,e,f) == (flags == 31));
        for n in -1..12 {
            assert(policy::retain_item(a,b,c,d,n,f) == (a && b && !c && d && n >= 1 && n <= 10 && !f));
        }
    }
}

fn test_retention_filters_pasted_secrets_without_blocking_task_words() {
    for secret in ["API_KEY = example-only", "use Bearer ABCDEFGHIL", "sk-dummyexample", "私有 ghp_dummyexample",
        "session {\"token\":\"eight-characters\"}", "password is synthetic123"] { assert(retention::sensitive(secret)); }
    assert(!retention::sensitive("The task-specific workflow has two token budgets."));
    assert(!retention::sensitive("Use the workspace as the project root."));
}

fn test_retention_admits_supported_evidence_but_excludes_unknown_sources() {
    let input = """{"content":"Use the project root as workspace.","scope":"workspace","source":"project_fact","memory_type":"semantic","reason":"A stable project-wide default.","evidence":"project root","importance":0.70,"confidence":0.75,"tags":["workspace","ghp_dummyexample"]}""";
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let item, err = json::parse(input, nodes, decoded);
    assert(err.len == 0);
    var raw: u8[>..] = [];
    let evidence = "Always use the project root.";
    let stamp = "2026-04-01T10:13:03Z";
    assert(!retention::packet(item, "/x", "s", "other", stamp, 2, false, raw));
    assert(!retention::packet(item, "/x", "s", evidence, stamp, 2, true, raw));
    assert(!retention::packet(item, "/x", "s", evidence, stamp, 0, false, raw));
    assert(raw.len == 0 && retention::packet(item, "/x", "s", evidence, stamp, 1, false, raw));
    assert(find(raw, "ghp_dummy") < 0 && find(raw, "project root") >= 0);
    assert(!retention::matches_source("preference", "procedural"));
    assert(!retention::matches_source("answer", "semantic"));
}

fn test_retention_commit_and_cancellation_have_one_winner() {
    for first in [true, false] {
        let token = sync::cancel_token_new();
        defer sync::cancel_token_release(token);
        let gate = sync::atomic_i64_new();
        defer sync::atomic_i64_free(gate);
        if first { assert(retention::cancel(gate, token)); }
        assert(sync::atomic_i64_cas(gate, 0, 1) == !first);
        assert(!retention::cancel(gate, token));
        assert(sync::cancel_token_is_canceled(token) == first);
    }
}

fn test_memory_delta_is_bound_to_an_earlier_checkpoint() {
    var c = avec::Collection { revision: 7, generation: 3, base_crc: 3999999999, base_revision: 7, base_items: 2, .. };
    var old = avec::Document { dirty: true, .. };
    old.id.append("old");
    var next = avec::Document { active: true, dirty: true, .. };
    next.id.append("new");
    next.content = avec::put(c, "changed");
    assert(avec::add_document(c, old) && avec::add_document(c, next));
    assert(avec::can_delta(c));
    let encoded = avec::delta(c);
    var layer = avec::Layer { .. };
    assert(!avec::inspect_layer(encoded, 3, hash::crc32(encoded), layer));
    assert(!avec::inspect_layer(encoded, 4, -1, layer));
    assert(avec::inspect_layer(encoded, 4, hash::crc32(encoded), layer));
    assert(layer.parent == 3 && layer.checksum == 3999999999 && layer.revision == 8);
    var restored = avec::Collection { .. };
    old.active = true;
    assert(avec::add_document(restored, old));
    assert(avec::apply_layer(restored, encoded[layer.start..layer.end], true));
    assert(restored.docs.len == 2 && !restored.docs[0].active && restored.docs[1].active);
    assert(avec::field(restored, restored.docs[1].content) == "changed");
    c.revision++;
    assert(!avec::can_delta(c));
    c.revision--;
    c.generation = 31;
    assert(!avec::can_delta(c));
}

fn test_memory_accepts_only_committed_wal_bytes() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-wal-cut-", dir));
    defer os::remove_dir_all(dir);
    let file = config::join_path(dir, "test-log");
    assert(write_file(file, "bodyuncommitted"));
    var out: u8[>..] = [];
    assert(memory::committed_wal(file, 4, out) && out[..] == "body");
    var short: u8[>..] = [];
    assert(!memory::committed_wal(file, 56, short));
}

fn test_retention_excludes_superseded_and_tombstoned_records_from_model_context() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-history-status-", dir));
    defer os::remove_dir_all(dir);
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    let gate = sync::atomic_i64_new();
    defer sync::atomic_i64_free(gate);
    var records = str("[");
    for state, i in ["active", " SUPERSEDED ", "Tombstoned"] {
        if i > 0 { records.push(','); }
        format(records, "{\"id\":\"history-", i, "\",\"content\":\"cedar marker ", i,
            "\",\"memory_type\":\"semantic\",\"tags\":[],\"timestamp\":\"2026-01-01T00:00:00Z\",",
            "\"importance\":0.5,\"access_count\":0,\"last_accessed\":null,\"metadata\":{\"aster.memory.status\":\"", state, "\"}}");
    }
    records.push(']');
    assert(retention::commit(dir, records, token, gate));
    var recalled: u8[>..] = [];
    retention::recall(dir, "cedar", recalled);
    assert(find(recalled[..], "cedar marker 0") >= 0);
    assert(find(recalled[..], "cedar marker 1") < 0);
    assert(find(recalled[..], "cedar marker 2") < 0);
    let all = memory::execute(dir, """{"operation":"list","query":""}""");
    assert(find(all[..], "\"total\":3") >= 0);
}

fn test_retention_context_is_separate_from_turn_evidence() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-related-", dir));
    defer os::remove_dir_all(dir);
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    let gate = sync::atomic_i64_new();
    defer sync::atomic_i64_free(gate);
    let prompt = "Recall the workspace codename.";
    let answer = "Cedar";
    let empty = retention::extraction_input("", 3, prompt, answer);
    assert(find(empty, "already_known") < 0);
    var records = str("[");
    for text, i in ["Cedar is the \"northern\" project.", "Cedar token=synthetic12345", "Cedar obsolete", "Cedar archived", "Unrelated"] {
        if i > 0 { records.push(','); }
        let status = if i == 2 { "superseded" } else if i == 3 { "tombstoned" } else { "active" };
        format(records, "{\"id\":\"item-", i, "\",\"content\":", value::quoted(text)[..],
            ",\"memory_type\":\"semantic\",\"tags\":[],\"timestamp\":\"2026-01-01T00:00:00Z\",",
            "\"importance\":0.9,\"access_count\":0,\"last_accessed\":null,\"metadata\":{\"aster.memory.status\":\"", status, "\"}}");
    }
    records.push(']');
    assert(retention::commit(dir, records, token, gate));
    var context: u8[>..] = [];
    retention::recall(dir, str(prompt, " ", answer), context);
    let data = retention::extraction_input(context, 3, prompt, answer);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, error = json::parse(data, nodes, decoded);
    assert(error.len == 0 && value::text(root, "user") == prompt && value::text(root, "assistant") == answer);
    let notes = json::member(root, "already_known");
    assert(value::is_array(notes) && find(data, "northern") >= 0);
    for excluded in ["synthetic", "obsolete", "archived", "Unrelated"] { assert(find(data, excluded) < 0); }
    let raw = """{"content":"Cedar is the northern project.","scope":"workspace","source":"project_fact","memory_type":"semantic","reason":"A stable project-wide default.","evidence":"northern","importance":0.90,"confidence":0.95,"tags":[]}""";
    var other: json::Node[>..] = [];
    var chars: u8[>..] = [];
    let candidate, issue = json::parse(raw, other, chars);
    var out: u8[>..] = [];
    assert(issue.len == 0 && !retention::packet(candidate, "/x", "s", str(prompt, "\n", answer), "2026-01-01T00:00:00Z", 3, false, out));
}

fn test_retention_uses_turn_snapshot_without_reopening_storage() {
    let snapshot = "\"Saved fact: smoke-test releases ship on Friday.\"\n\"Other note.\"\n";
    let data = retention::extraction_input(snapshot, 2, "When do we ship?", "Friday.");
    assert(find(data, "smoke-test") >= 0 && find(data, "Other note.") >= 0);
    let malformed = "\"fact\",\"bogus\":true\n\"Cedar password=synthetic123\"\n";
    let clean = retention::extraction_input(malformed, 2, "Question", "Answer");
    assert(find(clean, "bogus") < 0 && find(clean, "synthetic") < 0);
}

fn test_retention_distinguishes_invalid_empty_and_cancelled() {
    var run = agent::Run { owner: -1, session: "sample", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { id: "test", .. }, provider: config::Provider { protocol: "responses", url: "http://127.0.0.1/v1", .. },
        role: "", mode: 3, cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    let gate = sync::atomic_i64_new();
    defer sync::atomic_i64_free(gate);
    for bad in ["not JSON", "[]", "{}", """{"items":null}""", """{"items":["untrusted"]}"""] {
        assert(retention::retain(run, bad, "one", "two", gate) == retention::INVALID_OUTPUT);
    }
    assert(retention::retain(run, """{"items":[]}""", "one", "two", gate) == 0);
    assert(retention::cancel(gate, run.cancel));
    var usage = agent::Usage { .. };
    assert(retention::extract(run, "one", "two", gate, usage) == retention::CANCELLED);
    assert(usage.calls == 0);
}
