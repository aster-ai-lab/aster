import std;
import os;
import json;
import aster_core;

fn make_temp_dir(label: const u8[:]) -> u8[>..] {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir(str("aster-k-scopetree-", label, "-"), dir));
    return dir;
}

fn test_scope_policy_and_digest_parity() {
    // Plan mode (1) strictly denies all scope transitions.
    for depth in 0..9 {
        for op in 0..3 {
            assert(!policy::scope_transition_allowed(1, depth, op, false));
            assert(!policy::scope_transition_allowed(1, depth, op, true));
        }
    }
    // Depth ceiling 8 for open, depth > 0 and !unsafe for close/next.
    assert(policy::scope_transition_allowed(0, 0, 0, false));
    assert(policy::scope_transition_allowed(0, 7, 0, false));
    assert(!policy::scope_transition_allowed(0, 8, 0, false));
    assert(!policy::scope_transition_allowed(0, 0, 1, false));
    assert(!policy::scope_transition_allowed(0, 0, 2, false));
    assert(policy::scope_transition_allowed(0, 1, 1, false));
    assert(policy::scope_transition_allowed(0, 1, 2, false));
    assert(!policy::scope_transition_allowed(0, 1, 1, true));
    assert(!policy::scope_transition_allowed(0, 1, 2, true));

    // Prefix safety.
    assert(policy::scope_prefix_safe(0, 0));
    assert(policy::scope_prefix_safe(3, 5));
    assert(!policy::scope_prefix_safe(3, 2));
    assert(!policy::scope_prefix_safe(-1, 0));

    // Pressure tiers.
    assert(policy::scope_pressure_tier(0, 1000) == 0);
    assert(policy::scope_pressure_tier(249, 1000) == 0);
    assert(policy::scope_pressure_tier(250, 1000) == 1);
    assert(policy::scope_pressure_tier(499, 1000) == 1);
    assert(policy::scope_pressure_tier(500, 1000) == 2);
    assert(policy::scope_pressure_tier(999, 0) == 0);

    // Deterministic effect digest: empty when no changes/failures, SHA-256 otherwise.
    assert(scopetree::effect_digest("s_1", "", "")[..] == "");
    let d1 = scopetree::effect_digest("s_1", "b.rs\na.rs\na.rs", "");
    let d2 = scopetree::effect_digest("s_1", "a.rs\nb.rs", "");
    assert(starts_with(d1[..], "sha256:"));
    assert(d1.len == 71);
    assert(d1[..] == d2[..]);
}

