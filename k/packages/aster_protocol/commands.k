namespace protocol;
import std;
import json;
import uuid;
import text.unicode;
import aster_json;
import aster_packages;
import aster_release;

const IDENTITY = "aster.code.agent-run-identity.v1";
const START = "aster.code.agent-run-start.v1";
const CANCEL = "aster.code.agent-run-cancel.v1";
const RECOVER = "aster.code.agent-run-recover.v1";
const RECEIPT = "aster.code.agent-command-receipt.v1";
const PAGE_REQUEST = "aster.code.agent-event-page-request.v1";
const PAGE = "aster.code.agent-event-page.v1";
const CHANGE_REQUEST = "aster.code.agent-change-set-request.v1";
const CHANGE_SET = "aster.code.agent-change-set.v1";
const COMMAND_PATH = "/v1/agent/commands";
const PAGE_PATH = "/v1/agent/events:page";
const CHANGE_PATH = "/v1/agent/changes";
const MAX_PROMPT = 65536;
const MAX_PINS = 128;
const MAX_EVENTS = 64;
const MAX_COMMAND = 524288;

struct Identity {
    artifact: u8[..71] = "",
    session: u8[..256] = "",
    run: u8[..256] = "",
}

struct Command {
    action: u8[..8] = "",
    request_id: u8[..256] = "",
    identity: Identity = Identity { .. },
    digest: u8[..71] = "",
    prompt: u8[..65536] = "",
    reason: u8[..1024] = "",
    checkpoint: u8[..256] = "",
}

fn single_line(text: const u8[:], bound: i64 = 256) -> bool {
    return text.len <= bound && trim(text).len > 0 && !contains(text, 0) && !contains(text, '\r') && !contains(text, '\n');
}

fn identity(node: json::Node?, out: Identity&) -> bool {
    let artifact = value::text(node, "agent_release_identity");
    let sid = value::text(node, "session_id");
    let run = value::text(node, "run_id");
    if !value::fields(node, " schema protocol agent_release_identity session_id run_id ") ||
        value::text(node, "schema") != IDENTITY || value::text(node, "protocol") != release::PROTOCOL ||
        !packages::valid_sha256(artifact) || !single_line(sid) || !single_line(run) { return false; }
    out = Identity { artifact: artifact, session: sid, run: run };
    return true;
}

fn encode(id: const Identity&) -> u8[>..] {
    return str("{\"schema\":\"", IDENTITY, "\",\"protocol\":\"", release::PROTOCOL,
        "\",\"agent_release_identity\":", value::quoted(id.artifact)[..], ",\"session_id\":",
        value::quoted(id.session)[..], ",\"run_id\":", value::quoted(id.run)[..], "}");
}

fn uuid_text(raw: const u8[:]) -> u8[>..] {
    let id, ok = uuid::parse(raw);
    var norm: u8[>..] = [];
    if ok { uuid::format(id, norm); }
    if norm[..] == "00000000-0000-0000-0000-000000000000" { norm.clear(); }
    return norm;
}

fn model_pins(list: json::Node?, out: u8[>..]&) -> bool {
    guard list else { return true; }
    if value::encode(list)[..] == "null" { return true; }
    if !value::is_array(list) { return false; }
    var before: u8[>..] = [];
    var n = 0;
    out.append(",\"models\":[");
    json::each(list) { item =>
        if n >= MAX_PINS || !value::fields(item, " modelId modelRevisionId alias profileDigest ") { return false; }
        let id = uuid_text(value::text(item, "modelId"));
        let rev = uuid_text(value::text(item, "modelRevisionId"));
        let alias = value::text(item, "alias");
        let digest = value::text(item, "profileDigest");
        if id.len == 0 || rev.len == 0 || !packages::valid_sha256(digest) || alias.len == 0 || alias.len > 128 { return false; }
        for c in alias { if c < 33 || c > 126 { return false; } }
        let order = str(id[..], rev[..]);
        if n > 0 {
            if compare(before, order) >= 0 { return false; }
            out.push(',');
        }
        before.clear();
        before.append(order);
        format(out, "{\"modelId\":\"", id[..], "\",\"modelRevisionId\":\"", rev[..],
            "\",\"alias\":", value::quoted(alias)[..], ",\"profileDigest\":\"", digest, "\"}");
        n++;
    }
    out.push(']');
    return true;
}

fn decode(raw: const u8[:], cmd: Command&) -> bool {
    cmd = Command { .. };
    if raw.len == 0 || raw.len > MAX_COMMAND { return false; }
    var table: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let envelope, err = json::parse(raw, table, bytes);
    if err.len > 0 || !value::fields(envelope, " action request ") { return false; }
    let action = value::text(envelope, "action");
    let request = json::member(envelope, "request");
    let key = value::text(request, "request_id");
    let kind = value::text(request, "schema");
    if !single_line(key) || !identity(json::member(request, "identity"), cmd.identity) { return false; }
    var encoded = str("{\"action\":", value::quoted(action)[..], ",\"request\":{\"schema\":", value::quoted(kind)[..],
        ",\"request_id\":", value::quoted(key)[..], ",\"identity\":", encode(cmd.identity)[..]);
    if action == "start" {
        let prompt = value::text(request, "prompt");
        if kind != START || !value::fields(request, " schema request_id identity prompt models ") ||
                prompt.len > MAX_PROMPT || trim(prompt).len == 0 || contains(prompt, 0) { return false; }
        cmd.prompt.append(prompt);
        format(encoded, ",\"prompt\":", value::quoted(prompt)[..]);
        if !model_pins(json::member(request, "models"), encoded) { return false; }
    } else if action == "cancel" {
        let reason = value::text(request, "reason");
        if kind != CANCEL || !value::fields(request, " schema request_id identity reason ") ||
            !single_line(reason, 1024) { return false; }
        cmd.reason.append(reason);
        format(encoded, ",\"reason\":", value::quoted(reason)[..]);
    } else if action == "recover" {
        let source = value::text(request, "checkpoint_run_id");
        if kind != RECOVER || !value::fields(request, " schema request_id identity checkpoint_run_id ") ||
            !single_line(source) || source == cmd.identity.run[..] { return false; }
        cmd.checkpoint.append(source);
        format(encoded, ",\"checkpoint_run_id\":", value::quoted(source)[..]);
    } else { return false; }
    encoded.append("}}");
    cmd.action.append(action);
    cmd.request_id.append(key);
    cmd.digest.append(packages::sha256(encoded));
    return true;
}
