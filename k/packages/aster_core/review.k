// Engineering review is explicit host input. Target bytes are checked at
// admission under the session lease. A stale scope cannot settle a finding.
namespace review;
import std;
import os;
import path;
import json;
import .value;
import .workspace;
import .store;
import .effect_log;
import .engineering;
import .goal_facts;
import .goal_plan;
import .snapshot;
import .snapshot_wal;

const STORE = "aster.code.session-review-store.v1";
const SCHEMA = "aster.code.session-review-finding.v1";
const LIMIT = 67108864;

struct Finding {
    id: u8[..256] = "",
    start: i64,
    size: i64,
}

root struct Findings {
    list: Finding[>..] = [],
    bytes: u8[>..] = [],
}

fn identifier(text: const u8[:]) -> bool {
    return text.len > 0 && text.len <= 256 && !contains(text, '\r') && !contains(text, '\n') && !contains(text, 0);
}

fn note(text: const u8[:]) -> bool {
    return text.len > 0 && text.len <= 16384 && !contains(text, 0);
}

fn scenario(name: const u8[:]) -> bool {
    return name == "engineering.change" || name == "engineering.workspace";
}

fn target(workspace: const u8[:], paths: json::Node?) -> u8[>..] {
    if !value::is_array(paths) { return str(""); }
    guard paths else { return str(""); }
    var names: u8[][>..] = [];
    json::each(paths) { entry =>
        let name, valid = json::as_string(entry);
        if !valid || name.len == 0 || name.len > 4096 || path::is_abs(name) || starts_with(name, "./") ||
            starts_with(name, ".\\") || names.len >= 256 { return str(""); }
        names.push(name);
    }
    if names.len == 0 { return str(""); }
    // Lexicographic UTF-8 order matches BTreeSet<String> on all platforms.
    var prior: u8[>..] = [];
    var entries = str("[");
    var total = 0;
    for index in names.len {
        var best: u8[>..] = [];
        for name in names {
            if compare(name, prior) > 0 && (best.len == 0 || compare(name, best) < 0) {
                best.clear();
                best.append(name);
            }
        }
        if best.len == 0 { return str(""); }
        var file: u8[>..] = [];
        var bytes: u8[>..] = [];
        if !tools::resolve(workspace, best, false, file, false, true) || !store::read_bounded(file, LIMIT - total, bytes) { return str(""); }
        total += bytes.len;
        let digest = effects::digest("aster.code.review-target-file.v1", bytes);
        if index != 0 { entries.push(','); }
        format(entries, "[", value::quoted(best)[..], ",\"", digest[..], "\"]");
        prior.clear();
        prior.append(best[..]);
    }
    entries.push(']');
    return effects::digest("aster.code.review-target.v1", entries);
}

fn subject(kind: const u8[:], uri: const u8[:]) -> u8[>..] {
    return str("{\"type\":\"opaque\",\"kind\":", value::quoted(kind)[..], ",\"uri\":", value::quoted(uri)[..], "}");
}

fn authorization(log: const effects::Journal&, root: const u8[:], policy: const u8[:], binding: json::Node?, digest: const u8[:]) -> u8[>..] {
    if !effects::valid_digest(digest) { return str(""); }
    let kind = value::text(binding, "type");
    if kind == "sessionTarget" && value::fields(binding, " type ") { return subject("engineering.target", digest); }
    if kind != "goalStep" || !value::fields(binding, " type goalId goalRevision planRevision stepId runId ") { return str(""); }
    var progress = durable::Progress { .. };
    if !durable::load(log, root, value::quoted(policy), progress) { return str(""); }
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let current, issue = json::parse(progress.view, nodes, bytes);
    let link = json::member(current, "binding");
    let gid = value::text(binding, "goalId");
    let rev = value::number(binding, "goalRevision");
    let plan_rev = value::number(binding, "planRevision");
    let step = value::text(binding, "stepId");
    let run = value::text(binding, "runId");
    var definition = plan::Definition { .. };
    if issue.len > 0 || value::text(current, "state") != "active" || !value::flag(current, "plan_accepted") ||
        gid != value::text(link, "goal_id") || rev != value::number(link, "goal_revision") || plan_rev != value::number(current, "plan_revision") ||
        run != progress.run[..] || step != progress.admitted_step[..] || progress.step != 0 ||
        !plan::build(json::member(current, "plan"), "", false, definition, true, "", json::member(current, "waits")) ||
        definition.ready[..] != step { return str(""); }
    let sequence = value::number(current, "goal_sequence");
    if progress.run_sequence != sequence { return str(""); }
    let body = str("[", value::quoted(digest)[..], ",", value::quoted(gid)[..], ",", rev, ",", plan_rev, ",",
        value::quoted(step)[..], ",", value::quoted(run)[..], "]");
    return subject("engineering.goal-step", effects::digest("aster.code.review-scope.v1", body));
}

