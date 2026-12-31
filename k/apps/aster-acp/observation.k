// Observation is opt-in and has no effect on execution. The ACP SDK prefixes
// the already-prefixed extension name with another underscore on the wire.
import std;
import json;
import aster_core;
import .protocol;

struct Observation {
    id: u8[..128] = "",
    sequence: i64 = 0,
    turn: i64 = 0,
    inferring: bool = false,
}

fn observation_requested(meta: json::Node?, prompt: const u8[:]) -> bool {
    let opted_in = value::encode(json::member(meta, "asterExecutionObservation"))[..] == "1";
    var valid = true;
    for ch in prompt {
        if (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') { continue; }
        if ch != '.' && ch != '-' && ch != '_' { valid = false; break; }
    }
    return policy::observe_run(opted_in, prompt.len, valid);
}

fn send_observation(s: Session&, kind: const u8[:], model: bool = false, status: const u8[:] = "") {
    if s.observation.id.len == 0 { return; }
    s.observation.sequence++;
    var body = str("{\"protocolVersion\":1,\"sessionId\":\"", s.id[..], "\",\"promptId\":", value::quoted(s.prompt_id)[..],
        ",\"coreSessionId\":\"", s.id[..], "\",\"runId\":\"", s.observation.id[..], "\",\"sequence\":", s.observation.sequence,
        ",\"kind\":\"", kind, "\",\"turn\":");
    if model { format(body, s.observation.turn); }
    else { body.append("null"); }
    if status.len > 0 { format(body, ",\"status\":\"", status, "\"}"); }
    else { body.append(",\"status\":null}"); }
    notify_for(s.connection, "__aster/execution/observe", body[..]);
}

fn observe_step(s: Session&, event: const agent::Event&) {
    if event.kind == agent::RUN_OPENED {
        if event.data.len == 0 || event.data.len > s.observation.id.cap || s.observation.id.len > 0 { return; }
        s.observation.id.append(event.data);
        send_observation(s, "run-opened");
    } else if event.kind == agent::MODEL_OPENED {
        s.observation.turn++;
        s.observation.inferring = true;
        send_observation(s, "model-turn-opened", true);
    } else if event.kind == agent::MODEL_CLOSED && s.observation.inferring {
        s.observation.inferring = false;
        send_observation(s, "model-turn-closed", true);
    }
}

fn close_observation(s: Session&, event: const agent::Event&, expired: bool = false) {
    if s.observation.id.len == 0 { return; }
    let status = if expired { "failed" } else if event.kind == agent::ERROR { "failed" } else if event.key == "cancelled" { "cancelled" }
        else if event.key == "unresolved" { "unresolved" } else { "completed" };
    send_observation(s, "run-closed", false, status);
    s.observation = Observation { .. };
}