fn test_scope_lifo_compile_prefix_invariance_and_pressure() {
    let dig = scopetree::effect_digest("s_1", "src/配置.rs", "");
    var log = str(
        """{"seq":1,"type":"user.message","key":"u1","cause":null,"payload":{"text":"Fix config"}}""", "\n",
        """{"seq":2,"type":"scope.open","key":"scope-open:s_1","cause":null,"payload":{"schema":"aster.code.scope-open.v1","scope_id":"s_1","parent_id":"root","depth":1,"summary":"检查中文路径"}}""", "\n",
        """{"seq":5,"type":"scope.close","key":"scope-close:s_1","cause":null,"payload":{"schema":"aster.code.scope-close.v1","scope_id":"s_1","memory":"已修复解析","effect_digest":""", value::quoted(dig[..])[..], ""","changed_paths":["src/配置.rs"],"failed_receipts":[],"verified":true,"node_tokens":1200}}""", "\n"
    );
    var tree1 = scopetree::Tree { .. };
    assert(scopetree::fold_jsonl(log[..], tree1, false));
    assert(tree1.nodes.len == 1);
    assert(tree1.stack.len == 0);

    let hist1 = """{"role":"user","content":"Fix config"},{"role":"assistant","content":"open"},{"role":"tool","tool_call_id":"c1","content":"opened"},{"role":"assistant","content":"work"},{"role":"tool","tool_call_id":"c2","content":"done"}""";
    let seqs1: i64[5] = [1, 2, 3, 4, 5];
    var out1: u8[>..] = [];
    var sha1: u8[>..] = [];
    assert(scopetree::compile_lifo(hist1, seqs1[..], tree1, 128000, out1, sha1));
    assert(find(out1[..], "[Scope s_1 closed: 检查中文路径]") >= 0);
    assert(find(out1[..], dig[..]) >= 0);
    assert(find(out1[..], "src/配置.rs") >= 0);

    // Open sibling s_2 to the right: compiled left prefix SHA-256 MUST be byte-identical!
    log.append("""{"seq":6,"type":"scope.open","key":"scope-open:s_2","cause":null,"payload":{"schema":"aster.code.scope-open.v1","scope_id":"s_2","parent_id":"root","depth":1,"summary":"Run tests","open_seq":6}}""");
    log.push('\n');
    var tree2 = scopetree::Tree { .. };
    assert(scopetree::fold_jsonl(log[..], tree2, false));
    assert(tree2.stack.len == 1);
    assert(scopetree::active_id(tree2) == "s_2");
    // Simulate heavy active scope bytes to trigger pressure tier 2 (>= 50% of 1000-token window).
    tree2.nodes[1].observed_bytes = 2400;

    let hist2 = str(hist1, """,{"role":"assistant","content":"open s2"},{"role":"tool","tool_call_id":"c3","content":"tool output inside s2"}""");
    let seqs2: i64[7] = [1, 2, 3, 4, 5, 6, 7];
    var out2: u8[>..] = [];
    var sha2: u8[>..] = [];
    assert(scopetree::compile_lifo(hist2[..], seqs2[..], tree2, 1000, out2, sha2));
    assert(sha1[..] == sha2[..]);
    assert(find(out2[..], "[scope pressure: high]") >= 0);
}

fn test_scope_compact_barrier_and_replay_equivalence() {
    let raw = str(
        """{"seq":1,"type":"scope.open","key":"scope-open:s_1","cause":null,"payload":{"schema":"aster.code.scope-open.v1","scope_id":"s_1","parent_id":"root","depth":1,"summary":"Outer","open_seq":1}}""", "\n",
        """{"seq":2,"type":"scope.open","key":"scope-open:s_2","cause":null,"payload":{"schema":"aster.code.scope-open.v1","scope_id":"s_2","parent_id":"s_1","depth":2,"summary":"Inner","open_seq":2}}""", "\n"
    );
    var tree = scopetree::Tree { .. };
    assert(scopetree::fold_jsonl(raw[..], tree, false));
    let barrier = scopetree::barrier_json(tree, 2);
    assert(find(barrier[..], "aster.code.compact-barrier.v1") >= 0);
    assert(find(barrier[..], "s_1") >= 0);
    assert(find(barrier[..], "s_2") >= 0);

    // Replay purely from compaction.done carrying only the barrier.
    let compacted = str("""{"seq":10,"type":"compaction.done","key":"compaction:1","cause":null,"payload":{"summary":"Compacted","barrier":""", barrier[..], "}}\n");
    var restored = scopetree::Tree { .. };
    assert(scopetree::fold_jsonl(compacted[..], restored, false));
    assert(restored.stack.len == 2);
    assert(scopetree::active_id(restored) == "s_2");
    assert(scopetree::next_scope_id(restored)[..] == "s_3");
}

