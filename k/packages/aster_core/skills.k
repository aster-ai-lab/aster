namespace skills;
import std;
import os;
import path;
import json;
import text.unicode;
import aster_os;
import aster_skills;
import .turn;
import .config;
import .plugin_content;
import .permission_rules;
import .store;
import .value;

const SELF_AWARENESS = "self-awareness";
const SUMMARY = "Read-only reference for agent commands, terminal shortcuts, desktop capabilities and safe ACL changes.";
const GUIDE = """
Explain the user's current client in their language and preserve its displayed brand.
This reference grants no permissions. Answer from it without running tools or changing files.

## Shared Core and ACP
Use the active session's advertised commands and tools as the authority for availability.
`/help` shows help. `/model` inspects the model or requests a switch through the client.
`/tools` lists tools and `/mcp` lists connected MCP servers.
`/history` reports conversation statistics. `/cost` reports usage and estimated cost.
`/goal` manages a persistent objective. `/tasks` inspects or stops background tasks.
`/memory` manages stored memories. `/flush` saves memory and `/dream` consolidates it.
`/compact` requests context compaction. `/clear` clears conversation history.
Commands that change state require user intent. Host policy and explicit denials still apply.

## Terminal only
Ctrl+P opens commands, Ctrl+. shows shortcuts and Shift+Tab cycles available modes.
`/btw` asks a side question within an active session when the backend supports it.
Desktop and Studio may expose different controls, credentials and workspace tools.
Use the host's advertised capabilities. Do not assume terminal shortcuts work in a desktop window.

## Safe ACL editing
1. Explain the minimal change and obtain authorization before any edit. Use ACL only.
2. Confirm the active trusted user file (normally ~/.aster/config.acl). An explicit --config
   or ASTER_CONFIG selects another file and suppresses repository layers. Never promote
   untrusted workspace .aster/config.acl settings to host policy or weaken enforced settings.
3. Have the user make a private backup outside the workspace and version control, preserving
   file permissions. Never print secrets, place credentials in a prompt or paste a whole file.
4. Change a private copy first. Validate it with the client's ACL loader in a fresh session
   and confirm the expected model and permissions without sending a prompt. Stop on errors.
5. Replace the original only after validation. Reopen the client, verify the effective settings
   and restore the backup if a check fails. Never claim validation without observing it.
""";

struct Slice { start: i64, end: i64 }
struct Entry {
    name: u8[..256] = "",
    description: Slice,
    file: Slice,
    digest: Slice,
    disabled: bool,
    published: i64,
    inline_index: i64 = -1,
}
struct Folder { name: Slice, depth: i64 }
root struct Registry {
    entries: Entry[>..] = [],
    bytes_for_entries: u8[>..] = [],
    root_paths: u8[>..] = [],
    seen: u8[>..] = [],
    bytes: i64 = 0,
    count: i64 = 0,
    folders: i64 = 0,
}

fn put(data: u8[>..]&, text: const u8[:]) -> Slice {
    let start = data.len;
    data.append(text);
    return Slice { start: start, end: data.len };
}

fn get(r: const Registry&, field: Slice) -> const u8[:] {
    return r.bytes_for_entries[field.start..field.end];
}

fn nested(dir: const u8[:], child: const u8[:]) -> bool {
    return starts_with(child, dir) && child.len > dir.len && contains("/\\", child[dir.len]);
}

fn key(file: const u8[:]) -> const u8[:] {
    let name = path::base(file);
    if ends_with(name, ".md") { return name[..name.len - 3]; }
    return name;
}

fn index_of(r: const Registry&, name: const u8[:]) -> i64 {
    for entry, i in r.entries { if entry.name[..] == name { return i; } }
    return -1;
}

