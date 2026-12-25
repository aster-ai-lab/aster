// One entry per session and engine. Only the owning dispatcher mutates it.
// All times are monotonic milliseconds. A ticket is consumed exactly once.
namespace breaker;
import std;
import channel;
import rand;
import crypto;
import os;

const SLOT_COUNT = 21;

struct Entry {
    generation: i64 = 0,
    until: i64 = 0,
    probe: bool = false,
    ejections: i64 = 0,
    failures: i64 = 0,
    empty: i64 = 0,
    count: i64 = 0,
    cursor: i64 = 0,
    failed_calls: i64 = 0,
    slow_calls: i64 = 0,
    window: i64[20] = [0; 20],
}

fn acquire(entry: Entry&, now: i64) -> i64 {
    if entry.probe || now < entry.until { return -1; }
    if entry.ejections > 0 { entry.probe = true; }
    return entry.generation;
}

fn record(entry: Entry&, failed: bool, elapsed: i64) -> bool {
    let previous = entry.window[entry.cursor];
    let current = (if failed { 1 } else { 0 }) + (if elapsed >= 5000 { 2 } else { 0 });
    entry.failed_calls += (current % 2) - (previous % 2);
    entry.slow_calls += (current / 2) - (previous / 2);
    entry.window[entry.cursor] = current;
    entry.cursor = (entry.cursor + 1) % 20;
    entry.count = min(entry.count + 1, 20);
    return entry.count >= 10 && (entry.failed_calls * 2 >= entry.count || entry.slow_calls * 5 >= entry.count * 4);
}

fn finish(entry: Entry&, ticket: i64, kind: const u8[:], elapsed: i64, now: i64, jitter_ms: i64, retry_ms: i64 = -1,
          threshold: i64 = 3, suspend_ms: i64 = 60000) {
    if ticket != entry.generation { return; }
    if kind == "local_rejection" {
        if entry.probe { entry.probe = false; entry.until = now; }
        return;
    }
    let ignored = kind == "invalid_query" || kind == "provider_invalid_request" || kind == "cancelled";
    if ignored && !entry.probe { return; }
    let success = kind == "success";
    if success && entry.probe {
        entry = Entry { generation: entry.generation, .. };
        return;
    }
    let terminal = kind == "permission_denied" || kind == "provider_permission" ||
                   kind == "provider_authentication" || kind == "provider_quota";
    let immediate = terminal || kind == "rate_limited" || kind == "provider_rate_limited" || kind == "challenge";
    if !ignored {
        entry.failures = if success || kind == "empty" { 0 } else { entry.failures + 1 };
        entry.empty = if kind == "empty" { entry.empty + 1 } else { 0 };
        let high_rate = record(entry, !success, elapsed);
        if !entry.probe && !immediate && !high_rate && entry.failures < threshold && entry.empty < threshold { return; }
    }
    entry.ejections++;
    entry.generation++;
    entry.probe = false;
    var delay = if retry_ms >= 0 { min(86400000, retry_ms) } else if terminal { 900000 } else { suspend_ms };
    for i in 1..min(entry.ejections, 64) {
        delay = min(delay * 2, 86400000);
    }
    var jitter = min(jitter_ms, delay / 10);
    if jitter < 0 {
        var rng, ok = rand::from_os();
        jitter = if ok { rand::range_i64(rng, 0, delay / 10 + 1) } else { 0 };
    }
    entry.until = now + min(86400000, delay + jitter);
}

// The channel is a single-owner cell. It is never held across network IO.
struct SearchKey { digest: u8[..64] = "" }

struct Registry {
    threshold: i64 = 3,
    suspend_ms: i64 = 60000,
    pending: SearchKey[32] = [SearchKey { .. }; 32],
    used: i64 = 0,
    entries: Entry[21] = [Entry { .. }; 21],
}

struct Scope {
    id: u64 = 0,
}

fn create(threshold: i64 = 3, suspend_ms: i64 = 60000) -> Scope {
    let box = channel::open<Registry>(1, 8192);
    let initial = Registry { threshold: max(1, threshold), suspend_ms: clamp(suspend_ms, 0, 86400000), .. };
    if channel::try_send(box, initial) != 1 {
        channel::release(box);
        return Scope { .. };
    }
    return Scope { id: box.id };
}

fn dispose(scope: Scope) {
    if scope.id != 0 { channel::release(channel::Channel<Registry> { id: scope.id }); }
}

fn admit(scope: Scope, index: i64, now: i64) -> i64 {
    if index < 0 || index >= SLOT_COUNT { return -1; }
    if scope.id == 0 { return 0; }
    let box = channel::Channel<Registry> { id: scope.id };
    loop {
        var state, code = channel::try_recv(box);
        if code < 0 { return -1; }
        if code == 0 { sleep_ms(1); continue; }
        let ticket = acquire(state.entries[index], now);
        let remaining = max(0, state.entries[index].until - now);
        if channel::try_send(box, state) != 1 { return -1; }
        return if ticket < 0 { -1 - remaining } else { ticket };
    }
}

fn settle(scope: Scope, index: i64, ticket: i64, kind: const u8[:], elapsed: i64, now: i64, retry_ms: i64 = -1) {
    if scope.id == 0 || index < 0 || index >= SLOT_COUNT || ticket < 0 { return; }
    let box = channel::Channel<Registry> { id: scope.id };
    loop {
        var state, code = channel::try_recv(box);
        if code < 0 { return; }
        if code == 0 { sleep_ms(1); continue; }
        finish(state.entries[index], ticket, kind, elapsed, now, -1, retry_ms, state.threshold, state.suspend_ms);
        channel::try_send(box, state);
        return;
    }
}

// The scope belongs to one live session. Keep only a bounded set of
// fingerprints and consume a repeat once, even across separate turns.
fn search_ticket(scope: Scope, session: const u8[:], query: const u8[:], save: bool) -> bool {
    if scope.id == 0 || session.len == 0 || query.len == 0 { return false; }
    var digest: u8[>..] = [];
    crypto::sha256_hex(str(session, "\0", query), digest);
    let box = channel::Channel<Registry> { id: scope.id };
    loop {
        var state, code = channel::try_recv(box);
        if code < 0 { return false; }
        if code == 0 { sleep_ms(1); continue; }
        var index = -1;
        for i in state.used {
            if state.pending[i].digest[..] == digest[..] { index = i; break; }
        }
        let found = index >= 0;
        if save && !found && state.used == state.pending.len { index = 0; }
        if index >= 0 {
            for i in index+1..state.used { state.pending[i-1] = state.pending[i]; }
            state.used--;
            state.pending[state.used] = SearchKey { .. };
        }
        if save {
            state.pending[state.used].digest.append(digest[..]);
            state.used++;
        }
        if channel::try_send(box, state) != 1 { return false; }
        return found;
    }
}

fn remember_search(scope: Scope, session: const u8[:], query: const u8[:]) {
    search_ticket(scope, session, query, true);
}

fn claim_search(scope: Scope, session: const u8[:], query: const u8[:]) -> bool {
    return search_ticket(scope, session, query, false);
}
