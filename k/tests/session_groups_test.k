import std;
import aster_core;

fn test_grouped_threads_are_harness_project_session_ordered() {
    let rows = """{"threads":[{"id":"aster:a","agentId":"aster","cwd":"/work/one","title":"A"},{"id":"codex:b","agentId":"codex","cwd":"/work/one","title":"B"},{"id":"aster:c","agentId":"aster","cwd":"/work/two","title":"C"},{"id":"aster:d","agentId":"aster","cwd":null,"title":"D"}]}""";
    var out: u8[>..] = [];
    assert(session_groups::grouped_json(rows, "", out));
    assert(find(out, "\"harnessId\":\"aster\"") >= 0);
    assert(find(out, "\"harnessId\":\"codex\"") >= 0);
    assert(find(out, "\"name\":\"one\"") >= 0);
    assert(find(out, "\"name\":\"Unassigned\"") >= 0);
    assert(find(out, "\"threadCount\":4") >= 0);
}

fn test_group_state_latest_record_controls_visibility() {
    let rows = """[{"id":"aster:a","agentId":"aster","cwd":"/work/one","title":"A"}]""";
    let state = "{\"key\":\"harness:aster\",\"collapsed\":true,\"hidden\":false}\n{\"key\":\"project:aster:/work/one\",\"collapsed\":false,\"hidden\":true}\n{\"key\":\"project:aster:/work/one\",\"collapsed\":true,\"hidden\":false}\n";
    var out: u8[>..] = [];
    assert(session_groups::grouped_json(rows, state, out));
    assert(find(out, "\"collapsed\":true") >= 0);
    assert(find(out, "\"hidden\":false") >= 0);
    var next: u8[>..] = [];
    assert(session_groups::append_state(state, "harness:aster", false, true, next));
    assert(find(next, "\"hidden\":true") >= 0);
}