fn test_scope_tools_journal_roundtrip_and_fail_closed() {
    let dir = make_temp_dir("roundtrip");
    let sid = "sess_scope_k_1";
    let log_file = config::join_path(dir[..], str(sid, ".jsonl"));
    assert(append_file(log_file[..], ""));
    var journal = effects::Journal { .. };
    assert(effects::open(journal, dir[..], sid) == "");
    defer effects::close(journal);

    var run = agent::Run { owner: 0, session: sid, workspace: dir[..], client_workspace: dir[..], root: dir[..], directory: dir[..],
        model: config::Model { context: 128000, .. }, provider: config::Provider { .. }, role: "", mode: 0,
        cancel: sync::cancel_token_none(), replies: channel::ByteChannel { id: 0 }, .. };

    // Plan mode MUST fail closed.
    run.mode = 1;
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let open_args, err1 = json::parse("""{"summary":"Plan attempt"}""", nodes, buf);
    assert(err1.len == 0);
    var out: u8[>..] = [];
    assert(!scopetree::execute_tool(run, journal, "scope_open", open_args, "c0", out));
    assert(find(out[..], "Plan mode") >= 0);
    assert(!journal.has_scope_events);

    // Default mode opens s_1 cleanly.
    run.mode = 0;
    out.clear();
    assert(scopetree::execute_tool(run, journal, "scope_open", open_args, "c1", out));
    assert(find(out[..], "Scope s_1 opened") >= 0);
    assert(journal.has_scope_events);

    // Inject an unresolved unsafe obligation -> close and next MUST fail closed!
    journal.pending.push(effects::Obligation { key: "unsafe-debt-1", pending: true, unsafe: true, .. });
    var cnodes: json::Node[>..] = [];
    var cbuf: u8[>..] = [];
    let close_args, err2 = json::parse("""{"memory":"Hide debt"}""", cnodes, cbuf);
    assert(err2.len == 0);
    out.clear();
    assert(!scopetree::execute_tool(run, journal, "scope_close", close_args, "c2", out));
    assert(find(out[..], "unresolved non-replayable") >= 0);

    var nnodes: json::Node[>..] = [];
    var nbuf: u8[>..] = [];
    let next_args, err3 = json::parse("""{"memory":"Done s1","summary":"Start s2"}""", nnodes, nbuf);
    assert(err3.len == 0);
    out.clear();
    assert(!scopetree::execute_tool(run, journal, "scope_next", next_args, "c3", out));
    assert(find(out[..], "unresolved non-replayable") >= 0);

    // Settle the obligation -> scope_next succeeds and opens s_2, then scope_close settles back to root.
    journal.pending[0].pending = false;
    out.clear();
    assert(scopetree::execute_tool(run, journal, "scope_next", next_args, "c4", out));
    assert(find(out[..], "Scope s_1 closed and advanced to sibling s_2") >= 0);

    out.clear();
    assert(scopetree::execute_tool(run, journal, "scope_close", close_args, "c5", out));
    assert(find(out[..], "Scope s_2 closed and folded") >= 0);

    // Reopen journal from disk (crash replay simulation) -> effect_log::inspect validates all scope.* facts!
    effects::close(journal);
    var replayed = effects::Journal { .. };
    assert(effects::inspect(replayed, dir[..], sid) == "");
    assert(replayed.seq == 3);
    assert(replayed.has_scope_events);
}

fn test_scope_lifo_snaps_tool_pairs_without_orphans() {
    let raw = str(
        """{"seq":4,"type":"scope.open","key":"scope-open:s_1","cause":null,"payload":{"schema":"aster.code.scope-open.v1","scope_id":"s_1","parent_id":"root","depth":1,"summary":"Diag","open_seq":4}}""", "\n",
        """{"seq":11,"type":"scope.close","key":"scope-close:s_1","cause":null,"payload":{"schema":"aster.code.scope-close.v1","scope_id":"s_1","memory":"Done diag","effect_digest":"","changed_paths":[],"failed_receipts":[],"verified":true,"node_tokens":100}}""", "\n"
    );
    var tree = scopetree::Tree { .. };
    assert(scopetree::fold_jsonl(raw[..], tree, false));
    let hist = """{"role":"user","content":"Run task"},{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"scope_open","arguments":"{}"}}]},{"role":"tool","tool_call_id":"c1","content":"opened"},{"role":"assistant","content":null,"tool_calls":[{"id":"c2","type":"function","function":{"name":"read","arguments":"{}"}}]},{"role":"tool","tool_call_id":"c2","content":"body"},{"role":"assistant","content":null,"tool_calls":[{"id":"c3","type":"function","function":{"name":"scope_close","arguments":"{}"}}]},{"role":"tool","tool_call_id":"c3","content":"closed"}""";
    let seqs: i64[7] = [1, 2, 5, 6, 8, 9, 12];
    var out: u8[>..] = [];
    var sha: u8[>..] = [];
    assert(scopetree::compile_lifo(hist, seqs[..], tree, 128000, out, sha));
    assert(find(out[..], "tool_calls") < 0);
    assert(find(out[..], "\"role\":\"tool\"") < 0);
    assert(find(out[..], "[Scope s_1 closed: Diag]") >= 0);
    assert(find(out[..], "[Kernel Facts for scope s_1]") >= 0);
}

