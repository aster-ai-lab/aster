import std;
import json;
import sync;
import channel;
import aster_core;
import aster_skills;

fn check_commands(catalog: const u8[:], guide: const u8[:]) {
    var table: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, issue = json::parse(catalog, table, decoded);
    assert(issue.len == 0 && value::is_array(list));
    guard list else { assert(false); return; }
    var count = 0;
    json::each(list) { item =>
        let name = value::text(item, "name");
        assert(name.len > 0 && find(guide, str("`/", name, "`")[..]) >= 0);
        count++;
    }
    assert(count > 0);
}

fn test_self_awareness_documents_every_advertised_command() {
    var run = agent::Run { owner: 1, session: "help", workspace: "", client_workspace: "", root: "", directory: "",
        model: config::Model { .. }, provider: config::Provider { .. }, role: "", mode: 3,
        cancel: sync::cancel_token_new(), replies: channel::ByteChannel { id: 0 }, .. };
    defer sync::cancel_token_release(run.cancel);
    var table: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let args, issue = json::parse("""{"skill_name":"self-awareness"}""", table, decoded);
    assert(issue.len == 0);
    var doc = skill::Document { .. };
    var body: u8[>..] = [];
    assert(skills::load(run, args, doc, body));
    assert(doc.name[..] == "self-awareness" && doc.content[..] == body[..] && !doc.scoped && doc.rules.len == 0);
    check_commands(commands::global(), body);
    check_commands(commands::session(), body);
    for rule in ["Skill", "Skill(self-awareness)", "Skill(self-*)"] {
        run.denies.clear();
        run.denies.append(rule);
        var hidden: u8[>..] = [];
        var denied = skill::Document { .. };
        assert(!skills::load(run, args, denied, hidden) && hidden.len == 0 && denied.content.len == 0);
    }
}
