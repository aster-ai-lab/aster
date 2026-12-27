// Report the same registries a turn uses. Request parameters must never name
// a filesystem root, grant a capability or select a different publication.
import std;
import json;
import text.unicode;
import aster_core;
import .protocol;

const RESOURCE_SCHEMA = "aster.acp.session-resources.v1";

struct ResourceList {
    count: i64 = 0,
    truncated: bool = false,
    data: u8[>..] = [],
}

fn resource_row(rows: ResourceList&, name: const u8[:], detail: const u8[:]) {
    if rows.truncated { return; }
    var text: u8[>..] = [];
    for c in unicode::truncate_utf8(detail, 1024) {
        text.push(if c < 32 || c == 127 { ' ' } else { c });
    }
    let item = str("{\"name\":", value::quoted(name)[..], ",\"detail\":", value::quoted(text)[..], "}");
    if rows.count >= 512 || rows.data.len + item.len + 1 > 131072 { rows.truncated = true; return; }
    if rows.count > 0 { rows.data.push(','); }
    rows.data.append(item[..]);
    rows.count++;
}

fn installed_plugins(run: const agent::Run&, rows: ResourceList&) -> bool {
    let scope = run.plugins;
    if scope.handle == 0 { return true; }
    var data: u8[>..] = [];
    if !plugin::regular(scope.store_root, plugin::SNAPSHOT, false) ||
       !store::read_bounded(config::join_path(scope.store_root, plugin::SNAPSHOT), 65536, data) ||
       plugin::digest(data)[..] != scope.receipt { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let selection, error = json::parse(data, nodes, strings);
    let packages = json::member(selection, "packages");
    guard packages else { return false; }
    if error.len != 0 || !value::is_array(packages) { return false; }
    json::each(packages) { cursor =>
        resource_row(rows, value::text(cursor, "packageId"), str("generation ", value::number(cursor, "generation")));
    }
    for surface in run.surfaces {
        if !plugin::valid_surface(scope, surface) { return false; }
        resource_row(rows, surface.name, surface.kind);
    }
    return plugin::unchanged(scope);
}

fn hook_phase(phase: i64) -> const u8[:] {
    if phase == governance::PRE_TOOL_USE { return "PreToolUse"; }
    if phase == governance::POST_TOOL_USE { return "PostToolUse"; }
    if phase == governance::GENERATE_START { return "GenerateStart"; }
    if phase == governance::GENERATE_END { return "GenerateEnd"; }
    if phase == governance::PERMISSION_REQUEST { return "PermissionRequest"; }
    if phase == governance::PRE_PROMPT { return "PrePrompt"; }
    if phase == governance::POST_RESPONSE { return "PostResponse"; }
    if phase == governance::PRE_COMPACT { return "PreCompact"; }
    if phase == governance::POST_COMPACT { return "PostCompact"; }
    return "Unknown event";
}

fn resources(server: Server&, cat: const config::Catalog&, index: i64, id: const u8[:], params: json::Node?) {
    let topic = value::text(params, "topic");
    if index < 0 || !value::fields(params, " schema sessionId topic ") ||
       value::text(params, "schema") != RESOURCE_SCHEMA ||
       (topic != "plugins" && topic != "skills" && topic != "workflows" && topic != "hooks") {
        invalid(id, "Invalid session resource query"); return;
    }
    let s: Session& = server.sessions[index];
    if s.active || s.maintenance != 0 || s.source_review || s.id[..] != value::text(params, "sessionId") ||
       !plugin::unchanged(server.plugins) || (server.plugins.handle != 0 && !plugin::workspace_ok(server.plugins, s.workspace)) {
        invalid(id, "Session resources unavailable"); return;
    }
    let selected = cat.models[s.model];
    let run = agent::Run {
        owner: index, session: s.id, workspace: s.workspace, client_workspace: s.client_workspace, root: s.state,
        directory: s.directory, model: selected, provider: cat.providers[selected.provider],
        role: s.role, mode: s.mode, cancel: s.cancel, replies: s.replies,
        plugins: server.plugins, surfaces: server.surfaces[..],
        skill_dirs: cat.skill_dirs[..], local_skills: cat.local_skills[..], denies: s.denies, allows: s.allows,
        governance: copy(server.governance),
    };
    var rows = ResourceList { .. };
    if topic == "plugins" {
        if !installed_plugins(run, rows) { invalid(id, "Publication unavailable"); return; }
    } else if topic == "hooks" {
        for hook in run.governance.hooks {
            resource_row(rows, hook.id, str(hook_phase(hook.phase), "  ", hook.tool[..], "  priority ", hook.priority));
        }
    } else {
        var registry = skills::Registry { .. };
        skills::discover(run, registry);
        for item in registry.entries {
            if item.disabled && topic == "workflows" { continue; }
            let label = if item.disabled { "disabled" } else if item.published >= 0 { "plugin" }
                else if item.name[..] == skills::SELF_AWARENESS { "built-in" } else { "installed" };
            resource_row(rows, item.name, str(label, "  ", skills::get(registry, item.description)));
        }
    }
    send_result(id, str("{\"schema\":\"", RESOURCE_SCHEMA, "\",\"sessionId\":", value::quoted(s.id)[..],
        ",\"topic\":\"", topic, "\",\"items\":[", rows.data[..], "],\"truncated\":", rows.truncated, "}"));
}