fn put(items: Findings&, id: const u8[:], content: const u8[:], replace: bool) -> bool {
    if id.len > 256 { return false; }
    var next = Finding { start: items.bytes.len, size: content.len, .. };
    next.id.append(id);
    for entry, i in items.list {
        if entry.id[..] == id {
            if !replace { return false; }
            items.bytes.append(content);
            items.list[i] = next;
            return true;
        }
    }
    if items.list.len >= 256 { return false; }
    items.bytes.append(content);
    items.list.push(next);
    return true;
}

fn restore(store: json::Node?, sid: const u8[:], items: Findings&) -> bool {
    if !store || value::encode(store)[..] == "null" { return true; }
    let rows = json::member(store, "findings");
    if !value::fields(store, " schema sessionId findings ") || value::text(store, "schema") != STORE ||
        value::text(store, "sessionId") != sid || !value::is_array(rows) { return false; }
    guard rows else { return false; }
    json::each(rows) { row =>
        let id = value::text(row, "findingId");
        let stored = value::encode(row);
        if value::text(row, "schema") != SCHEMA || value::text(row, "sessionId") != sid ||
            !identifier(id) || !put(items, id, stored, false) { return false; }
    }
    return true;
}

fn draft(entry: json::Node?, sid: const u8[:], name: const u8[:], source: const u8[:], digest: const u8[:],
         bound: const u8[:], ms: i64, findings: Findings&) -> bool {
    let id = value::text(entry, "findingId");
    let level = value::text(entry, "severity");
    let category = value::text(entry, "category");
    let issue = value::text(entry, "claim");
    let evidence = value::text(entry, "evidence");
    if !value::fields(entry, " findingId severity category claim evidence subject quote suggestion ") ||
        !identifier(id) || !identifier(category) || !note(issue) || !note(evidence) ||
        (level != "info" && level != "warning" && level != "error" && level != "blocker") ||
        !durable::equal_payload(subject("engineering.target", digest), json::member(entry, "subject")) { return false; }
    var full = str("{\"schema\":\"", SCHEMA, "\",\"findingId\":", value::quoted(id)[..], ",\"sessionId\":", value::quoted(sid)[..],
        ",\"scenarioId\":", value::quoted(name)[..], ",\"status\":\"pending\",\"severity\":\"", level, "\",\"category\":",
        value::quoted(category)[..], ",\"claim\":", value::quoted(issue)[..], ",\"evidence\":", value::quoted(evidence)[..]);
    for field in ["quote", "suggestion"] {
        let item = json::member(entry, field);
        if item && value::encode(item)[..] != "null" {
            let text, valid = json::as_string(item);
            if !valid || !note(text) { return false; }
            format(full, ",\"", field, "\":", value::quoted(text)[..]);
        }
    }
    format(full, ",\"subject\":", bound, ",\"sourceReviewId\":", value::quoted(source)[..],
        ",\"observedAtMs\":", ms, ",\"updatedAtMs\":", ms, "}");
    return put(findings, id, full, true);
}

fn admit(log: const effects::Journal&, workspace: const u8[:], policy: const u8[:], params: json::Node?, now: i64,
         items: Findings&, out: u8[>..]&) -> bool {
    let name = value::text(params, "scenarioId");
    let source = value::text(params, "sourceReviewId");
    let pin = json::member(params, "target");
    let digest = value::text(pin, "digest");
    let drafts = json::member(params, "findings");
    if !value::fields(params, " sessionId scenarioId sourceReviewId workPolicyDigest target scope findings ") ||
        !value::fields(pin, " paths digest ") || !scenario(name) || !identifier(source) || !value::is_array(drafts) ||
        !effects::valid_digest(policy) || value::text(params, "workPolicyDigest") != policy { return false; }
    let bound = authorization(log, workspace, policy, json::member(params, "scope"), digest);
    if bound.len == 0 { return false; }
    guard drafts else { return false; }
    var count = 0;
    json::each(drafts) { item =>
        if !draft(item, log.subject, name, source, digest, bound, now, items) { return false; }
        count++;
    }
    if count == 0 || target(workspace, json::member(pin, "paths"))[..] != digest { return false; }
    format(out, "{\"admitted\":", count, "}");
    return true;
}

