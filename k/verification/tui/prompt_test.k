import std;
import os;
import json;
import aster_json;
import aster_cli;
import aster_cli.persistence;
import aster_core.config_paths;

fn parsed_prompt(source: cli::PromptSource, input: const u8[:]) -> u8[>..] {
    var options = cli::Options { source: source, single: true, .. };
    options.prompt.append(input);
    var raw: u8[>..] = [];
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let blocks, error = cli::read_prompt(options, raw, nodes, strings);
    guard blocks else { assert(error.len > 0); return []; }
    assert(error.len == 0);
    return value::encode(blocks);
}

fn test_headless_prompt_sources() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster prompt 提示-", dir));
    defer { os::remove_dir_all(dir); }
    let text = config::join_path(dir, "输入 内容.JSON");
    let structured = config::join_path(dir, "输入 内容.json");
    let source = "　\r\n你好\t ";
    let expected = """[{"type":"text","text":"你好"}]""";
    assert(write_file(text, source));
    assert(parsed_prompt(.Text, source)[..] == expected);
    assert(parsed_prompt(.File, text)[..] == expected);
    let blocks = """[{"type":"text","text":" first "},{"type":"image","mimeType":"image/png","data":"YQ=="},{"type":"text","text":"第二"}]""";
    let wrapper = str("{\"type\":\"acp\",\"content\":", blocks, "}");
    assert(write_file(structured, wrapper));
    assert(parsed_prompt(.File, structured)[..] == blocks);
    assert(parsed_prompt(.Json, wrapper)[..] == blocks);
    assert(parsed_prompt(.Json, blocks)[..] == blocks);
    assert(write_file(text, "\xff"));
    assert(parsed_prompt(.File, text).len == 0);
    assert(parsed_prompt(.File, dir).len == 0);
    assert(parsed_prompt(.Text, "　\t").len == 0);
}

fn test_headless_prompt_rejects_unsupported_or_invalid_content() {
    for invalid in ["[]", "{}", "[", "true", """{"type":"acp","content":null}""",
         """{"type":"other","content":[{"type":"text","text":"ok"}]}""",
         """[{"type":"text","text":false}]""",
         """[{"type":"text","text":"ok"},{"type":"audio","data":"YQ=="}]""",
         """[{"type":"image","mimeType":"image/svg+xml","data":"YQ=="}]""",
         """[{"type":"image","mimeType":"image/png","data":"bad"}]"""] {
        assert(parsed_prompt(.Json, invalid).len == 0);
    }
}

fn test_headless_manual_title_survives_resume() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster title 标题-", dir));
    defer { os::remove_dir_all(dir); }
    var journal = projection::Journal { .. };
    journal.summary.append(config::join_path(dir, "summary.json"));
    let data = """{"num_messages":2,"title_is_manual":true,"generated_title":"手工标题"}""";
    assert(write_file(journal.summary, data));
    assert(projection::patch(journal, "自动标题", false));
    var raw: u8[>..] = [];
    assert(read_file(journal.summary, raw) && raw[..] == data);
    assert(projection::patch(journal, "", true));
    raw.clear();
    assert(read_file(journal.summary, raw));
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let summary, error = json::parse(raw, nodes, strings);
    assert(error.len == 0 && value::number(summary, "num_messages") == 3);
    assert(value::text(summary, "generated_title") == "手工标题" && value::flag(summary, "title_is_manual"));
}
