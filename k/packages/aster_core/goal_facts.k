// One transition codec is used both to prepare new operations and to replay
// the original append-only goal stream. An operation id cannot be rebound.
namespace durable;
import std;
import json;
import .value;
import .effect_log;
import .engineering;
import .goal_source;
import .goal_import;
import .goal_wait;
import .goal_plan;
import .goal_proof;

const SCHEMA = "aster.code.goal.fact.v1";
const CREATE = "aster.goal.created";
const REVISE = "aster.goal.revised";
const PROPOSE = "aster.goal.plan.proposed";
const ACCEPT = "aster.goal.plan.accepted";
const PAUSE = "aster.goal.paused";
const RESUME = "aster.goal.resumed";
const CANCEL = "aster.goal.cancelled";
const BEGIN = "aster.goal.slice.admitted";
const END = "aster.goal.slice.settled";
const STEP = "aster.goal.step.accepted";
const COMPLETE = "aster.goal.completed";
const MAX_VIEW = 1048576;

root struct Change {
    quiet: bool = false,
    observed: i64 = 0,
    next: u8[>..] = [],
    key: u8[>..] = [],
    payload: u8[>..] = [],
}

root struct Progress {
    view: u8[>..] = [],
    operations: u8[>..] = [],
    lookup: u8[..128] = "",
    prior: u8[>..] = [],
    original: u8[>..] = [],
    replay_sequence: i64 = 0,
    replay_clock: i64 = 0,
    run: u8[>..] = [],
    admitted_step: u8[..128] = "",
    run_sequence: i64 = 0,
    admission: i64 = 0,
    completion: i64 = 0,
    since_progress: i64 = 0,
    slices: i64 = 0,
    verified: bool = false,
    clock: i64 = 0,
    deadline: i64 = 0,
    automatic: bool = false,
    step: i64 = 0,
    settled: i64 = 0,
    closing: bool = false,
    proof: goal_proof::Evidence = goal_proof::Evidence { .. },
    feedback: u8[>..] = [],
}

fn address(gid: const u8[:], op: const u8[:], kind: const u8[:]) -> u8[>..] {
    return str("goal/", effects::digest("aster.code.goal-id.v1", gid)[..], "/",
        effects::digest("aster.code.goal-operation-id.v1", op)[..], "/", kind);
}

fn optional(number: i64) -> u8[>..] {
    return if number > 0 { str(number) } else { str("null") };
}

fn workspace(root: const u8[:]) -> u8[>..] {
    let path = value::quoted(root);
    return str("{\"id\":", path[..], ",\"display_root\":", path[..], "}");
}

fn posture(kind: const u8[:]) -> const u8[:] {
    if kind == CREATE { return "create"; }
    if kind == REVISE { return "revise"; }
    if kind == PROPOSE { return "propose_plan"; }
    if kind == ACCEPT { return "accept_plan"; }
    if kind == waiting::DECLARE { return "declare_wait"; }
    if kind == waiting::OBSERVE { return "observe_wait"; }
    if kind == PAUSE { return "pause"; }
    if kind == RESUME { return "resume"; }
    if kind == CANCEL { return "cancel"; }
    return "";
}

fn expected(view: json::Node?) -> u8[>..] {
    return str("\"expected_goal_revision\":", optional(value::number(json::member(view, "binding"), "goal_revision"))[..],
        ",\"expected_plan_revision\":", optional(value::number(view, "plan_revision"))[..],
        ",\"expected_goal_sequence\":", optional(value::number(view, "goal_sequence"))[..]);
}

// A manual Run has no continuation source. Only automatic Runs draw down
// the shared slice budget. Historical observations use the recorded clock.
fn continuation(data: json::Node?, state: Progress&) -> bool {
    let source = json::member(data, "continuation");
    state.automatic = false;
    if !source { return true; }
    let policy = json::member(source, "policy");
    let now = value::number(source, "observed_unix_ms");
    let end = value::number(policy, "deadline_unix_ms");
    let limit = value::number(policy, "max_slices");
    let stall = value::number(policy, "max_no_progress_slices");
    let basis = value::text(source, "progress_basis");
    if !value::fields(source, " policy observed_unix_ms progress_basis ") ||
        !value::fields(policy, " automatic_enabled max_slices max_no_progress_slices deadline_unix_ms ") ||
        !value::flag(policy, "automatic_enabled") || now <= 0 || now < state.clock || now >= end ||
        state.slices >= limit || state.since_progress >= stall ||
        (basis != "" && basis != "observed_workspace_mutation_v1" && basis != "turn_progress_delta_v1" &&
         basis != "turn_progress_delta_v2" && basis != "turn_progress_delta_v3") { return false; }
    state.clock = now;
    state.automatic = true;
    state.slices++;
    return true;
}