fn scope_fact(log: effects::Journal&, kind: const u8[:], body: const u8[:]) {
    effects::fold(log, kind, "key", "", body, body.len + 50);
}

fn test_scope_parent_and_fork_share_live_projection_across_rounds() {
    var log = effects::Journal { .. };
    var parent = scopetree::Tree { .. };
    let first = """{"role":"user","content":"start"},{"role":"assistant","content":"open"},{"role":"tool","tool_call_id":"o","content":"opened"},{"role":"assistant","content":"close"},{"role":"tool","tool_call_id":"c","content":"closed"}""";
    scope_fact(log, "user.message", """{"text":"compaction.done"}""");
    scope_fact(log, "turn.started", "{}");
    scope_fact(log, "model.turn", "{}");
    scope_fact(log, "scope.open", """{"schema":"aster.code.scope-open.v1","scope_id":"s_1","parent_id":"root","depth":1,"summary":"A"}""");
    scope_fact(log, "tool.result", "{}");
    scope_fact(log, "model.turn", "{}");
    scope_fact(log, "scope.close", """{"schema":"aster.code.scope-close.v1","scope_id":"s_1","memory":"first folded","verified":true}""");
    scope_fact(log, "tool.result", "{}");
    var main: u8[>..] = [];
    var forked: u8[>..] = [];
    var psha: u8[>..] = [];
    var fsha: u8[>..] = [];
    var active: u8[>..] = [];
    assert(scopetree::compile_increment(log, parent, first, 16000, main, psha, active));
    assert(log.message_seqs[1] == 3 && log.message_seqs[2] == 5);
    assert(find(main[..], "first folded") >= 0);
    let cursor = parent.next_event;
    scope_fact(log, "turn.complete", "{}");
    scope_fact(log, "user.message", "{}");
    scope_fact(log, "model.turn", "{}");
    scope_fact(log, "tool.prepared", "{}");
    scope_fact(log, "tool.result", "{}");
    let live = str(first, """,{"role":"user","content":"follow up"},{"role":"assistant","content":"read"},{"role":"tool","tool_call_id":"r","content":"本轮新观察"}""");
    assert(scopetree::compile_increment(log, parent, live, 16000, main, psha, active));
    assert(parent.next_event == cursor + 4 && parent.nodes.len == 1);
    assert(scopetree::compile_context(log, live, 16000, forked, fsha, active));
    assert(fsha.len == 71 && fsha[..] == psha[..] && forked[..] == main[..]);
    assert(find(forked[..], "本轮新观察") >= 0 && find(forked[..], "first folded") >= 0);
    assert(scopetree::refresh(log, parent) && parent.next_event == log.scope_events.len && parent.nodes.len == 1);
}

