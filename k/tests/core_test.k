import aster_core;
import std;
import os;
import json;

fn test_transport_bounds() {
    assert(policy::frame_fits(67108863, 1));
    assert(!policy::frame_fits(67108864, 1));
    assert(!policy::frame_fits(9223372036854775807, 1));
    assert(!policy::frame_fits(-1, 1));
    assert(policy::can_queue(31));
    assert(!policy::can_queue(32));
}

fn test_replay_after_verified_cut() {
    assert(policy::replay_after_cut(1, -1, 1));
    assert(policy::replay_after_cut(17, 16, 17));
    assert(!policy::replay_after_cut(16, 16, 17));
    assert(!policy::replay_after_cut(15, 16, 17));
    assert(!policy::replay_after_cut(18, 16, 17));
    assert(!policy::replay_after_cut(1, -2, 17));
    assert(!policy::replay_after_cut(0, -1, 17));
}

fn test_permissions() {
    for mode in 4 {
        for action in 4 {
            assert(policy::access(mode, action, true, true) == -1);
        }
        assert(policy::access(mode, 0, false, false) == 1);
    }
    assert(policy::access(0, 1, false, false) == 0);
    assert(policy::access(1, 1, false, true) == -1);
    assert(policy::access(2, 1, false, false) == 1);
    assert(policy::access(2, 2, false, false) == 0);
    assert(policy::access(3, 2, false, false) == 1);
    assert(!policy::permission_reply(true, false, false, true));
    assert(!policy::permission_reply(true, true, true, true));
    assert(!policy::cancel_matches(true, true, true, false));
}

fn test_catalog() {
    let source = """
        default_model = "x/a"
        providers "x" { models "a" {} }
        providers "y" {
            base_url = "http://127.0.0.1:8999/v1/" # test
            api_key = env("ASTER_K_TEST_ONLY")
            models "a" { name = "name \u03bb" }
        }
        providers "z" { api_key = 'k' models "other" { context_window = 14000 } }
        """;
    setenv("ASTER_K_TEST_ONLY", "test-value");
    var cat = config::Catalog { configured_only: true, .. };
    assert(config::parse(source, cat, true));
    config::select_default(cat);
    assert(cat.current == 1);
    assert(cat.providers[1].url[..] == "http://127.0.0.1:8999/v1");
    assert(cat.models[2].context == 14000);
    assert(config::lookup(cat, "x/a") < 0);
    let surface = config::state(cat, cat.current);
    assert(find(surface[..], "test-value") < 0);
    assert(find(surface[..], "name λ") >= 0);
    var local = config::Catalog { .. };
    assert(config::parse(source, local, false));
    assert(local.providers[1].key.len == 0 && local.providers[2].key.len == 0);
}

fn test_bad_config() {
    var cat = config::Catalog { .. };
    assert(!config::parse("providers \"x\" { models \"y\" { }", cat, true));
    assert(!config::parse("providers \"x\" { api_key = \"Header\\nInjection\" }", cat, true));
    assert(!config::parse("providers \"x\" { base_url = \"file:///invalid\" }", cat, true));
}

fn test_strict_account_isolation_is_opt_in_and_clears_imports() {
    var default_catalog = config::Catalog { .. };
    assert(!default_catalog.strict_isolation && !default_catalog.deny_imports);
    assert(!config::strict_isolation_env_key("ASTER_BASE_URL"));

    var isolated = config::Catalog {
        imports: config::Imports { cursor: true, codex: true, .. },
        ..
    };
    config::enable_strict_isolation(isolated);
    assert(isolated.strict_isolation && isolated.deny_imports);
    assert(!isolated.imports.cursor && !isolated.imports.codex);
    for key in ["OPENAI_API_KEY", "CODEX_HOME", "HOME", "USERPROFILE", "ASTER_QUARK_CDP_URL"] {
        assert(config::strict_isolation_env_key(key));
    }
    assert(!config::strict_isolation_env_key("ASTER_DEFAULT_MODEL"));
    let state = config::state(isolated, -1);
    assert(find(state[..], "\"accountImportPolicy\":\"isolated\"") >= 0);
}

