import std;
import aster_core;

fn test_steer_key_distinguishes_components_across_runtimes() {
    let key = effects::steer_key("exact-session", "external:运行", "request:输入");
    assert(key[..] == "run-steer-v1:sha256:a1cc2d364c483a102e95fa45fc125fe81a1c9f57743bab4c7ad7fd9c6be1192c");
    assert(effects::steer_key("s", "a:b", "c")[..] != effects::steer_key("s", "a", "b:c")[..]);
}

fn test_steer_preserves_tool_budget_and_prior_obligations() {
    var log = effects::Journal { tool_runs: 3, changed: true, .. };
    let key = effects::steer_key("s", "r", "one");
    effects::fold(log, "user.message", key, "", "{}", 101);
    assert(log.turn == 1 && log.tool_runs == 3 && log.changed);
    effects::fold(log, "user.message", "normal", "", "{}", 102);
    assert(log.turn == 2 && log.tool_runs == 0 && log.bytes == 203);
}