fn settle(log: const effects::Journal&, workspace: const u8[:], policy: const u8[:], params: json::Node?, now: i64,
          items: Findings&, out: u8[>..]&) -> bool {
    let id = value::text(params, "findingId");
    let action = json::member(params, "action");
    let kind = value::text(action, "type");
    if !value::fields(params, " sessionId findingId targetDigest scope action ") || !identifier(id) ||
        (kind != "address" && kind != "accept" && kind != "waive") { return false; }
    let bound = authorization(log, workspace, policy, json::member(params, "scope"), value::text(params, "targetDigest"));
    if bound.len == 0 { return false; }
    let who = if kind == "address" { "runId" } else { "reviewId" };
    let ref = value::text(action, who);
    if kind == "waive" {
        if !value::fields(action, " type ") { return false; }
    } else if !identifier(ref) || !value::fields(action, str(" type ", who, " ")) { return false; }
    let expected = if kind == "accept" { "addressed" } else { "pending" };
    let target = if kind == "address" { "addressed" } else if kind == "accept" { "accepted" } else { "waived" };
    for item, i in items.list {
        if item.id[..] != id { continue; }
        var nodes: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let stored, error = json::parse(items.bytes[item.start..item.start+item.size], nodes, bytes);
        guard stored else { return false; }
        if error.len > 0 || !scenario(value::text(stored, "scenarioId")) || value::text(stored, "status") != expected ||
            !durable::equal_payload(bound, json::member(stored, "subject")) || now < value::number(stored, "updatedAtMs") ||
            value::number(stored, "observedAtMs") < 1 || value::number(stored, "updatedAtMs") < value::number(stored, "observedAtMs") { return false; }
        var changed = str("{\"status\":\"", target, "\",\"updatedAtMs\":", now);
        json::each(stored) { field =>
            if field.key != "updatedAtMs" && field.key != "status" && field.key != "reopenReason" &&
                (kind != "waive" || field.key != "mainAgentReply") {
                changed.push(',');
                json::format_key(changed, field.key);
                value::write(changed, field);
            }
        }
        if kind != "waive" {
            format(changed, ",\"", if kind == "address" { "addressedByRunId" } else { "acceptedByReviewId" }, "\":", value::quoted(ref)[..]);
        }
        changed.push('}');
        items.list[i].start = items.bytes.len;
        items.list[i].size = changed.len;
        items.bytes.append(changed[..]);
        format(out, "{\"status\":\"", target, "\"}");
        return true;
    }
    return false;
}

fn update(directory: const u8[:], sid: const u8[:], workspace: const u8[:], configured: const u8[:],
          code: i64, method: const u8[:], params: json::Node?, out: u8[>..]&) -> bool {
    if value::text(params, "sessionId") != sid { return false; }
    if method == "_aster/review/target" {
        if !value::fields(params, " sessionId paths ") { return false; }
        let hash = target(workspace, json::member(params, "paths"));
        if hash.len == 0 { return false; }
        format(out, "{\"digest\":\"", hash[..], "\"}");
        return true;
    }
    var log = effects::Journal { .. };
    if effects::open(log, directory, sid).len > 0 { return false; }
    defer effects::close(log);
    let policy = if log.engineering.len > 0 { str(log.engineering[..]) } else { engineering::digest(code) };
    let root = store::snapshot_root(configured);
    let file = store::snapshot_path(root, sid);
    var prior: u8[>..] = [];
    var raw: u8[>..] = [];
    if !store::snapshot_dir(root) || !store::read_bounded(file, store::MAX_HISTORY, prior) ||
        !store::read_bounded(log.file, store::MAX_HISTORY, raw) || raw.len != log.bytes { return false; }
    var table: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let base, err = json::parse(prior, table, strings);
    guard base else { return false; }
    var findings = Findings { .. };
    if err.len != 0 || !snapshot::compatible(base, workspace, sid, raw) || !restore(json::member(base, "session_review"), sid, findings) { return false; }
    let now = time_ns() / 1000000;
    if method == "_aster/review/admit" {
        if !admit(log, workspace, policy, params, now, findings, out) { return false; }
    } else if method != "_aster/review/settle" || !settle(log, workspace, policy, params, now, findings, out) { return false; }
    var merged = str("{\"session_review\":{\"schema\":\"", STORE, "\",\"sessionId\":", value::quoted(sid)[..], ",\"findings\":[");
    for item, i in findings.list {
        if i > 0 { merged.push(','); }
        merged.append(findings.bytes[item.start..item.start+item.size]);
    }
    merged.append("]}");
    // Keep the serialized source and all unrelated snapshot fields unchanged.
    json::each(base) { field =>
        if field.key != "session_review" {
            merged.push(',');
            json::format_key(merged, field.key);
            value::write(merged, field);
        }
    }
    merged.push('}');
    return merged.len <= store::MAX_HISTORY && swalog::commit(root, sid, prior, merged);
}
