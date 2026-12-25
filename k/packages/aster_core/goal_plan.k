// Plans are data. Validate their dependency graph before admitting any
// operation. Model-supplied status cannot mark a step as completed.
namespace plan;
import std;
import json;
import .value;
import .goal_source;

const DOMAIN = "aster.code.execution-plan.identity.v1";

struct Name {
    id: u8[..128] = "",
}

struct Vertex {
    edges: i64[..64] = [],
    visited: bool = false,
    completed: bool = false,
}

root struct Definition {
    wire: u8[>..] = [],
    identity: u8[>..] = [],
    ready: u8[>..] = [],
    total: i64 = 0,
    finished: i64 = 0,
}

fn identifier(id: const u8[:]) -> bool {
    if id.len == 0 || id.len > 128 { return false; }
    for c in id { if c < 32 || c == 127 { return false; } }
    return true;
}

fn valid(text: const u8[:], limit: i64) -> bool {
    return text.len <= limit && trim(text).len > 0 && !contains(text, 0);
}

fn list(items: json::Node?, minimum: i64, limit: i64) -> bool {
    guard items else { return false; }
    if !value::is_array(items) { return false; }
    var count = 0;
    json::each(items) { item =>
        let text, ok = json::as_string(item);
        if !ok || !valid(text, limit) { return false; }
        count++;
    }
    return count >= minimum && count <= 32;
}

fn goal(description: const u8[:], criteria: const u8[:], created: i64) -> u8[>..] {
    return str("{\"description\":", value::quoted(description)[..], ",\"success_criteria\":", criteria,
        ",\"progress\":0.0,\"achieved\":false,\"created_at\":", created, ",\"achieved_at\":null}");
}

fn requested(objective: const u8[:]) -> u8[>..] {
    let criterion = if objective.len <= 1024 { objective } else { "All original requirements of the objective are satisfied and verified." };
    return goal(objective, str("[", value::quoted(criterion)[..], "]"), time_ns() / 1000000000);
}

fn simple(objective: const u8[:], result: Definition&) -> bool {
    let wire = str("{\"goal\":", value::quoted(objective)[..], ",\"complexity\":\"Simple\",\"estimated_steps\":1,\"required_tools\":[],",
        "\"steps\":[{\"id\":\"task\",\"content\":", value::quoted(objective)[..],
        ",\"priority\":\"high\",\"status\":\"pending\",\"success_criteria\":\"All requirements of the original task have been verified.\"}]}");
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let parsed, err = json::parse(wire, nodes, text);
    return err.len == 0 && build(parsed, "", false, result);
}

fn original(input: json::Node?) -> u8[>..] {
    let text = value::text(input, "description");
    let criteria = json::member(input, "success_criteria");
    let progress, numeric = json::as_f64(json::member(input, "progress"));
    let achieved, flag = json::as_bool(json::member(input, "achieved"));
    let created, stamp = json::as_i64(json::member(input, "created_at"));
    if !value::fields(input, " description success_criteria progress achieved created_at achieved_at ") ||
        !valid(text, 4096) || !list(criteria, 1, 1024) || !numeric || progress != 0.0 || !flag || achieved || !stamp ||
        !json::member(input, "achieved_at") || value::encode(json::member(input, "achieved_at"))[..] != "null" { return str(""); }
    return goal(text, value::encode(criteria), created);
}

fn find_id(ids: const Name[:], name: const u8[:]) -> i64 {
    for item, i in ids { if item.id[..] == name { return i; } }
    return -1;
}

fn push_id(ids: Name[>..]&, name: const u8[:]) -> bool {
    if !identifier(name) || ids.len >= 64 { return false; }
    var item = Name { .. };
    item.id.append(name);
    ids.push(item);
    return true;
}

fn tools(items: json::Node?, raw: u8[>..]&, sorted: u8[>..]&) -> bool {
    var ids: Name[>..] = [];
    raw.push('[');
    if items {
        if !value::is_array(items) { return false; }
        json::each(items) { item =>
            let text, ok = json::as_string(item);
            if !ok || !push_id(ids, text) { return false; }
            if raw.len > 1 { raw.push(','); }
            json::format_string(raw, text);
        }
    }
    raw.push(']');
    sort(ids[..]) { a, b => compare(a.id, b.id) < 0 }
    sorted.push('[');
    for item, i in ids {
        if i == 0 || item.id[..] != ids[i - 1].id[..] {
            if i > 0 { sorted.push(','); }
            json::format_string(sorted, item.id);
        }
    }
    sorted.push(']');
    return true;
}

fn criterion(items: json::Node?, generated: bool) -> u8[>..] {
    let plain, ok = json::as_string(items);
    var joined: u8[>..] = [];
    if ok && valid(plain, 1024) { joined.append(plain); return joined; }
    if generated && items && list(items, 1, 1024) {
        json::each(items) { item =>
            let text, _ = json::as_string(item);
            if joined.len > 0 { joined.append("\n"); }
            joined.append(text);
        }
    }
    if joined.len > 1024 { joined.clear(); }
    return joined;
}

