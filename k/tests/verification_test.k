import std;
import os;
import json;
import channel;
import sync;
import aster_core;
import aster_office;

fn test_terminal_obligations() {
    for strict in [false, true] {
        for prior in [false, true] {
            for incomplete in [false, true] {
                for changed in [false, true] {
                    for verified in [false, true] {
                        assert(policy::verdict(changed, verified, incomplete, strict, prior, true) == 5);
                        let state = policy::verdict(changed, verified, incomplete, strict, prior, false);
                        assert(!policy::may_complete(state, true));
                        assert(policy::may_complete(state, false) == (state == 0 || state == 1 || state == 2));
                        if verified && !incomplete { assert(state == 1); }
                        else if changed || incomplete { assert(state == (if strict { 3 } else { 2 })); }
                        else if strict && prior { assert(state == 4); }
                        else { assert(state == 0); }
                    }
                }
            }
        }
    }
    assert(!policy::may_complete(-1, false) && !policy::may_complete(5, false) && !policy::may_complete(6, false));
    assert(policy::attest(true, true, true, true, true, false, false));
    assert(!policy::attest(true, true, true, true, false, false, false));
    assert(!policy::attest(true, true, true, true, true, true, false));
    assert(!policy::attest(true, true, true, true, true, false, true));
}

fn test_bound_contracts() {
    assert(contract::pattern_valid("a/b/**", false));
    assert(!contract::pattern_valid("a/b/*", false));
    assert(!contract::pattern_valid("../any", true));
    assert(!contract::pattern_valid("**", true));
    assert(contract::pattern_valid("scratch/x*.xml", true));
    assert(contract::matches("scratch/x*.xml", "scratch/x23.xml"));
    assert(!contract::matches("scratch/x*.xml", "scratch/x/other.xml"));
    assert(!contract::matches("app/**", "app"));
    assert(!contract::matches("app/**", "application/s"));
    assert(contract::matches("app/**", "app/src/file.k"));
    var cat = config::Catalog { .. };
    let example = """verification_contract "suite" { workspace="/" command="just check" covers=["app/**","docs/readme"] transient_artifacts=["out/**"] }""";
    assert(config::parse(example, cat, false) && cat.suites.len == 0);
    assert(config::parse(example, cat, true) && cat.suites.len == 1);
    assert(!config::parse(example, cat, true));
    assert(!config::parse("""verification_contract "bad" { workspace="/" command="ci" covers=["app/**"] transient_artifacts=["app/all.txt"] }""", cat, true));
    assert(!config::parse("""verification_contract "bad" { workspace="/" command="ci" covers=["x"] transient_artifacts=["**"] }""", cat, true));
}

fn test_answer_history_preserves_json() {
    for name in ["ask_user", "ask_user_form"] {
        var history: u8[>..] = [];
        let call = model::Call { id: "ask1", name: name, .. };
        let answer = """{"answer":"Orchid 自由回答"}""";
        agent::add_result(history, call, answer, 0);
        // Rust handles ask_user as a question and ask_user_form as a tool observation.
        let expected = if name == "ask_user_form" { str("Tool exit code: 0\n", answer) } else { str(answer) };
        assert(history[..] == str(",{\"role\":\"tool\",\"tool_call_id\":\"ask1\",\"content\":", value::quoted(expected)[..], "}")[..]);
    }
}

fn test_question_projection() {
    let raw = """{"question":"What?","options":["A","B"]}""";
    assert(agent::question_context(raw)[..] == """{"question":"What?"}""");
}