fn test_strict_account_isolation_filters_tool_environment() {
    var previous_isolation: u8[>..] = [];
    var previous_home: u8[>..] = [];
    var previous_aster_home: u8[>..] = [];
    let had_isolation = env("ASTER_STRICT_ISOLATION", previous_isolation);
    let had_home = env("HOME", previous_home);
    let had_aster_home = env("ASTER_HOME", previous_aster_home);
    defer {
        if had_isolation { setenv("ASTER_STRICT_ISOLATION", previous_isolation); } else { unsetenv("ASTER_STRICT_ISOLATION"); }
        if had_home { setenv("HOME", previous_home); } else { unsetenv("HOME"); }
        if had_aster_home { setenv("ASTER_HOME", previous_aster_home); } else { unsetenv("ASTER_HOME"); }
    }
    assert(setenv("ASTER_STRICT_ISOLATION", "1") && setenv("HOME", "/host-home") && setenv("ASTER_HOME", "/isolated-state"));
    let child_env = process::environment("OPENAI_API_KEY=override\0LANG=zh-CN\0");
    assert(find(child_env[..], "OPENAI_API_KEY=") < 0);
    assert(find(child_env[..], "HOME=/isolated-state\0") >= 0);
    assert(find(child_env[..], "USERPROFILE=/isolated-state\0") >= 0);
    assert(find(child_env[..], "LANG=zh-CN\0") >= 0);
    let terminator = find(child_env[..], "\0\0");
    assert(terminator == child_env.len - 2);
    let overridden = process::environment("ASTER_HOME=/fixture-state\0HOME=/host-home\0");
    assert(find(overridden[..], "HOME=/fixture-state\0") >= 0);
    assert(find(overridden[..], "USERPROFILE=/fixture-state\0") >= 0);
}

fn test_json_round_trip() {
    let text = """{"a":[null,true,1,2.5,{"y":"\""}],"x":"测试"}""";
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let node, err = json::parse(text, doc, decoded);
    assert(err.len == 0);
    assert(value::encode(node)[..] == text);
}

fn test_interactive_yolo_is_call_scoped() {
    for mode in 4 {
        for action in 4 {
            for granted in [false, true] {
                assert(tools::tool_access(mode, action, true, granted, false, false) == -1);
                let ordinary = policy::access(mode, action, false, granted);
                assert(tools::tool_access(mode, action, false, granted, true, false) == ordinary);
                assert(tools::tool_access(mode, action, false, granted, false, false) == (if mode == 3 { 1 } else { ordinary }));
            }
        }
    }
    assert(tools::tool_access(3, tools::action("web_search"), false, false, false, false) == 1);
    assert(tools::tool_access(3, 3, false, true, false, true) == -1);
    assert(tools::tool_access(3, -1, false, false, false, false) == -1);
    assert(tools::tool_access(0, 3, false, false, false, false) == 0);
}

fn test_shell_review_denial_is_actionable_without_granting_execution() {
    var result: u8[>..] = [];
    tools::shell_review_denial("bash", result);
    assert(find(result[..], "interactive review") >= 0);
    assert(find(result[..], "reason_code=needs_interactive_review") >= 0);
    assert(find(result[..], "rule=shell_review") >= 0);
    assert(find(result[..], "retryable=false") >= 0);
    assert(find(result[..], "execution_started=false") >= 0);
    assert(find(result[..], "bounded command") >= 0);
    assert(find(result[..], "Unattended mode") >= 0);
    assert(tools::tool_access(3, 3, false, false, true, true) < 0);
}

fn test_compaction_summary_issue_and_utf8_fallback_snapshot() {
    var ok_reply = model::Completion { .. };
    ok_reply.text.append("Summary of changes");
    assert(context::summary_issue(ok_reply, true).len == 0);
    assert(context::summary_issue(ok_reply, false) == "provider_failure");

    var empty_reply = model::Completion { .. };
    empty_reply.text.append("   \n\t ");
    assert(context::summary_issue(empty_reply, true) == "empty_summary");

    var refused_reply = model::Completion { refused: true, .. };
    refused_reply.text.append("refused");
    assert(context::summary_issue(refused_reply, true) == "refused");

    // UTF-8 boundary preservation on truncation: build a >5000 byte UTF-8 string
    // of 3-byte Chinese characters and verify fallback_snapshot starts on a valid lead byte.
    var utf8: u8[>..] = [];
    for _ in 2000 { utf8.append("测"); }
    let snap = context::fallback_snapshot(utf8[..], 4096);
    assert(snap.len > 0 && snap.len <= 4096);
    assert((snap[0] & 192) != 128);
}

fn test_admission_bind_stops_gracefully_on_cap_or_repeated_digest() {
    var run = agent::Run { .. };
    var gate = admission::Gate { .. };
    var log = effects::Journal { .. };
    var totals = agent::Usage { binds: 3, .. };
    var next: u8[>..] = [];
    var error: u8[>..] = [];
    next.append("stale");
    assert(admission::bind(run, gate, log, totals, next, error));
    assert(next.len == 0 && error.len == 0);

    // Repeated digest must also stop cleanly instead of failing the session.
    var totals2 = agent::Usage { binds: 1, .. };
    let digest = effects::cut(log.observations);
    gate.digests.append(digest[..]);
    gate.digests.push('\n');
    next.append("stale");
    assert(admission::bind(run, gate, log, totals2, next, error));
    assert(next.len == 0 && error.len == 0);
}