fn view(binding: const u8[:], state: const u8[:], goal: const u8[:], seq: i64, revision: i64, plan: const u8[:],
        proposal: i64, accepted: bool, origin: const u8[:], waits: const u8[:] = "[]") -> u8[>..] {
    return str("{\"binding\":", binding, ",\"state\":", value::quoted(state)[..], ",\"import_source\":", origin, ",\"goal\":", goal,
        ",\"goal_sequence\":", seq, ",\"plan_revision\":", optional(revision)[..], ",\"plan\":", plan,
        ",\"plan_fact_sequence\":", optional(proposal)[..], ",\"plan_accepted\":", accepted, ",\"waits\":", waits, "}");
}

fn transition(previous: const u8[:], sid: const u8[:], root: const u8[:], policy: const u8[:], kind: const u8[:],
              gid: const u8[:], op: const u8[:], seq: i64, data: json::Node?, result: Change&,
              now: i64 = 0, last_clock: i64 = 0) -> bool {
    var table: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let current, problem = json::parse(previous, table, strings);
    let initial = kind == CREATE;
    let link = json::member(current, "binding");
    let old_revision = value::number(link, "goal_revision");
    let old_seq = value::number(current, "goal_sequence");
    let status = value::text(current, "state");
    let accepted = value::flag(current, "plan_accepted");
    let proposal = value::number(current, "plan_fact_sequence");
    let rev = value::number(current, "plan_revision");
    if problem.len != 0 || !plan::identifier(gid) || !plan::identifier(op) || seq <= old_seq || initial != (previous == "null") ||
        (!initial && (value::text(link, "goal_id") != gid || value::text(link, "session_id") != sid ||
            value::encode(json::member(link, "work_policy_digest"))[..] != policy)) { return false; }
    let terminal = status == "completed" || status == "cancelled";
    if terminal && kind != END { return false; }
    let ws = workspace(root);
    let common = str("\"operation_id\":", value::quoted(op)[..], ",\"goal_id\":", value::quoted(gid)[..],
        ",\"session_id\":", value::quoted(sid)[..], ",\"workspace\":", ws[..]);
    let prefix = str("{\"kind\":", value::quoted(posture(kind))[..], ",", common[..]);
    let policy_field = str(",\"work_policy_digest\":", policy);
    let exp = expected(current);
    let bound = value::encode(link);
    let objective = value::encode(json::member(current, "goal"));
    let old_plan = value::encode(json::member(current, "plan"));
    let origin = value::encode(json::member(current, "import_source"));
    let waits = value::encode(json::member(current, "waits"));
    var command: u8[>..] = [];
    var body: u8[>..] = [];
    var revision = old_revision;
    var plan_revision = rev;
    if initial || kind == REVISE {
        let goal = plan::original(json::member(data, "goal"));
        let exclusions = json::member(data, "non_goals");
        let sources = json::member(data, "scope_fact_sequences");
        var selected: i64[>..] = [];
        if goal.len == 0 || !plan::list(exclusions, 0, 1024) || !scope::sequences(sources, selected) { return false; }
        for n in selected { if n >= seq { return false; } }
        let extra = str(",\"non_goals\":", value::encode(exclusions)[..], ",\"scope_fact_sequences\":", value::encode(sources)[..]);
        let source = json::member(data, "import_source");
        let record = if source { legacy::origin(source) } else { str(origin[..]) };
        if record.len == 0 || (source && !initial) { return false; }
        let suffix = if source { str(",\"import_source\":", record[..]) } else { str("") };
        format(command, prefix[..], ",\"goal\":", goal[..], extra[..], policy_field[..], ",", exp[..], suffix[..], "}");
        revision++;
        let auth = scope::derive("aster.code.goal-authorization.v1", str("[", value::quoted(sid)[..], ",", ws[..], ",", command[..], "]"));
        if auth.len == 0 { return false; }
        let binding = str("{\"goal_id\":", value::quoted(gid)[..], ",\"session_id\":", value::quoted(sid)[..],
            ",\"workspace\":", ws[..], ",\"goal_revision\":", revision, extra[..], ",\"authorization_source\":", auth[..], policy_field[..], "}");
        format(body, "{\"binding\":", binding[..], ",\"goal\":", goal[..], ",", exp[..], suffix[..], "}");
        let state = if !initial { status } else if value::flag(source, "paused") { "paused" } else { "active" };
        result.next.append(view(binding, state, goal, seq, rev, "null", 0, false, record)[..]);
    } else if kind == PROPOSE || kind == ACCEPT {
        let propose = kind == PROPOSE;
        let next_plan = if propose { json::member(data, "plan") } else { json::member(current, "plan") };
        var validated = plan::Definition { .. };
        if !plan::build(next_plan, "", false, validated) { return false; }
        if !propose && (accepted || proposal == 0 || value::number(data, "proposal_sequence") != proposal) { return false; }
        if propose { plan_revision++; }
        let original = if propose { validated.wire[..] } else { "null" };
        let ref = if propose { str("null") } else { str(proposal) };
        format(command, prefix[..], policy_field[..], ",", exp[..], ",\"plan\":", original, ",\"proposal_sequence\":", ref[..], "}");
        format(body, "{\"plan\":", original, ",\"identity\":", validated.identity[..], ",\"proposal_sequence\":", ref[..], ",", exp[..], "}");
        result.next.append(view(bound, status, objective, seq, plan_revision, validated.wire, if propose { seq } else { proposal }, !propose, origin)[..]);
    } else if kind == waiting::DECLARE || kind == waiting::OBSERVE {
        if !accepted || status != "active" || rev < 1 { return false; }
        var update = waiting::Update { .. };
        if !waiting::project(current, data, kind == waiting::DECLARE, seq, now, last_clock, update) { return false; }
        if update.quiet {
            result.quiet = true;
            result.next.append(previous);
            return true;
        }
        result.observed = update.clock;
        format(command, prefix[..], policy_field[..], ",", exp[..], ",", update.params[..], "}");
        format(body, "{", exp[..], ",", update.params[..], ",\"observed_unix_ms\":", optional(update.clock)[..], "}");
        result.next.append(view(bound, status, objective, seq, rev, old_plan, proposal, true, origin, update.items)[..]);
    } else if kind == PAUSE || kind == RESUME || kind == CANCEL {
        if (kind == PAUSE && status != "active" && status != "waiting") || (kind == RESUME && status != "paused") { return false; }
        let next = if kind == PAUSE { "paused" } else if kind == RESUME { "active" } else { "cancelled" };
        format(command, prefix[..], policy_field[..], ",", exp[..], "}");
        format(body, "{", exp[..], "}");
        result.next.append(view(bound, next, objective, seq, rev, old_plan, proposal, accepted, origin, waits)[..]);
    } else if kind == STEP || kind == COMPLETE {
        if !accepted || status != "active" || !value::is_object(data) { return false; }
        let stored = json::member(current, "plan");
        var before = plan::Definition { .. };
        if !plan::build(stored, "", false, before, true, "", json::member(current, "waits")) { return false; }
        if kind == STEP {
            let run = value::text(data, "run_id");
            let id = value::text(data, "step_id");
            var after = plan::Definition { .. };
            if !value::fields(data, " run_id step_id run_sequence plan_identity source_sequence source_digest attestation closes_goal ") ||
                !plan::identifier(run) || before.ready.len == 0 || id != before.ready[..] || value::number(data, "run_sequence") != old_seq ||
                !equal_payload(before.identity, json::member(data, "plan_identity")) || value::number(data, "source_sequence") != seq - 2 ||
                value::text(data, "source_digest").len != 64 || effects::digest("aster.code.goal-step-operation.v1", run)[..] != op ||
                !plan::build(stored, "", false, after, true, id) || after.finished != before.finished + 1 ||
                (value::flag(data, "closes_goal") && after.finished != before.total) { return false; }
            result.next.append(view(bound, status, objective, seq, rev, after.wire, proposal, true, origin, waits)[..]);
        } else {
            if !value::fields(data, " step_sequence settle_sequence ") || value::number(data, "step_sequence") != old_seq ||
                value::number(data, "settle_sequence") <= old_seq || value::number(data, "settle_sequence") >= seq ||
                before.finished != before.total || effects::digest("aster.code.goal-complete-operation.v1", gid)[..] != op { return false; }
            result.next.append(view(bound, "completed", objective, seq, rev, old_plan, proposal, true, origin, waits)[..]);
        }
        value::write(body, data);
        format(command, "[", value::quoted(kind)[..], ",", bound[..], ",", rev, ",", body[..], "]");
    } else if kind == BEGIN || kind == END {
        if !accepted || !value::is_object(data) { return false; }
        if kind == BEGIN {
            var validated = plan::Definition { .. };
            if status != "active" || !plan::build(json::member(current, "plan"), "", false, validated, true, "", json::member(current, "waits")) || validated.ready.len == 0 ||
                value::text(data, "run_id") != op || value::text(data, "step_id") != validated.ready[..] ||
                value::number(data, "expected_goal_sequence") != old_seq || value::number(data, "plan_fact_sequence") != proposal { return false; }
            result.next.append(view(bound, status, objective, seq, rev, old_plan, proposal, true, origin, waits)[..]);
        } else {
            if effects::digest("aster.code.goal-settle-operation.v1", value::text(data, "run_id"))[..] != op { return false; }
            result.next.append(previous);
        }
        value::write(body, data);
        format(command, "[", value::quoted(kind)[..], ",", bound[..], ",", rev, ",", body[..], "]");
    } else { return false; }
    if result.next.len > MAX_VIEW { return false; }
    let hash = effects::digest("aster.code.goal-command.v1", command);
    result.key.append(address(gid, op, kind)[..]);
    format(result.payload, "{\"schema\":\"", SCHEMA, "\",\"session_id\":", value::quoted(sid)[..],
        ",\"goal_id\":", value::quoted(gid)[..], ",\"operation_id\":", value::quoted(op)[..],
        ",\"command_digest\":", value::quoted(hash)[..], ",\"goal_revision\":", revision, ",\"plan_revision\":", optional(plan_revision)[..],
        policy_field[..], ",\"body\":", body[..], "}");
    return true;
}

