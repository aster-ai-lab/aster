// Opt-in diagnostics. Trace only phase names, request ownership, duration
// and aggregate counters. Never pass input, source, credentials or paths.
namespace phases;
import std;
import os;
import crypto;
import .store;
import .config;

fn prepare(file: u8[..4096]&) {
    var policy: u8[>..] = [];
    if !env("ASTER_LOG_FILE", policy) || policy.len > 4096 { return; }
    var enabled = false;
    each_split(policy[..], ',') { rule =>
        let part = trim(rule);
        if part == "debug" || part == "trace" || part == "aster_core::retrieval_phase=debug" ||
            part == "aster_acp::retrieval_phase=debug" || part == "aster_core::retrieval_phase=trace" ||
            part == "aster_acp::retrieval_phase=trace" { enabled = true; }
    }
    var dir: u8[>..] = [];
    if !enabled || !env("ASTER_LOG_DIR", dir) || dir.len == 0 || dir.len > 3800 ||
        stat_kind(dir, false) != 2 || !config::clean(dir) { return; }
    let target = config::join_path(dir, str("aster-acp.", store::unique()[..], ".log"));
    if stat_kind(target, false) == 0 && store::write_private(target, "") { file.append(target[..]); }
}

fn owner(out: u8[>..]&, label: const u8[:], item: const u8[:]) {
    if item.len == 0 { return; }
    format(out, " ", label, "=");
    var valid = item.len <= 128;
    for c in item { if !ascii::is_alnum(c) && !contains("._-", c) { valid = false; } }
    if valid { out.append(item); }
    else {
        var hash: u8[>..] = [];
        crypto::sha256_hex(item, hash);
        format(out, "digest-", hash[..16]);
    }
}

fn finish(file: const u8[:], phase: const u8[:], start: i64, session: const u8[:] = "",
          operation: const u8[:] = "", counters: const u8[:] = "") {
    if file.len == 0 || start <= 0 { return; }
    let elapsed = max(0, clock_ns() - start);
    if stat_kind(file, false) != 1 { return; }
    let size = stat_size(file, false);
    if size < 0 || size > 1046528 { return; }
    var record = str("DEBUG aster_core::retrieval_phase: phase completed phase=", phase, " elapsed_ms=",
                     elapsed / 1000000.0);
    owner(record, "session_id", session);
    owner(record, "operation_id", operation);
    if counters.len != 0 { format(record, " ", counters); }
    record.push('\n');
    if record.len <= 1024 { append_file(file, record); }
}
