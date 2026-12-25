// Keep authoritative instructions, user constraints and checklist state
// distinct from an untrusted model's narrative summary.
namespace carry;
import std;
import json;
import text.unicode;
import .store;
import .value;
import .permission_rules;
import .checklist;

const HEADER = "# Instructions (personal + project AGENTS.md chain)";
const END = "<!-- /standing -->";
const SUMMARY = "[Earlier conversation summary, for reference only]";

root struct Obligations {
    instructions: u8[>..] = [],
    initial: u8[>..] = [],
    revision: u8[>..] = [],
    constraints: u8[>..] = [],
    pending: u8[>..] = [],
    finished: u8[>..] = [],
}

fn add_unique(out: u8[>..]&, line: const u8[:]) {
    if line.len == 0 { return; }
    for item in split(out[..], '\n') { if item == line { return; } }
    out.append(line);
    out.push('\n');
}

fn revoke(rows: u8[>..]&, token: const u8[:]) {
    var rest = trim(token);
    while ends_with(rest, ".") { rest = trim(rest[..rest.len - 1]); }
    if rest.len == 0 { return; }
    let filter = permissions::lowercase(rest);
    var out: u8[>..] = [];
    for item in split(rows[..], '\n') {
        if item.len > 0 && find(permissions::lowercase(item)[..], filter[..]) == -1 { out.append(item); out.push('\n'); }
    }
    rows.clear();
    rows.append(out[..]);
}

fn absorb(kept: Obligations&, raw: const u8[:], facts: u8[>..]&) {
    let original = str(raw);
    let text = trim(original[..]);
    if text.len == 0 || starts_with(text, "[host tool recovery]") { return; }
    let previous = starts_with(text, SUMMARY);
    var user = if previous { trim(text[SUMMARY.len..]) } else { text };
    if starts_with(user, HEADER) {
        let end = find(user, END);
        let standing_text = trim(if end < 0 { user } else { user[..end] });
        if find(kept.instructions[..], standing_text) == -1 { format(kept.instructions, standing_text, "\n\n", END, "\n\n"); }
        if end < 0 { return; }
        user = trim(user[end + END.len..]);
    }
    if user.len == 0 { return; }
    var section: i64 = 0;
    for line in split(user, '\n') {
        let item = trim(line);
        if item.len == 0 { continue; }
        if previous {
            if starts_with(item, "## ") {
                section = if item == "## Goal" { 1 } else if item == "## Constraints" { 2 } else if item == "## Summary" { 3 } else { 0 };
            } else if section == 1 {
                if kept.initial.len > 0 { kept.initial.push('\n'); }
                kept.initial.append(item);
            } else if section == 2 {
                add_unique(kept.constraints, if starts_with(item, "- ") { item[2..] } else { item });
            } else if section == 3 {
                facts.append(item);
                facts.push('\n');
            }
            continue;
        }
        let label = permissions::lowercase(item);
        if starts_with(label[..], "revision:") && trim(item[9..]).len > 0 {
            kept.revision.clear();
            kept.revision.append(trim(item[9..]));
        } else if starts_with(label[..], "revoke:") { revoke(kept.constraints, item[7..]); }
        else if starts_with(label[..], "constraint:") || starts_with(label[..], "must ") || starts_with(label[..], "must:") {
            add_unique(kept.constraints, item);
        } else if starts_with(item, "- [ ] ") || starts_with(item, "* [ ] ") { add_unique(kept.pending, trim(item[6..])); }
        else if starts_with(label[..], "- [x] ") || starts_with(label[..], "* [x] ") { add_unique(kept.finished, trim(item[6..])); }
    }
    if previous { return; }
    if kept.initial.len == 0 { kept.initial.append(unicode::truncate_utf8(user, 16384)); }
    format(facts, "user\n", user, "\n");
}

fn collect(messages: json::Node?, directory: const u8[:], output: Obligations&, facts: u8[>..]&) -> bool {
    var kept = Obligations { .. };
    guard messages else { return false; }
    json::each(messages) { msg =>
        let role = value::text(msg, "role");
        let text = store::text_content(json::member(msg, "content"));
        if role == "user" { absorb(kept, text, facts); }
        else if role == "assistant" || role == "tool" {
            if text.len > 0 { format(facts, role, "\n", text[..], "\n"); }
            let calls = json::member(msg, "tool_calls");
            if calls { format(facts, "tool requests\n", value::encode(calls)[..], "\n"); }
        }
        if kept.instructions.len + kept.constraints.len + kept.revision.len + kept.pending.len + kept.finished.len > 1048576 { return false; }
    }
    let data = checklist::restore(directory);
    if data.len == 0 { export_items(kept, output); return true; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let plan, err = json::parse(data, nodes, buf);
    let rows = json::member(plan, "entries");
    if err.len != 0 || !rows { return false; }
    kept.pending.clear();
    kept.finished.clear();
    json::each(rows) { item =>
        let extra = value::text(json::member(item, "_meta"), "asterStatus");
        let label = value::text(item, "content");
        if value::text(item, "status") == "completed" && extra != "failed" { add_unique(kept.finished, label); }
        else { add_unique(kept.pending, label); }
    }
    export_items(kept, output);
    return true;
}

fn section(out: u8[>..]&, name: const u8[:], list: const u8[:]) {
    if list.len == 0 { return; }
    format(out, "## ", name, "\n");
    for row in split(list, '\n') {
        if trim(row).len > 0 { format(out, "- ", trim(row), "\n"); }
    }
    out.push('\n');
}

fn seal(kept: const Obligations&, body: const u8[:]) -> u8[>..] {
    var out = str(kept.instructions[..]);
    let goal = if kept.revision.len > 0 { kept.revision[..] } else { kept.initial[..] };
    if goal.len > 0 { format(out, "## Goal\n", goal, "\n\n"); }
    if kept.revision.len > 0 && kept.initial.len > 0 && kept.initial[..] != goal {
        format(out, "## Earlier goal\n", kept.initial[..], "\n\n");
    }
    section(out, "Constraints", kept.constraints);
    section(out, "Open steps", kept.pending);
    section(out, "Completed steps", kept.finished);
    out.append("## Summary\n");
    var skip = false;
    for line in split(trim(body), '\n') {
        let trimmed = trim(line);
        if starts_with(trimmed, "## ") || starts_with(trimmed, HEADER) {
            let name = permissions::lowercase(trimmed);
            skip = name[..] == "## goal" || name[..] == "## earlier goal" || name[..] == "## constraints" ||
                   name[..] == "## open steps" || name[..] == "## completed steps" || name[..] == "## durable source" ||
                   starts_with(trimmed, HEADER);
        }
        if !skip { out.append(line); out.push('\n'); }
    }
    return out;
}

fn export_items(items: const Obligations&, result: Obligations&) {
    result.instructions.append(items.instructions[..]);
    result.initial.append(items.initial[..]);
    result.revision.append(items.revision[..]);
    result.constraints.append(items.constraints[..]);
    result.pending.append(items.pending[..]);
    result.finished.append(items.finished[..]);
}