fn test_whole_read_proof_requires_every_numbered_byte_and_exact_end_marker() {
    for input in ["A", "A\n", "中\r\n", "\n\n", "A\rB\n \n\n最后一行", "A\r\n\nB\r\n",
            "tag\n[End of file: final line ending is LF.]\n", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\n"] {
        var page = readpage::Page { .. };
        var error: u8[>..] = [];
        assert(readpage::numbered(input, readpage::Range { .. }, page, error, false));
        assert(verification::full_read(input, page.text));
        assert(!verification::full_read(input, page.text[..page.text.len - 1]));
        assert(!verification::full_read(input, str(page.text[..], "extra")));
        for i in page.text.len {
            var forged = str(page.text[..]);
            forged[i] = if forged[i] == '!' { '?' } else { '!' };
            assert(!verification::full_read(input, forged));
        }
    }
    assert(!verification::full_read("", ""));
    assert(!verification::full_read("a\r\n", "     1\ta\n[End of file: final line ending is LF.]\n"));
    assert(!verification::full_read("a\nb", "     1\ta\n[End of file: no final newline.]\n"));
    var long: u8[>..] = [];
    for _ in 2001 { long.push('g'); }
    var clipped = readpage::Page { .. };
    var problem: u8[>..] = [];
    assert(readpage::numbered(long, readpage::Range { .. }, clipped, problem, false));
    assert(!verification::full_read(long, clipped.text));
}