fn test_scope_compact_heads_and_kept_have_exact_positions() {
    var log = effects::Journal { .. };
    scope_fact(log, "scope.open", """{"schema":"aster.code.scope-open.v1","scope_id":"s_1","summary":"diagnose","depth":1}""");
    scope_fact(log, "user.message", "{}");
    scope_fact(log, "model.turn", "{}");
    scope_fact(log, "tool.prepared", "{}");
    scope_fact(log, "tool.result", "{}");
    scope_fact(log, "compaction.done", """{"summary":"earlier","overflow_recovery":false,"kept":["call","result"],"barrier":{"schema":"aster.code.compact-barrier.v1","cut_seq":5,"active_stack":[{"scope_id":"s_1","open_seq":1,"summary":"diagnose","depth":1}]}}""");
    assert(log.message_seqs.len == 4 && log.message_seqs[0] == 0 && log.message_seqs[1] == 0);
    assert(log.message_seqs[2] == 3 && log.message_seqs[3] == 5);
    scope_fact(log, "model.turn", "{}");
    scope_fact(log, "scope.close", """{"schema":"aster.code.scope-close.v1","scope_id":"s_1","memory":"resolved","verified":true}""");
    scope_fact(log, "tool.result", "{}");
    let history = """{"role":"user","content":"earlier"},{"role":"user","content":"instruction"},{"role":"assistant","content":"call"},{"role":"tool","content":"obsolete"},{"role":"assistant","content":"closing"},{"role":"tool","content":"done"}""";
    var out: u8[>..] = [];
    var sha: u8[>..] = [];
    var active: u8[>..] = [];
    assert(scopetree::compile_context(log, history, 16000, out, sha, active));
    assert(starts_with(out[..], """{"role":"user","content":"earlier"},{"role":"user","content":"instruction"}"""));
    assert(find(out[..], "resolved") >= 0 && find(out[..], "obsolete") < 0);
    scope_fact(log, "compaction.done", """{"mode":"deterministic_snapshot","summary":"done","kept":[]}""");
    assert(log.message_seqs.len == 1 && log.message_seqs[0] == 0);
}

fn test_scope_mixed_tool_boundary_preserves_both_batches() {
    var tree = scopetree::Tree { .. };
    let raw = str("""{"seq":4,"type":"scope.open","payload":{"schema":"aster.code.scope-open.v1","scope_id":"s_1","depth":1,"summary":"A"}}""", "\n",
                  """{"seq":11,"type":"scope.close","payload":{"schema":"aster.code.scope-close.v1","scope_id":"s_1","memory":"folded","verified":true}}""", "\n");
    assert(scopetree::fold_jsonl(raw, tree));
    let left = """{"role":"assistant","tool_calls":[{"id":"a","function":{"name":"read"}},{"id":"b","function":{"name":"scope_open"}}]},{"role":"tool","tool_call_id":"a","content":"left result"},{"role":"tool","tool_call_id":"b","content":"opened"}""";
    let right = """{"role":"assistant","tool_calls":[{"id":"c","function":{"name":"scope_close"}},{"id":"d","function":{"name":"read"}}]},{"role":"tool","tool_call_id":"c","content":"closed"},{"role":"tool","tool_call_id":"d","content":"right result"}""";
    let history = str(left, """,{"role":"assistant","content":"inside"},""", right);
    let seqs: i64[7] = [1, 3, 5, 7, 9, 12, 14];
    var out: u8[>..] = [];
    var sha: u8[>..] = [];
    assert(scopetree::compile_lifo(history, seqs[..], tree, 16000, out, sha));
    assert(starts_with(out[..], left) && ends_with(out[..], right));
    assert(find(out[..], "inside") < 0 && find(out[..], "folded") >= 0);
}

fn scope_event(run: const agent::Run&, log: effects::Journal&, name: const u8[:], call_id: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let args, issue = json::parse("""{"summary":"work","memory":"done"}""", nodes, buf);
    assert(issue.len == 0);
    var out: u8[>..] = [];
    assert(scopetree::execute_tool(run, log, name, args, call_id, out));
}

fn record_tool(run: const agent::Run&, log: effects::Journal&, call_id: const u8[:], success: bool,
               path: const u8[:], code: i64 = -1) {
    var call = model::Call { name: "bash", .. };
    call.id.append(call_id);
    let identity = effects::identity_json(log, run, call, true);
    assert(effects::prepare(log, identity, call, "{}", true));
    var delta = str("{\"completeness\":\"complete\",\"changes\":[");
    if path.len > 0 { format(delta, "{\"path\":", value::quoted(path)[..], ",\"after\":{\"kind\":\"missing\"}}"); }
    delta.append("]}");
    assert(effects::result(log, identity, call, success, false, false, "non-evidence", delta, code));
}