fn task(step: json::Node?, ids: const Name[:], index: i64, generated: bool, graph: Vertex[>..]&, wire: u8[>..]&, keys: u8[>..]&,
        persisted: bool, advance: const u8[:]) -> bool {
    let status = value::text(step, "status");
    if !generated && (!value::fields(step, " id content priority status tool dependencies success_criteria ") ||
        (status != "pending" && !(persisted && status == "completed"))) { return false; }
    let text = value::text(step, "content");
    let action = if generated && text.len == 0 { value::text(step, "description") } else { text };
    let priority = value::text(step, "priority");
    let tool = value::text(step, "tool");
    let check = criterion(json::member(step, "success_criteria"), generated);
    if !valid(action, 4096) || check.len == 0 || (tool.len != 0 && !identifier(tool)) ||
        (priority.len != 0 && priority != "low" && priority != "medium" && priority != "high") { return false; }
    var vertex = Vertex { completed: persisted && (status == "completed" || ids[index].id[..] == advance), .. };
    let deps = json::member(step, "dependencies");
    var dependencies = str("[");
    if deps {
        if !value::is_array(deps) { return false; }
        json::each(deps) { dep =>
            let name, ok = json::as_string(dep);
            let edge = find_id(ids, name);
            if !ok || edge < 0 || edge == index || vertex.edges.len >= 64 || contains(vertex.edges[..], edge) { return false; }
            if vertex.edges.len != 0 { dependencies.push(','); }
            vertex.edges.push(edge);
            json::format_string(dependencies, name);
        }
    }
    dependencies.push(']');
    if index > 0 { wire.push(','); keys.push(','); }
    let head = str("{\"id\":", value::quoted(ids[index].id)[..], ",\"content\":", value::quoted(action)[..]);
    let level = str(",\"priority\":\"", if priority.len == 0 { "medium" } else { priority }, "\"");
    let end = str(",\"success_criteria\":", value::quoted(check)[..], "}");
    format(wire, head[..], ",\"status\":\"", if vertex.completed { "completed" } else { "pending" }, "\"", level[..]);
    if tool.len > 0 { format(wire, ",\"tool\":", value::quoted(tool)[..]); }
    if vertex.edges.len > 0 { format(wire, ",\"dependencies\":", dependencies[..]); }
    wire.append(end[..]);
    let choice = if tool.len > 0 { value::quoted(tool) } else { str("null") };
    format(keys, head[..], level[..], ",\"tool\":", choice[..], ",\"dependencies\":", dependencies[..], end[..]);
    graph.push(vertex);
    return true;
}

fn acyclic(graph: Vertex[>..]&) -> bool {
    var remaining = graph.len;
    while remaining > 0 {
        let before = remaining;
        for item, i in graph {
            if item.visited { continue; }
            var ready = true;
            for edge in item.edges { if !graph[edge].visited { ready = false; break; } }
            if ready { graph[i].visited = true; remaining--; }
        }
        if remaining == before { return false; }
    }
    return true;
}

fn blocked(waits: json::Node?, step: const u8[:]) -> bool {
    guard waits else { return false; }
    json::each(waits) { entry =>
        if value::text(entry, "step_id") == step && !value::is_object(json::member(entry, "observed")) { return true; }
    }
    return false;
}

fn build(input: json::Node?, objective: const u8[:], generated: bool, result: Definition&,
         persisted: bool = false, advance: const u8[:] = "", waits: json::Node? = null) -> bool {
    if (generated && persisted) || (!persisted && advance.len > 0) { return false; }
    if !generated && !value::fields(input, " goal execution_context steps complexity required_tools estimated_steps ") { return false; }
    let target = if generated { objective } else { value::text(input, "goal") };
    let ctx = value::text(input, "execution_context");
    let raw_level = value::text(input, "complexity");
    let level = if generated && raw_level.len == 0 { "Simple" } else { raw_level };
    if !valid(target, 4096) || (ctx.len > 0 && !valid(ctx, 32768)) ||
        (level != "Simple" && level != "Medium" && level != "Complex" && level != "VeryComplex") { return false; }
    var items = json::member(input, "steps");
    if generated && !items { items .= json::member(input, "stages"); }
    guard items else { return false; }
    if !value::is_array(items) { return false; }
    var ids: Name[>..] = [];
    json::each(items) { step =>
        let id = value::text(step, "id");
        if find_id(ids, id) >= 0 || !push_id(ids, id) { return false; }
    }
    var graph: Vertex[>..] = [];
    var wire: u8[>..] = [];
    var keys: u8[>..] = [];
    var i = 0;
    json::each(items) { step =>
        if !task(step, ids, i, generated, graph, wire, keys, persisted, advance) { return false; }
        i++;
    }
    if i == 0 || !acyclic(graph) { return false; }
    for vertex, n in graph {
        var ready = true;
        for dep in vertex.edges { if !graph[dep].completed { ready = false; } }
        if vertex.completed {
            if !ready { return false; }
            result.finished++;
        } else if ready && result.ready.len == 0 && !blocked(waits, ids[n].id) { result.ready.append(ids[n].id[..]); }
    }
    var names: u8[>..] = [];
    var sorted: u8[>..] = [];
    let required = json::member(input, "required_tools");
    let estimate = if generated { ids.len } else { value::number(input, "estimated_steps", -1) };
    if (!generated && !required) || estimate < 0 || !tools(required, names, sorted) { return false; }
    let base = str("{\"goal\":", value::quoted(target)[..]);
    let context = if ctx.len == 0 { str("null") } else { value::quoted(ctx) };
    let tail = str("],\"complexity\":\"", level, "\",\"required_tools\":");
    result.wire.append(base[..]);
    if ctx.len > 0 { format(result.wire, ",\"execution_context\":", context[..]); }
    format(result.wire, ",\"steps\":[", wire[..], tail[..], names[..], ",\"estimated_steps\":", estimate, "}");
    let definition = str(base[..], ",\"execution_context\":", context[..], ",\"steps\":[", keys[..], tail[..], sorted[..], "}");
    result.identity.append(scope::derive(DOMAIN, definition)[..]);
    result.total = ids.len;
    return result.identity.len > 0;
}
