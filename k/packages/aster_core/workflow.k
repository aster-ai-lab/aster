// Compile the supported, sequential workflow statements before launching
// any agent. Source, arguments and committed results belong to the run.
namespace workflow;
import std;
import json;
import text.unicode;
import .acl;
import .commands;
import .value;
import .capability;

enum Status { Running, Paused, Limited, Stopped, Failed, Completed }
enum Kind { Agent, Phase, Pause, Value, Report }

struct Span {
    start: i64 = 0,
    end: i64 = 0,
    reference: i64 = -1,
}

struct Step {
    kind: Kind,
    key: u8[..64] = "",
    at: i64,
    end: i64 = 0,
    value: Span = Span { .. },
}

struct Run {
    owner: i64 = -1,
    model: i64 = -1,
    name: u8[..128] = "",
    handle: u8[..144] = "",
    effort: u8[..16] = "",
    skill: bool = false,
    budget: i64 = 16,
    count: i64 = 0,
    calls: i64 = 0,
    child: u8[..128] = "",
    phase: u8[..128] = "",
    status: Status = .Running,
    next: i64 = 0,
    steps: Step[..128] = [],
    pieces: Span[..512] = [],
    last: Span = Span { .. },
    size: i64 = 0,
    data: u8[..262144] = "",
}

fn state(status: Status) -> const u8[:] {
    if status == .Running { return "running"; }
    if status == .Paused { return "paused"; }
    if status == .Limited { return "agent budget reached"; }
    if status == .Stopped { return "stopped"; }
    if status == .Completed { return "completed"; }
    return "failed";
}

fn identifier(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 64 || name == "args" || name == "meta" || !ascii::is_alpha(name[0]) { return false; }
    for c in name { if !ascii::is_alnum(c) && c != '_' { return false; } }
    return true;
}

fn options(run: Run&, args: json::Node?, flags: const u8[:], control: const config::Control&) -> bool {
    var budget = value::number(args, "agent_budget", if json::member(args, "agent_budget") { -1 } else { 16 });
    var effort = str(value::text(args, "effort"));
    if budget <= 0 || budget > 256 || (json::member(args, "effort") && effort.len == 0) { return false; }
    var rest = flags;
    var override_budget = false;
    var override_effort = false;
    while rest.len > 0 {
        let key, suffix = commands::parts(rest);
        let token, after = commands::parts(suffix);
        if token.len == 0 { return false; }
        if key == "--agent-budget" && !override_budget {
            let amount, ok = parse_int(token);
            if !ok || amount <= 0 || amount > 256 { return false; }
            budget = amount;
            override_budget = true;
        } else if key == "--effort" && !override_effort {
            effort = str(token);
            override_effort = true;
        } else { return false; }
        rest = after;
    }
    if effort.len > 0 {
        if !config::set_effort(run.effort, effort) ||
            (run.effort.len > 0 && !config::supports(control, run.effort)) { return false; }
    }
    run.budget = budget;
    return true;
}

fn piece(run: Run&, data: u8[>..]&, token: acl::Token, args: json::Node?) -> bool {
    if run.pieces.len >= run.pieces.cap { return false; }
    var part = Span { start: data.len, .. };
    if token.tag == 's' {
        if !acl::string_value(token, data) { return false; }
    } else if token.tag != 'w' { return false; }
    else if token.raw == "args" || starts_with(token.raw, "args.") {
        let key = if token.raw == "args" { "" } else { token.raw[5..] };
        if token.raw != "args" && !identifier(key) { return false; }
        let item = if key.len == 0 { args } else { json::member(args, key) };
        guard item else { return false; }
        let text, ok = json::as_string(item);
        if ok { data.append(text); }
        else { value::write(data, item); }
    } else {
        let name, field, member = split_once(token.raw, '.');
        if !identifier(name) || (member && field != "output") { return false; }
        for step, i in run.steps {
            if step.key[..] == name {
                if member != (step.kind == .Agent) { return false; }
                part.reference = i;
                break;
            }
        }
        if part.reference < 0 { return false; }
    }
    if data.len > 131072 { return false; }
    part.end = data.len;
    run.pieces.push(part);
    return true;
}

fn program(run: Run&, raw: const u8[:], begin: i64, args: json::Node?) -> bool {
    if begin < 0 || begin >= raw.len || raw.len > 65536 || !unicode::valid_utf8(raw) || contains(raw, 0) { return false; }
    var data = str(raw);
    run.size = raw.len;
    var input = acl::Scanner { source: raw, at: begin };
    loop {
        var token = acl::next(input);
        if token.tag == 0 { break; }
        if run.steps.len == run.steps.cap { return false; }
        var step = Step { kind: .Value, at: run.pieces.len, .. };
        if token.raw == "let" || token.raw == "const" {
            let key = acl::next(input);
            if key.tag != 'w' || !identifier(key.raw) || acl::next(input).raw != "=" { return false; }
            for prev in run.steps { if prev.key[..] == key.raw { return false; } }
            step.key.append(key.raw);
            token = acl::next(input);
        }
        if token.raw == "phase" || token.raw == "pause" {
            if step.key.len != 0 || acl::next(input).raw != "(" { return false; }
            step.kind = if token.raw == "phase" { Kind.Phase } else { Kind.Pause };
            token = acl::next(input);
        } else if token.raw == "agent" {
            if acl::next(input).raw != "(" { return false; }
            step.kind = .Agent;
            run.count++;
            token = acl::next(input);
        } else if step.key.len == 0 {
            step.kind = .Report;
            if token.raw == "return" { token = acl::next(input); }
        }
        loop {
            if !piece(run, data, token, args) { return false; }
            token = acl::next(input);
            if token.raw != "+" { break; }
            token = acl::next(input);
        }
        step.end = run.pieces.len;
        if step.kind != .Value && step.kind != .Report {
            if step.kind == .Pause && token.raw == "," {
                let detail = acl::next(input);
                if detail.tag != 's' || !piece(run, data, detail, args) { return false; }
                step.at = step.end;
                step.end = run.pieces.len;
                token = acl::next(input);
            }
            if token.raw != ")" { return false; }
            token = acl::next(input);
        }
        if token.tag != 0 && token.raw != ";" { return false; }
        run.steps.push(step);
        if step.kind == .Report {
            if acl::next(input).tag != 0 { return false; }
            break;
        }
    }
    run.data.append(data[..]);
    return run.count > 0;
}

fn expression(run: const Run&, out: u8[>..]&) -> bool {
    if run.next >= run.steps.len { return false; }
    let step = run.steps[run.next];
    for part in run.pieces[step.at..step.end] {
        let span = if part.reference < 0 { part } else { run.steps[part.reference].value };
        if out.len + span.end - span.start > 65536 { return false; }
        out.append(run.data[span.start..span.end]);
    }
    return !contains(out, 0);
}

fn commit(run: Run&, output: const u8[:]) -> bool {
    if run.next >= run.steps.len || output.len > 65536 || run.data.len + output.len > run.data.cap { return false; }
    let span = Span { start: run.data.len, end: run.data.len + output.len, .. };
    run.steps[run.next].value = span;
    run.data.append(output);
    if run.steps[run.next].kind != .Phase && run.steps[run.next].kind != .Value { run.last = span; }
    run.next++;
    return true;
}