fn admit(r: Registry&, run: const agent::Run&, file: const u8[:], published: i64 = -1) {
    if r.bytes >= 16777216 || r.count >= 2048 || file.len > 7000 || !config::clean(file) ||
        permissions::read_denied(run.denies, run.workspace, file) { return; }
    r.count++;
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 262144, raw) { return; }
    r.bytes += raw.len;
    var doc = skill::Document { .. };
    if !skill::parse(raw, key(file), doc) { return; }
    register(r, doc, file, raw, published, -1);
}

fn register(r: Registry&, doc: const skill::Document&, file: const u8[:], raw: const u8[:], published: i64, inline_index: i64) {
    if doc.name[..] == SELF_AWARENESS { return; }
    let hash = plugin::digest(raw);
    let description = put(r.bytes_for_entries, doc.description);
    let location = put(r.bytes_for_entries, file);
    let checksum = put(r.bytes_for_entries, hash);
    var item = Entry { description: description, file: location, digest: checksum,
        disabled: doc.disabled, published: published, inline_index: inline_index, .. };
    item.name.append(doc.name);
    let i = index_of(r, doc.name);
    if i >= 0 { r.entries[i] = copy(item); }
    else { r.entries.push(copy(item)); }
}

fn visit(r: Registry&, run: const agent::Run&, dir: const u8[:], base: const u8[:] = "") {
    var root: u8[>..] = [];
    if !realpath(dir, root) || !config::clean(root) || stat_kind(root, false) != 2 || (base.len > 0 && !nested(base, root)) { return; }
    let mark = str("\n", root[..], "\n");
    if find(r.root_paths[..], mark[..]) >= 0 { return; }
    r.root_paths.append(mark);
    var queue: Folder[>..] = [];
    var names: u8[>..] = [];
    queue.push(Folder { name: put(names, root), depth: 0 });
    var pos = 0;
    while pos < queue.len && r.folders < 4096 && r.count < 2048 && r.bytes < 16777216 {
        let current = queue[pos];
        let name = str(names[current.name.start..current.name.end]);
        pos++;
        r.folders++;
        let stamp = str("\n", name[..], "\n");
        if find(r.seen[..], stamp[..]) >= 0 { continue; }
        r.seen.append(stamp);
        var items: dirscan::Entry[>..] = [];
        if !dirscan::read(name, items) { continue; }
        sort(items[..]) { a,b => compare(a.name[..], b.name[..]) < 0 }
        for item in items {
            if !config::clean(item.name) || !unicode::valid_utf8(item.name) { continue; }
            let requested = config::join_path(name, item.name);
            var file: u8[>..] = [];
            if !realpath(requested, file) || !nested(root, file) || !config::clean(file) { continue; }
            let kind = stat_kind(file, false);
            if kind == 2 {
                if current.depth < 64 && queue.len < 4096 { queue.push(Folder { name: put(names, file), depth: current.depth + 1 }); }
            } else if kind == 1 {
                if current.depth > 0 && item.name[..] != "SKILL.md" { continue; }
                if current.depth == 0 {
                    if !ends_with(item.name, ".md") { continue; }
                    let stem = permissions::lowercase(key(item.name));
                    if find(" readme license notice changelog contributing ", str(" ", stem[..], " ")[..]) >= 0 { continue; }
                }
                admit(r, run, file);
            }
        }
    }
}

fn defaults(r: Registry&, run: const agent::Run&, base: const u8[:], home: bool) {
    var canonical: u8[>..] = [];
    if base.len == 0 || !realpath(base, canonical) { return; }
    for rel in ["skills", ".agents/skills", ".claude/skills", ".codex/skills", ".kstudio/skills", ".aster/skills"] {
        if !home && rel == ".kstudio/skills" { continue; }
        if rel == ".codex/skills" && config::env_flag("ASTER_DISABLE_CODEX_SKILLS") { continue; }
        if rel == ".claude/skills" && config::env_flag("ASTER_DISABLE_CLAUDE_SKILLS") { continue; }
        visit(r, run, config::join_path(canonical, rel), canonical);
    }
}

