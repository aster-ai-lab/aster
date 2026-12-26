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