fn equal_payload(expected: const u8[:], actual: json::Node?) -> bool {
    var left: u8[>..] = [];
    var right: u8[>..] = [];
    return scope::ordered(expected, left) && scope::canonical(right, actual) && left[..] == right[..];
}

fn apply(change: const Change&, state: Progress&, operation: const u8[:]) {
    state.view.clear();
    state.view.append(change.next[..]);
    format(state.operations, "\n", operation, "\n");
}

fn replay_fact(sid: const u8[:], root: const u8[:], policy: const u8[:], entry: json::Node?, state: Progress&) -> bool {
    let kind = value::text(entry, "type");
    let seq = value::number(entry, "seq");
    let payload = json::member(entry, "payload");
    let body = json::member(payload, "body");
    let op = value::text(payload, "operation_id");
    let gid = value::text(payload, "goal_id");
    if find(state.operations, str("\n", op, "\n")) >= 0 || value::encode(json::member(entry, "cause"))[..] != "null" { return false; }
    var params: u8[>..] = [];
    if kind == CREATE || kind == REVISE {
        let link = json::member(body, "binding");
        let origin = json::member(body, "import_source");
        let suffix = if origin { str(",\"import_source\":", value::encode(origin)[..]) } else { str("") };
        format(params, "{\"goal\":", value::encode(json::member(body, "goal"))[..],
            ",\"non_goals\":", value::encode(json::member(link, "non_goals"))[..],
            ",\"scope_fact_sequences\":", value::encode(json::member(link, "scope_fact_sequences"))[..], suffix[..], "}");
    } else { value::write(params, body); }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let data, problem = json::parse(params, nodes, decoded);
    var change = Change { .. };
    if problem.len != 0 || !transition(state.view, sid, root, policy, kind, gid, op, seq, data, change,
            value::number(data, "observed_unix_ms"), state.clock) || change.quiet ||
        value::text(entry, "key") != change.key[..] || !equal_payload(change.payload, payload) { return false; }
    if kind == waiting::DECLARE || kind == waiting::OBSERVE {
        if state.admission != 0 { return false; }
        if change.observed > 0 { state.clock = change.observed; }
    }
    if kind == BEGIN {
        if state.admission != 0 || !continuation(body, state) { return false; }
        state.admission = seq;
        state.run_sequence = seq;
        state.run.clear();
        state.run.append(op);
        state.admitted_step.clear();
        state.admitted_step.append(value::text(body, "step_id"));
        state.completion = 0;
        state.verified = false;
        state.step = 0;
        state.settled = 0;
        state.closing = false;
        state.proof = goal_proof::Evidence { .. };
    } else if kind == STEP {
        if state.admission == 0 || state.step != 0 || state.completion != seq - 1 ||
            value::number(body, "run_sequence") != state.admission || value::text(body, "run_id") != state.run[..] ||
            !goal_proof::bound(state.proof, body) { return false; }
        state.verified = true;
        state.step = seq;
        state.closing = value::flag(body, "closes_goal");
    } else if kind == COMPLETE {
        if state.admission != 0 || !state.closing || state.step == 0 || state.settled == 0 ||
            value::number(body, "step_sequence") != state.step || value::number(body, "settle_sequence") != state.settled { return false; }
        state.closing = false;
    } else if kind == END {
        let outcome = value::text(body, "outcome");
        if state.admission == 0 || value::number(body, "run_sequence") != state.admission || value::text(body, "run_id") != state.run[..] ||
            value::number(body, "completion_sequence") != state.completion || value::number(body, "step_sequence") != state.step ||
            (outcome != "completed" && outcome != "interrupted") ||
            (outcome == "completed" && (state.completion == 0 || !value::is_object(json::member(body, "usage")))) { return false; }
        let progress = json::member(body, "progress");
        let feedback = json::member(body, "feedback");
        state.feedback.clear();
        if feedback {
            if !value::fields(feedback, " step_id remaining_criteria ") ||
                value::text(feedback, "step_id") != state.admitted_step[..] ||
                !plan::list(json::member(feedback, "remaining_criteria"), 0, 1024) {
                return false;
            }
            if state.step == 0 { value::write(state.feedback, feedback); }
        }
        if state.verified || value::number(progress, "information_delta") > 0 || value::number(progress, "uncertainty_delta") > 0 {
            state.since_progress = 0;
        } else if state.automatic { state.since_progress++; }
        state.admission = 0;
        state.settled = seq;
    } else if kind == CREATE || kind == REVISE || kind == ACCEPT { state.since_progress = 0; }
    if state.lookup[..] == op {
        state.prior.append(state.view[..]);
        state.original.append(change.payload[..]);
        state.replay_sequence = seq;
        state.replay_clock = change.observed;
    }
    apply(change, state, op);
    return true;
}