fn test_read_goal_attestation_reopens_source_and_rejects_stale_receipts() {
    var temp: u8[>..] = [];
    assert(os::create_temp_dir("aster-read-proof-", temp));
    defer { os::remove_dir_all(temp); }
    var root: u8[>..] = [];
    assert(realpath(temp, root));
    var run = agent::Run { owner: 1, session: "sample", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3, cancel: sync::cancel_token_new(),
        replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    run.workspace.append(root[..]);
    run.continuation = true;
    let path = config::join_path(root, "notes");
    assert(write_file(path, "note\n"));
    let args = """{"file_path":"notes"}""";
    let output = "     1\tnote\n[End of file: final line ending is LF.]\n";
    var log = effects::Journal { .. };
    for invalid in ["""{"file_path":"notes","offset":1}""", """{"file_path":"notes","byte_offset":9}""",
        """{"file_path":"notes","files":[]}""", """{"file_path":"notes","byte_offset":"0"}"""] {
        assert(verification::read_report(run, log, invalid, output).len == 0);
    }
    assert(!verification::ready(run, log));
    assert(verification::read_report(run, log, args, output).len > 0);
    assert(verification::ready(run, log));
    assert(write_file(path, "edited\n"));
    assert(!verification::ready(run, log));
    assert(verification::read_report(run, log, args, output).len == 0);

    // Multi-file batch read produces a verified disk-content receipt when complete.
    assert(write_file(path, "note\n"));
    let batch_args = """{"files":[{"path":"notes"}]}""";
    let batch_output = "=== notes ===\n     1\tnote\n[End of file: final line ending is LF.]\n\n(Complete: all 1 file(s) processed.)";
    assert(verification::read_report(run, log, batch_args, batch_output).len > 0);
    assert(verification::ready(run, log));
    assert(write_file(path, "mutated\n"));
    assert(!verification::ready(run, log));
}

fn test_verifier_writes_are_covered_by_the_same_trusted_contract() {
    var temp: u8[>..] = [];
    assert(os::create_temp_dir("aster-receipts-", temp));
    defer { os::remove_dir_all(temp); }
    var root: u8[>..] = [];
    assert(realpath(temp, root));
    var suites: contract::Suite[>..] = [];
    suites.push(contract::Suite { name: "compile", workspace: root[..], command: "check",
        covers: "app.k\nreport.log", transient: "trace.tmp" });
    var run = agent::Run { owner: 1, session: "sample", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3, cancel: sync::cancel_token_new(),
        replies: channel::ByteChannel { id: 0 }, suites: suites[..], .. };
    defer sync::cancel_token_release(run.cancel);
    run.workspace.append(root[..]);
    let code = config::join_path(root, "app.k");
    let report = config::join_path(root, "report.log");
    let extra = config::join_path(root, "surprise");
    let trace = config::join_path(root, "trace.tmp");
    assert(write_file(code, "before"));
    var before = effects::Snapshot { .. };
    effects::capture(before, root);
    assert(write_file(trace, "temporary"));
    var transient = effects::Snapshot { .. };
    effects::capture(transient, root);
    assert(write_file(code, "after"));
    var edited = effects::Snapshot { .. };
    effects::capture(edited, root);
    assert(write_file(report, "ok"));
    var checked = effects::Snapshot { .. };
    effects::capture(checked, root);
    let command = """{"command":"check"}""";
    let compound = """{"command":"check || true"}""";
    for mode in 5 {
        var usage = agent::Usage { .. };
        var log = effects::Journal { .. };
        let first = effects::delta(before, edited, log.changed);
        let second = effects::delta(edited, checked, log.changed);
        if mode == 4 {
            let only = effects::delta(before, transient, log.changed);
            verification::observe(run, log, "bash", command, 0, true, only, "", usage);
        } else {
            verification::observe(run, log, "edit", "{}", -1, true, first, "", usage);
            if mode == 3 { log.incomplete = true; }
            verification::observe(run, log, "bash", if mode == 1 { compound } else { command },
                if mode == 2 { 1 } else { 0 }, mode != 2, second, "", usage);
        }
        assert(log.verified == (mode == 0));
        assert((usage.checks > 0) == (mode == 0));
        let receipt = verification::checked_report(run, log, "bash");
        if mode == 0 {
            assert(find(receipt, "\"subject\":\"shell:contract:compile\"") > 0);
            assert(find(receipt, effects::effect_state(log)[..]) > 0);
            assert(write_file(code, "late write"));
            assert(verification::checked_report(run, log, "bash").len == 0);
            assert(write_file(code, "after"));
        } else { assert(receipt.len == 0); }
    }
    assert(write_file(extra, "uncovered"));
    var unexpected = effects::Snapshot { .. };
    effects::capture(unexpected, root);
    var rejected = effects::Journal { .. };
    var totals = agent::Usage { .. };
    let diff = effects::delta(before, unexpected, rejected.changed);
    verification::observe(run, rejected, "bash", command, 0, true, diff, "", totals);
    assert(!rejected.verified && totals.checks == 0);
}

fn test_character_count() {
    let n, visible, words = grapheme::measure("é 中 👨‍👩‍👧‍👦\r\n🇨🇳");
    assert(n == 7 && visible == 4 && words == 4);
    let count, _, _ = grapheme::measure("क्क");
    assert(count == 1);
    let flags, _, _ = grapheme::measure("🇨🇳🇺🇸🇦");
    assert(flags == 3);
}

fn test_metrics() {
    assert(measure::ordinal("2024-03-01") - measure::ordinal("2024-02-28") == 2);
    assert(measure::ordinal("1900-02-29") < 0);
    assert(measure::ordinal("2000-02-29") > 0);
    assert(measure::ordinal("2001-02-29") < 0);
    var out: u8[>..] = [];
    measure::percent(-60.0, -80.0, true, out, false);
    assert(contains(out[..], '%') && find(out[..], "+25%") >= 0);
    out.clear();
    measure::percent(0.0, 0.0, true, out, false);
    assert(find(out[..], "zero baseline") >= 0 && find(out[..], "null") >= 0);
}

fn test_record_check() {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let input = """{"key":"id","source":[{"id":"x","k":3},{"id":"y","k":4}],"output":[{"id":"x","k":4},{"id":"z","k":9}]}""";
    let args, err = json::parse(input, nodes, strings);
    assert(err.len == 0);
    var result: u8[>..] = [];
    assert(provenance::evaluate(args, result));
    assert(find(result[..], "\"valid\":false") >= 0 && find(result[..], "\"missing\":[\"y\"]") >= 0);
    assert(find(result[..], "\"unexpected\":[\"z\"]") >= 0 && find(result[..], "\"fields\":[\"k\"]") >= 0);
}

fn test_worker_verification_reopens_committed_content_before_completion() {
    var temp: u8[>..] = [];
    assert(os::create_temp_dir("aster-worker-check-", temp));
    defer os::remove_dir_all(temp);
    var root: u8[>..] = [];
    assert(realpath(temp, root));
    var run = agent::Run { owner: 1, session: "sample", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 2, cancel: sync::cancel_token_new(),
        replies: channel::ByteChannel { id: 0 }, host: tools::HostFeatures { disk: true, .. }, .. };
    defer sync::cancel_token_release(run.cancel);
    run.workspace.append(root);
    let target = config::join_path(root, "parcel");
    var log = effects::Journal { .. };
    assert(verification::worker_ready(run, log));
    var before = effects::Snapshot { .. };
    var after = effects::Snapshot { .. };
    effects::capture(before, root);
    assert(write_file(target, "abc"));
    effects::capture(after, root);
    let receipt = effects::delta(before, after, log.changed);
    assert(log.changed && !verification::worker_ready(run, log));
    let committed = "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015adparcel";
    var totals = agent::Usage { .. };
    verification::observe(run, log, "write", "{}", -1, true, receipt, committed, totals);
    assert(totals.checks == 1 && verification::worker_ready(run, log));
    assert(verification::checked_report(run, log, "write").len > 0);
    assert(write_file(target, "xyz"));
    assert(!verification::worker_ready(run, log));
    assert(log.incomplete && !log.verified);
    assert(verification::checked_report(run, log, "write").len == 0);
}

fn test_directory_coverage_and_descendant_freshness() {
    var temp: u8[>..] = [];
    assert(os::create_temp_dir("aster-directory-", temp));
    defer { os::remove_dir_all(temp); }
    var root: u8[>..] = [];
    assert(realpath(temp, root));
    var run = agent::Run { owner: 1, session: "sample", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3, cancel: sync::cancel_token_new(),
        replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    run.workspace.append(root[..]);
    let folder = config::join_path(root, "output");
    let child = config::join_path(folder, "kept file");
    let other = config::join_path(root, "output-other");
    assert(make_dir(other) && write_file(config::join_path(other, "file"), "same"));
    var before = effects::Snapshot { .. };
    effects::capture(before, root);
    assert(make_dir(folder));
    var created = effects::Snapshot { .. };
    effects::capture(created, root);
    assert(write_file(child, "good"));
    var both = effects::Snapshot { .. };
    effects::capture(both, root);
    let quiet = """{"changes":[],"completeness":"complete"}""";
    let direct = """{"command":"test -d output"}""";
    let descendant = """{"command":"test -f 'output/kept file'"}""";
    for mode in 8 {
        var log = effects::Journal { .. };
        var usage = agent::Usage { .. };
        let changes = if mode >= 6 { effects::delta(before, both, log.changed) }
            else { effects::delta(before, created, log.changed) };
        verification::observe(run, log, "bash", "{}", 0, true, changes, "", usage);
        let original = effects::effect_state(log);
        assert(!log.verified && original.len == 64);
        let request = if mode == 0 || mode == 6 { direct }
            else if mode == 2 { """{"command":"test -f output-other/file"}""" }
            else if mode == 3 { """{"command":"test -f output/../output-other/file"}""" }
            else if mode == 4 { """{"command":"true || test -d output"}""" }
            else { descendant };
        verification::observe(run, log, "bash", request, if mode == 5 { 1 } else { 0 }, mode != 5, quiet, "", usage);
        let accepted = mode == 0 || mode == 1 || mode == 7;
        assert(log.verified == accepted && verification::ready(run, log) == accepted);
        assert((verification::checked_report(run, log, "bash").len > 0) == accepted);
        assert(effects::effect_state(log)[..] == original[..]);
        if mode == 1 || mode == 7 {
            assert(write_file(child, "evil"));
            assert(!verification::ready(run, log));
            assert(verification::checked_report(run, log, "bash").len == 0);
            assert(verification::decide(run, log, "") != 1);
            assert(write_file(child, "good"));
        }
    }
}
