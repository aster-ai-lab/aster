namespace runctl;
import std;
import channel;
import text.unicode;
import aster_core;

const ACCEPTED = 0;
const APPLIED = 1;
const SETTLED = 2;
const REJECTED = 3;
const RECEIPT_SCHEMA = "aster.code.run-control-receipt.v1";

struct Snapshot {
    session_id: u8[..128] = "",
    run_id: u8[..256] = "",
    epoch: i64 = 0,
    active: bool = false,
    turn_id: u8[..64] = "",
    turn_revision: i64 = 0,
    queued_controls: i64 = 0,
    interrupt_requested: bool = false,
    last_sequence: i64 = 0,
}

struct Receipt {
    owner: i64 = -1,
    epoch: i64 = 0,
    request_id: u8[..512] = "",
    session_id: u8[..128] = "",
    run_id: u8[..256] = "",
    interrupt: bool = false,
    state: i64 = REJECTED,
    sequence: i64 = 0,
    turn_id: u8[..64] = "",
    turn_revision: i64 = 0,
    accepted_at_ms: i64 = 0,
    applied_at_ms: i64 = 0,
    fingerprint: u8[..71] = "",
}

fn begin(state: Snapshot&, sid: const u8[:], prompt: const u8[:], epoch: i64, requested: const u8[:] = "") {
    state = Snapshot { epoch: epoch, active: true, .. };
    state.session_id.append(sid);
    if requested.len > 0 { state.run_id.append(requested); }
    else { format(state.run_id, "run-", prompt); }
}

fn open_turn(state: Snapshot&) {
    if !state.active { return; }
    state.turn_revision++;
    state.turn_id.clear();
    format(state.turn_id, "turn-", state.turn_revision);
}

fn lookup(records: const Receipt[:], owner: i64, epoch: i64, key: const u8[:]) -> i64 {
    for item, i in records {
        if item.owner == owner && item.epoch == epoch && item.request_id[..] == key { return i; }
    }
    return -1;
}

fn evict(records: Receipt[>..]&, owner: i64, all: bool) {
    var count = 0;
    var earliest = -1;
    for item, i in records {
        if item.owner != owner { continue; }
        count++;
        if item.state != ACCEPTED && (earliest < 0 || item.sequence < records[earliest].sequence) { earliest = i; }
    }
    if !all && count < 256 { return; }
    var keep = 0;
    for i in records.len {
        if records[i].owner == owner && (all || i == earliest) { continue; }
        if keep != i { records[keep] = records[i]; }
        keep++;
    }
    records.resize(keep, Receipt { .. });
}

// The typed event pump is the sole writer. A duplicate request returns its
// original sequence and cannot submit work twice, even after settlement.
fn submit(records: Receipt[>..]&, state: Snapshot&, channel_id: channel::ByteChannel, owner: i64, epoch: i64,
          key: const u8[:], input: const u8[:], interrupt: bool, target: const u8[:], revision: i64,
          deadline_ms: i64, now: i64) -> bool, bool {
    if !config::clean(key) || trim(key).len == 0 || key.len > 512 || target.len > 512 ||
       revision < -1 || deadline_ms < 0 || !unicode::valid_utf8(input) ||
       (!interrupt && (trim(input).len == 0 || input.len > 131072)) ||
       (interrupt && input.len > 4096) { return false, false; }
    let raw = str("[", interrupt, ",", value::quoted(target)[..], ",", revision, ",", deadline_ms, ",",
        value::quoted(input)[..], "]");
    let hash = effects::digest("aster.code.control.v1", raw);
    let previous = lookup(records, owner, epoch, key);
    if previous >= 0 { return records[previous].fingerprint[..] == hash[..], false; }
    if channel::is_closed(channel_id) { return false, false; }
    let same = state.epoch == epoch && (target.len == 0 || target == state.run_id[..]);
    if !policy::accept_control(state.active, same, revision < 0 || revision == state.turn_revision,
        deadline_ms == 0 || now <= deadline_ms, state.queued_controls) { return false, false; }
    if !interrupt && channel::try_send(channel_id, str(key, "\n", input)) != 1 { return false, false; }
    evict(records, owner, false);
    state.queued_controls++;
    state.last_sequence++;
    var receipt = Receipt { owner: owner, epoch: epoch, session_id: state.session_id, run_id: state.run_id,
        interrupt: interrupt, state: ACCEPTED, sequence: state.last_sequence, turn_id: state.turn_id,
        turn_revision: state.turn_revision, accepted_at_ms: now, .. };
    receipt.request_id.append(key);
    receipt.fingerprint.append(hash[..]);
    records.push(receipt);
    if interrupt {
        state.active = false;
        state.interrupt_requested = true;
    }
    return true, interrupt;
}

fn resolve(item: Receipt&, state: Snapshot&, applied: bool, ended: bool, now: i64) {
    let outcome = policy::control_result(item.state, applied, ended);
    if item.state == outcome { return; }
    item.state = outcome;
    if applied {
        item.turn_id = state.turn_id;
        item.turn_revision = state.turn_revision;
        item.applied_at_ms = now;
    }
    state.queued_controls--;
}

fn acknowledge(records: Receipt[>..]&, state: Snapshot&, owner: i64, key: const u8[:], applied: bool) {
    let index = lookup(records, owner, state.epoch, key);
    if index >= 0 && !records[index].interrupt {
        resolve(records[index], state, applied, false, time_ns() / 1000000);
    }
}

fn finish(records: Receipt[>..]&, state: Snapshot&, owner: i64, cancelled: bool) {
    state.active = false;
    let now = time_ns() / 1000000;
    for i in records.len {
        let item = records[i];
        if item.owner == owner && item.epoch == state.epoch {
            resolve(records[i], state, cancelled && item.interrupt, true, now);
        }
    }
}