fn discover(run: const agent::Run&, r: Registry&) {
    if permissions::matches(run.denies, "Skill", true) { return; }
    r.entries.push(Entry { name: SELF_AWARENESS, description: put(r.bytes_for_entries, SUMMARY), published: -1, .. });
    defaults(r, run, config::home(), true);
    for dir in split(run.skill_dirs, '\n') {
        if dir.len == 0 { continue; }
        if path::is_abs(dir) { visit(r, run, dir); }
        else { visit(r, run, config::join_path(run.workspace, dir)); }
    }
    // Recheck the canonical root on every use after parsing workspace ACL.
    for dir in split(run.local_skills, '\n') {
        if dir.len > 0 { visit(r, run, dir, run.workspace); }
    }
    defaults(r, run, run.workspace, false);
    for entry, index in run.surfaces {
        if entry.kind != "skill" || !plugin::workspace_ok(run.plugins, run.workspace) || !plugin::valid_surface(run.plugins, entry) { continue; }
        let file = config::join_path(entry.directory, if entry.entry.len != 0 { entry.entry } else { "SKILL.md" });
        admit(r, run, file, index);
    }
    for item, index in run.inline_skills {
        var doc = skill::Document { .. };
        if skill::parse(item.document, "", doc) && doc.name[..] == item.name {
            register(r, doc, "", item.document, -1, index);
        }
    }
    sort(r.entries[..]) { a,b => compare(a.name[..], b.name[..]) < 0 }
}

fn catalog(run: const agent::Run&, out: u8[>..]&) {
    var r = Registry { .. };
    discover(run, r);
    for e in r.entries {
        if e.disabled { continue; }
        let description = unicode::truncate_utf8(get(r, e.description), 1024);
        let entry = str("\n- ", value::quoted(e.name)[..], ": ", value::quoted(description)[..]);
        if out.len + entry.len <= 16384 { out.append(entry); }
    }
}

fn load(run: const agent::Run&, args: json::Node?, doc: skill::Document&, message: u8[>..]&) -> bool {
    let name = value::text(args, "skill_name");
    if name.len == 0 || name.len > 256 || !value::fields(args, " skill_name prompt ") { return false; }
    let prompt = trim(value::text(args, "prompt"));
    if prompt.len > 65536 { return false; }
    // Return immutable reference text directly. No filesystem lookup, child turn or grant.
    if name == SELF_AWARENESS {
        if permissions::matches(run.denies, "Skill", true, run.workspace, args) { return false; }
        doc.name.append(SELF_AWARENESS);
        doc.description.append(SUMMARY);
        doc.content.append(GUIDE);
        message.append(GUIDE);
        return true;
    }
    var r = Registry { .. };
    discover(run, r);
    let i = index_of(r, name);
    if i < 0 || r.entries[i].disabled { return false; }
    let e = r.entries[i];
    var raw: u8[>..] = [];
    let file = get(r, e.file);
    if e.inline_index >= 0 {
        for item, at in run.inline_skills { if at == e.inline_index { raw.append(item.document); } }
    } else if !store::read_bounded(file, 262144, raw) { return false; }
    if plugin::digest(raw)[..] != get(r, e.digest) || !skill::parse(raw, key(file), doc) ||
        doc.name[..] != name || doc.disabled { return false; }
    if e.published >= 0 {
        var accepted = false;
        for surface, at in run.surfaces { if at == e.published { accepted = plugin::valid_surface(run.plugins, surface); } }
        if !accepted { return false; }
    }
    format(message, "Skill ", value::quoted(name)[..], " is active for this request. Follow its instructions once, subject to all existing permissions.\n",
        doc.description[..]);
    if e.inline_index < 0 {
        format(message, "\nSkill directory (SKILL_DIR): ", path::dir(file),
            "\nUse SKILL_DIR for the skill's own bundled assets.");
    }
    format(message, " Workspace paths are relative to the workspace root. Existing path and tool permissions apply.\n\n",
        doc.content[..], "\n\nUser request:\n", if prompt.len > 0 { prompt } else { "Follow the skill." });
    return true;
}