fn test_scope_receipts_use_only_the_active_interval_and_survive_replay() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-scopes-", dir));
    defer { os::remove_dir_all(dir); }
    let sid = "scope_receipts";
    let file = config::join_path(dir, "scope_receipts.jsonl");
    assert(append_file(file, ""));
    var log = effects::Journal { .. };
    assert(effects::open(log, dir, sid) == "");
    let run = agent::Run { owner: 0, session: sid, workspace: dir[..], client_workspace: dir[..], root: dir[..],
        directory: dir[..], model: config::Model { context: 128000, .. }, provider: config::Provider { .. }, role: "",
        mode: 0, cancel: sync::cancel_token_none(), replies: channel::ByteChannel { id: 0 }, .. };
    assert(effects::begin(log, "work"));
    record_tool(run, log, "before", false, "outside");
    scope_event(run, log, "scope_open", "outer");
    record_tool(run, log, "first", true, "中文 目录/b.rs");
    scope_event(run, log, "scope_open", "inner");
    record_tool(run, log, "failed", false, "nested.txt");
    scope_event(run, log, "scope_close", "close-inner");
    record_tool(run, log, "second", true, "a.rs");
    record_tool(run, log, "third", true, "中文 目录/b.rs");
    var live = scopetree::Tree { .. };
    assert(scopetree::refresh(log, live));
    let preview = scopetree::snapshot_json(live, 128000);
    assert(find(preview[..], ""","changed_paths":["a.rs","中文 目录/b.rs"]""") >= 0);
    scope_event(run, log, "scope_next", "next");
    record_tool(run, log, "z", false, "");
    record_tool(run, log, "a", false, "");
    record_tool(run, log, "z", false, "");
    record_tool(run, log, "exit", true, "", 9);
    assert(scopetree::refresh(log, live));
    assert(live.prepared.len == 0 && scopetree::node_paths(live, 2) == "");
    assert(find(log.scope_data[..], "non-evidence") < 0);
    var initial: u8[>..] = [];
    assert(store::read_bounded(file, 1048576, initial));
    var raw_tree = scopetree::Tree { .. };
    assert(scopetree::fold_jsonl(initial, raw_tree));
    assert(scopetree::node_fails(live, 2) == scopetree::node_fails(raw_tree, 2));
    scope_event(run, log, "scope_next", "again");
    scope_event(run, log, "scope_close", "finish");
    effects::close(log);
    var replay = effects::Journal { .. };
    assert(effects::inspect(replay, dir, sid) == "");
    var raw: u8[>..] = [];
    assert(store::read_bounded(file, 1048576, raw));
    var tree = scopetree::Tree { .. };
    assert(scopetree::fold_jsonl(raw, tree));
    assert(tree.nodes.len == 4 && tree.stack.len == 0);
    assert(scopetree::node_paths(tree, 0) == "a.rs\n中文 目录/b.rs");
    assert(scopetree::node_fails(tree, 0) == "");
    assert(scopetree::node_paths(tree, 1) == "nested.txt");
    assert(scopetree::node_fails(tree, 1) == "bash:failed");
    assert(scopetree::node_paths(tree, 2) == "");
    assert(scopetree::node_fails(tree, 2) == "bash:a\nbash:exit\nbash:z");
    assert(!tree.nodes[1].verified && !tree.nodes[2].verified);
    assert(tree.nodes[3].verified && tree.nodes[3].digest.len == 0);
    let expected = scopetree::effect_digest("s_3", "", "bash:a\nbash:exit\nbash:z");
    assert(tree.nodes[2].digest[..] == expected[..]);
    var pair: u8[>..] = [];
    scopetree::render_closed_pair(tree, 2, pair);
    assert(find(pair[..], str("changed_paths=none; effect_digest=", expected[..], "; verified=false; failed_receipts=bash:a, bash:exit, bash:z")[..]) >= 0);
    assert(find(pair[..], "non-evidence") < 0);
}
