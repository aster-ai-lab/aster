import std;
import json;
import text.unicode;
import aster_core;

fn test_program_preflight_rewrites_export_without_touching_strings() {
    let src = """export default async function run(ctx,i){ /* new Function('x') */ return ["eval()",ctx.tools.fetch, /import\(/]; }""";
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    assert(programs::preflight(src, out, err));
    assert(out[..] == src[15..] && err.len == 0);
    for text in [
        "async function run(ctx){return eval('x')}",
        "async function run(){ return globalThis /* test */ . Function('return 1'); }",
        "async function run(){return new Worker('x')}",
        "async function run(){return (fetch) /* test */ ('x')}",
        "async function run(){return import('module')}",
        "async function run(){return ctx.web_fetch({})}",
        "function wrong(){}",
        "function run(){ return \x60foo \x24{eval('1')}\x60 }"
    ] {
        var bad: u8[>..] = [];
        var message: u8[>..] = [];
        assert(!programs::preflight(text, bad, message) && bad.len == 0 && message.len > 0);
    }
}

fn test_program_capabilities_are_intersected() {
    var script = programs::Script { .. };
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let args, error = json::parse("""{"mode":"grep","tasks":[{},{}]}""", nodes, bytes);
    assert(error.len == 0);
    assert(!programs::permitted(script, "program", args));
    assert(!programs::permitted(script, "parallel_task", args));
    assert(!programs::permitted(script, "task", args));
    assert(programs::permitted(script, "read", args));
    script.allowed.append("\ngrep\nls\n");
    assert(programs::permitted(script, "search", args));
    assert(programs::permitted(script, "ls", args));
    assert(!programs::permitted(script, "write", args));
    assert(!programs::permitted(script, "read", args));
    assert(!programs::permitted(script, "", args));
    assert(!programs::permitted(script, "ls\n", args));
    assert(policy::script_call(true, true, true, false, 1, 2, false));
    assert(!policy::script_call(true, true, true, true, 1, 2, false));
    assert(!policy::script_call(true, false, false, false, 1, 2, false));
    assert(!policy::script_call(true, true, true, false, 2, 2, false));
    assert(!policy::script_call(true, true, true, false, 0, 2, true));
}

fn test_program_tool_output_does_not_swallow_footer_like_data() {
    var text: u8[>..] = [];
    let output = "     1\tfirst\n     2\t[End of file: final line ending is LF.]\n[End of file: final line ending is LF.]";
    assert(programs::read_payload(output, text) == 2);
    assert(text[..] == "first\n[End of file: final line ending is LF.]\n");
    var receipt: u8[>..] = [];
    let body = programs::outcome("read", 0, "     1\t桥\n[footer]", 9, receipt, 1);
    assert(find(body, "\"truncated\":true") >= 0 && unicode::valid_utf8(body));
    assert(find(receipt, "output_bytes=7") >= 0);
    var report: u8[>..] = [];
    programs::bound("一二三四五六七八九十", 21, report);
    assert(report.len <= 21 && unicode::valid_utf8(report) && ends_with(report, "[output truncated]"));
}
