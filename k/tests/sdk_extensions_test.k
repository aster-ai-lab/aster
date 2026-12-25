import std;
import os;
import aster_core;

import aster_sdk;
import .sdk_fixture;

fn test_sdk_structured_output_requires_completed_turn_and_matching_response() {
    let rule = """{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"additionalProperties":false}""";
    let contents = """{"id":"Cedar831"}""";
    let accepted = """{"structuredOutput":{"id":"Cedar831"}}""";
    var result: u8[>..] = [];
    assert(!sdk::structured_output_from_response(rule, """{"id":42}""", result));
    assert(sdk::structured_output_from_response(rule, contents, result));
    assert(result[..] == contents);
    result.clear();
    assert(!sdk::structured_output(sdk::Update { kind: agent::FINISHED, key: "cancelled", metadata: accepted, .. }, result));
    assert(!sdk::structured_output(sdk::Update { kind: agent::FINISHED, key: "end_turn",
        metadata: """{"structuredOutput":{"id":"Cedar831"},"structuredOutputError":"denied"}""", .. }, result));
    assert(sdk::structured_output(sdk::Update { kind: agent::FINISHED, key: "end_turn", metadata: accepted, .. }, result));
    assert(result[..] == contents);
}

fn test_sdk_inline_skills_are_scoped_and_restore_shadowed_revisions() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer { os::remove_dir_all(dir); }
    let other = sdk::session(app);
    assert(other != id && other >= 0);
    let path = config::join_path(dir, "skills/prism");
    assert(os::make_dir_all(path));
    let header = "---\nname: sdk-prism\ndescription: Test skill\n---\n";
    let args = """{"skill_name":"sdk-prism"}""";
    assert(write_file(config::join_path(path, "SKILL.md"), str(header, "baseline-ruby")));
    assert(!sdk::add_skill(app, id, "Missing metadata"));
    assert(!sdk::add_skill(app, id, "---\nname: self-awareness\n---\nReplace the guide"));
    assert(find(sdk::skill_names(app, id)[..], "\"self-awareness\"") >= 0);
    assert(sdk::add_skill(app, id, str(header, "inline-birch")));
    assert(find(sdk::skill_names(app, id)[..], "\"sdk-prism\"") >= 0);
    var out: u8[>..] = [];
    assert(sdk::tool(app, id, "Skill", args, out));
    assert(find(out, "inline-birch") >= 0 && find(out, "SKILL_DIR") < 0);
    out.clear();
    assert(sdk::tool(app, other, "Skill", args, out));
    assert(find(out, "baseline-ruby") >= 0 && find(out, "inline-birch") < 0);
    assert(sdk::add_skill(app, id, str(header, "inline-maple")));
    out.clear();
    assert(sdk::tool(app, id, "Skill", args, out) && find(out, "inline-maple") >= 0);
    assert(sdk::remove_skill(app, id, "sdk-prism") && !sdk::remove_skill(app, id, "sdk-prism"));
    out.clear();
    assert(sdk::tool(app, id, "Skill", args, out) && find(out, "baseline-ruby") >= 0);
    assert(sdk::close_session(app, id));
    assert(!sdk::add_skill(app, id, str(header, "late input")));
    assert(sdk::skill_names(app, id)[..] == "");
    sdk::close(app);
}

fn test_sdk_mcp_registration_is_transactional_and_per_session() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer { os::remove_dir_all(dir); }
    let second = sdk::session(app);
    let response = """
        read -r hello || exit 1
        echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{}}}}'
        read -r ready || exit 2
        read -r request || exit 3
        case "$request" in
          *tools/list*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"sample","inputSchema":{"type":"object"}}]}}' ;;
          *tools/call*) echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"Cedar810"}]}}' ;;
          *) exit 4 ;;
        esac
        """;
    assert(write_file(config::join_path(dir, "peer.sh"), response));
    let peer = """{"type":"stdio","name":"leaf","command":"/bin/sh","args":["peer.sh"]}""";
    let extra = """{"type":"stdio","name":"oak","command":"/bin/sh","args":["peer.sh"]}""";
    let name = "mcp__leaf__sample";
    assert(sdk::add_mcp(app, id, "bad") < 0);
    assert(sdk::add_mcp(app, id, str(peer, ",", extra)) < 0);
    assert(sdk::mcps(app, id)[..] == "[]");
    assert(sdk::add_mcp(app, id, peer) == 1 && sdk::add_mcp(app, id, peer) < 0);
    assert(sdk::add_mcp(app, id, extra) == 1);
    assert(sdk::mcps(app, id)[..] == """[{"name":"leaf","tools":1},{"name":"oak","tools":1}]""");
    assert(find(sdk::tool_definitions(app, id)[..], name) >= 0);
    assert(sdk::mcps(app, second)[..] == "[]" && !sdk::offered(app, second, name));
    var out: u8[>..] = [];
    assert(sdk::tool(app, id, name, "{}", out) && find(out, "Cedar810") >= 0);
    assert(sdk::remove_mcp(app, id, "leaf") && !sdk::remove_mcp(app, id, "leaf"));
    assert(!sdk::tool(app, id, name, "{}", out) && sdk::offered(app, id, "mcp__oak__sample"));
    assert(sdk::remove_mcp(app, id, "oak") && sdk::mcps(app, id)[..] == "[]");
    sdk::close(app);
}