fn replay(sid: const u8[:], root: const u8[:], policy: const u8[:], raw: const u8[:], state: Progress&) -> bool {
    state.view.append("null");
    if find(raw, "aster.goal.") < 0 && find(raw, "\"goal/") < 0 { return true; }
    var pos = 0;
    var seq = 0;
    for c, i in raw {
        if c != '\n' { continue; }
        let line = raw[pos..i];
        pos = i + 1;
        seq++;
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let entry, issue = json::parse(line, nodes, decoded);
        if issue.len > 0 || value::number(entry, "seq") != seq { return false; }
        let kind = value::text(entry, "type");
        if starts_with(value::text(entry, "key"), "goal/") || starts_with(kind, "aster.goal.") {
            if !replay_fact(sid, root, policy, entry, state) { return false; }
        } else if kind == "tool.result" && state.admission > 0 {
            goal_proof::observe(state.proof, json::member(entry, "payload"), sid, state.run);
        } else if kind == "turn.complete" && state.admission > 0 {
            state.completion = seq;
            goal_proof::boundary(state.proof, json::member(entry, "payload"), seq);
            // Verified tool output alone does not imply accepted goal progress.
            state.verified = false;
        }
    }
    return pos == raw.len;
}

fn load(log: const effects::Journal&, root: const u8[:], policy: const u8[:], state: Progress&) -> bool {
    var raw: u8[>..] = [];
    return store::read_bounded(log.file, store::MAX_HISTORY, raw) && raw.len == log.bytes &&
        replay(log.subject, root, policy, raw, state);
}

fn write(log: effects::Journal&, root: const u8[:], policy: const u8[:], state: Progress&, kind: const u8[:],
         gid: const u8[:], op: const u8[:], input: const u8[:]) -> bool {
    if find(state.operations, str("\n", op, "\n")) >= 0 { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let data, problem = json::parse(input, nodes, decoded);
    var change = Change { .. };
    if problem.len > 0 || !transition(state.view, log.subject, root, policy, kind, gid, op, log.seq + 1, data, change) ||
        !effects::append(log, kind, change.key, "", change.payload) { return false; }
    apply(change, state, op);
    return true;
}
