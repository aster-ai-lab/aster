namespace verification;
import std;
import os;
import crypto;
import json;
import sync;
import .policy;
import .effect_run;
import .turn;
import .workspace;
import .store;
import .value;
import .contract;

fn matches_current(run: const agent::Run&, name: const u8[:], kind: i64, mode: i64, expected: const u8[:], bound: i64 = 33554432) -> bool {
    var path: u8[>..] = [];
    var data: u8[>..] = [];
    if sync::cancel_token_is_canceled(run.cancel) || kind < 0 || !tools::resolve_for(run, name, false, path) ||
        stat_kind(path, false) != kind { return false; }
    if kind == 0 { return true; }
    if mode < 0 || (stat_mode(path, false) & 511) != (mode & 511) { return false; }
    if kind == 2 { return true; }
    if expected.len != 71 || !store::read_bounded(path, bound, data) { return false; }
    var hash = str("sha256:");
    crypto::sha256_hex(data, hash);
    return hash[..] == expected;
}

fn current(run: const agent::Run&, log: const effects::Journal&, index: i64) -> bool {
    if index < 0 || index >= log.entries.len { return false; }
    let entry = log.entries[index];
    return matches_current(run, effects::path_of(log, entry), entry.kind, entry.mode, entry.hash);
}

fn all_current(run: const agent::Run&, log: const effects::Journal&) -> bool {
    if log.entries.len == 0 || log.incomplete { return false; }
    for entry, i in log.entries {
        if !entry.checked || !current(run, log, i) { return false; }
    }
    for proof in log.descendants {
        if !matches_current(run, proof.name, 1, proof.mode, proof.hash, proof.bytes) { return false; }
    }
    return true;
}

// Accept only an unambiguous shell word with no expansion. With a single
// quote pair, whitespace is also literal.
fn literal(word: const u8[:]) -> const u8[:], bool {
    let value = trim(word);
    if value.len == 0 || contains(value, '\n') || contains(value, '\r') { return "", false; }
    let quoted = value.len >= 2 && (value[0] == 39 || value[0] == 34) && value[value.len - 1] == value[0];
    let raw = if quoted { value[1..value.len - 1] } else { value };
    if quoted && !contains(raw, value[0]) && value[0] == 39 { return raw, true; }
    for ch in raw {
        if contains("$\"\\", ch) || ch == 96 || (!quoted && contains(" '&;|<>?(){}*[]~!\t#", ch)) { return "", false; }
    }
    return raw, true;
}

fn predicate(input: const u8[:]) -> const u8[:], i64 {
    let part = trim(input);
    if starts_with(part, "test -f ") || starts_with(part, "test -s ") { return part[8..], 1; }
    if starts_with(part, "test -d ") { return part[8..], 2; }
    if starts_with(part, "test \"$(cat ") {
        let clause = part[12..];
        let k = find(clause, ")\" = ");
        if k < 1 { return "", -1; }
        let _, ok = literal(clause[k + 5..]);
        if ok { return clause[..k], 1; }
    }
    return "", -1;
}

// Resolve every operand and stage evidence until the whole command has
// matched. A directory test cannot discharge an unchecked file mutation.
fn examine(run: const agent::Run&, log: const effects::Journal&, part: const u8[:],
           examined: bool[>..]&, pending: effects::CheckedDescendant[>..]&) -> bool {
    let operand, kind = predicate(part);
    let name, ok = literal(operand);
    var path: u8[>..] = [];
    if !ok || kind < 0 || contains(name, '\\') || !tools::resolve_for(run, name, false, path) ||
        stat_kind(path, false) != kind { return false; }
    let relative = tools::display(run, path);
    let index = effects::entry_index(log, relative);
    if index >= 0 {
        if log.entries[index].kind != kind || !current(run, log, index) { return false; }
        examined[index] = true;
    }
    if kind == 2 { return index >= 0; }
    var covered = false;
    for entry, i in log.entries {
        if entry.kind != 2 { continue; }
        let parent = effects::path_of(log, entry);
        if relative.len > parent.len && starts_with(relative, parent) && relative[parent.len] == '/' {
            examined[i] = true;
            covered = true;
        }
    }
    if index >= 0 { return true; }
    if !covered || !starts_with(trim(part), "test -f ") || log.descendants.len + pending.len >= 256 { return false; }
    var proof = effects::CheckedDescendant { bytes: stat_size(path, false), mode: stat_mode(path, false), .. };
    var remaining = 33554432;
    for item in log.descendants { remaining -= item.bytes; }
    for item in pending { remaining -= item.bytes; }
    var data: u8[>..] = [];
    if relative.len > proof.name.cap || proof.mode < 0 || proof.bytes < 0 || proof.bytes > remaining ||
        !store::read_bounded(path, proof.bytes, data) || data.len != proof.bytes { return false; }
    proof.name.append(relative);
    var hash = str("sha256:");
    crypto::sha256_hex(data, hash);
    proof.hash.append(hash[..]);
    pending.push(proof);
    return true;
}

fn suite_check(run: const agent::Run&, log: effects::Journal&, command: const u8[:]) -> bool {
    log.verified_suite = -1;
    for suite, index in run.suites {
        let exact = suite.workspace == run.workspace[..] && trim(suite.command) == command;
        if !exact { continue; }
        var deliverables = 0;
        var valid = true;
        var fresh = true;
        for entry, i in log.entries {
            if !current(run, log, i) { fresh = false; break; }
            let name = effects::path_of(log, entry);
            if contract::contains_path(suite.transient, name) { continue; }
            if !contract::contains_path(suite.covers, name) { valid = false; break; }
            deliverables++;
        }
        if policy::suite_admission(exact, !log.incomplete, valid, fresh, deliverables) {
            for i in log.entries.len { log.entries[i].checked = true; }
            log.verified_suite = index;
            return true;
        }
    }
    return false;
}

fn shell_check(run: const agent::Run&, log: effects::Journal&, raw: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var bag: u8[>..] = [];
    let args, err = json::parse(raw, nodes, bag);
    if err.len > 0 { return false; }
    let command = trim(value::text(args, "command"));
    if contract::applies(run.suites, run.workspace) { return suite_check(run, log, command); }
    var examined: bool[>..] = [];
    for _ in log.entries { examined.push(false); }
    var pending: effects::CheckedDescendant[>..] = [];
    var count = 0;
    var start = 0;
    loop {
        let delimiter = find(command[start..], "&&");
        let end = if delimiter < 0 { command.len } else { start + delimiter };
        if count >= 256 || sync::cancel_token_is_canceled(run.cancel) ||
            !examine(run, log, command[start..end], examined, pending) { return false; }
        count++;
        if delimiter < 0 { break; }
        start = end + 2;
    }
    for checked, i in examined { if checked { log.entries[i].checked = true; } }
    for proof in pending { log.descendants.push(proof); }
    return all_current(run, log);
}

fn observe(run: const agent::Run&, log: effects::Journal&, tool: const u8[:], args: const u8[:], exit_code: i64, ok: bool,
           observation: const u8[:], committed: const u8[:], totals: agent::Usage&,
           window: effects::ObservationWindow = effects::ObservationWindow { .. }) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let data, issue = json::parse(observation, nodes, decoded);
    if issue.len != 0 { log.incomplete = true; log.verified = false; return; }
    let changes = effects::remember_changes(log, data, window);
    totals.evidence += changes;
    if log.incomplete { log.verified = false; return; }
    if changes > 0 {
        effects::clear_directory_checks(log);
        log.verified = false;
        log.verified_suite = -1;
    }
    // Check after merging the command's own observed writes. A command
    // outside a trusted contract may establish evidence only when read-only.
    if tool == "bash" && (changes == 0 || contract::applies(run.suites, run.workspace)) {
        if !ok || exit_code != 0 { log.verified = false; log.verified_suite = -1; return; }
        let matched = shell_check(run, log, args);
        if policy::verification_gate(log.entries.len > 0, ok, !log.incomplete, exit_code, matched) {
            log.verified = true;
            totals.checks++;
        }
        return;
    }
    if tool == "bash" {
        if ok && exit_code == 0 && !log.incomplete && run.host.disk && !contract::applies(run.suites, run.workspace) && all_current(run, log) {
            log.verified = true;
            totals.checks++;
        }
        return;
    }
    if changes > 0 {
        let edit = tool == "write" || tool == "edit" || tool == "patch" || tool == "office_file";
        let index = if committed.len > 71 { effects::entry_index(log, committed[71..]) } else { -1 };
        let agrees = index >= 0 && log.entries[index].hash[..] == committed[..71] && current(run, log, index);
        let attested = (run.host.disk || (run.host.office && tool == "office_file")) && !contract::applies(run.suites, run.workspace);
        if attested && edit && ok && agrees { log.entries[index].checked = true; }
        let complete = agrees && changes == 1 && all_current(run, log);
        log.verified = policy::attest(attested, edit, ok, changes == 1, agrees, !complete, log.incomplete);
        if log.verified { totals.checks++; }
        return;
    }
}

// For a read-only host task, verify the complete numbered text against a
// separate bounded read. An observation never discharges a mutation.
// Verify the displayed text against a fresh read. Do not use the page
// formatter as the verifier. This check accepts only complete observations,
// including each numbered line and the final line ending description.
fn full_read(bytes: const u8[:], output: const u8[:]) -> bool {
    if bytes.len == 0 || output.len == 0 { return false; }
    var offset = 0;
    var line = 1;
    var raw = 0;
    while offset < bytes.len {
        if line > 2000 { return false; }
        let number = str(line);
        for _ in 6 - number.len {
            if raw >= output.len || output[raw] != ' ' { return false; }
            raw++;
        }
        if !starts_with(output[raw..], number[..]) { return false; }
        raw += number.len;
        if raw >= output.len || output[raw] != '\t' { return false; }
        raw++;
        let extra = find(bytes[offset..], "\n");
        let end = if extra < 0 { bytes.len } else { offset + extra };
        let stop = if extra >= 0 && end > offset && bytes[end - 1] == '\r' { end - 1 } else { end };
        if stop - offset > 2000 || !starts_with(output[raw..], bytes[offset..stop]) { return false; }
        raw += stop - offset;
        if raw >= output.len || output[raw] != '\n' { return false; }
        raw++;
        offset = if extra < 0 { bytes.len } else { end + 1 };
        line++;
    }
    if ends_with(bytes, "\r\n") { return output[raw..] == "[End of file: final line ending is CRLF.]\n"; }
    if ends_with(bytes, "\n") { return output[raw..] == "[End of file: final line ending is LF.]\n"; }
    return output[raw..] == "[End of file: no final newline.]\n";
}

fn verify_read_entry(run: const agent::Run&, log: effects::Journal&, name: const u8[:], segment: const u8[:]) -> u8[>..] {
    if name.len == 0 || name.len > log.checked_read.cap { return str(""); }
    var file: u8[>..] = [];
    var bytes: u8[>..] = [];
    if !tools::resolve_for(run, name, false, file) || !store::read_bounded(file, 1048576, bytes) ||
        !tools::valid_text(bytes) || !full_read(bytes, segment) { return str(""); }
    var digest: u8[>..] = [];
    crypto::sha256_hex(bytes, digest);
    log.checked_read.clear();
    log.checked_read.append(name);
    log.read_digest.clear();
    log.read_digest.append(digest[..]);
    return str("{\"schema\":\"aster.verification_report.v1\",\"subject\":", value::quoted(name)[..],
        ",\"status\":\"passed\",\"checks\":[{\"id\":\"source-content\",\"kind\":\"disk_content\",",
        "\"description\":\"All numbered source lines match the independent file read.\",\"status\":\"passed\",",
        "\"required\":true,\"evidence_uris\":[\"sha256:", digest[..], "\"]}]}");
}

fn batch_segment(output: const u8[:], display_path: const u8[:]) -> u8[>..] {
    let heading = str("=== ", display_path, " ===\n");
    var start = -1;
    if starts_with(output, heading[..]) { start = heading.len; }
    else {
        let marker = str("\n\n", heading[..]);
        let pos = find(output, marker[..]);
        if pos >= 0 { start = pos + marker.len; }
    }
    if start < 0 || start >= output.len { return str(""); }
    let rest = output[start..];
    var end = rest.len;
    for boundary in ["\n\n=== ", "\n\n(Complete:", "\n\n(Partial:"] {
        let idx = find(rest, boundary);
        if idx >= 0 && idx < end { end = idx; }
    }
    return str(rest[..end], "\n");
}

fn read_report(run: const agent::Run&, log: effects::Journal&, args: const u8[:], output: const u8[:]) -> u8[>..] {
    if !run.continuation || run.client_read || log.incomplete || log.entries.len > 0 || log.changed ||
        log.previous.len != 0 || output.len == 0 { return str(""); }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let data, issue = json::parse(args, nodes, strings);
    if issue.len > 0 { return str(""); }
    let name = str(value::text(data, "file_path"));
    let files = json::member(data, "files");
    if files {
        if name.len > 0 || !value::is_array(files) { return str(""); }
        var verified: u8[>..] = [];
        json::each(files) { item =>
            let raw_path = value::text(item, "path");
            if verified.len == 0 && raw_path.len > 0 &&
                !(json::member(item, "offset") && value::number(item, "offset", -1) != 0) &&
                !(json::member(item, "byte_offset") && value::number(item, "byte_offset", -1) != 0) {
                var resolved: u8[>..] = [];
                if tools::resolve_for(run, raw_path, false, resolved) {
                    let shown = tools::display(run, resolved);
                    let seg = batch_segment(output, shown);
                    if seg.len > 0 {
                        let rep = verify_read_entry(run, log, raw_path, seg);
                        if rep.len > 0 { verified.append(rep[..]); }
                    }
                }
            }
        }
        return verified;
    }
    if name.len == 0 || name.len > log.checked_read.cap ||
        (json::member(data, "offset") && value::number(data, "offset", -1) != 0) ||
        (json::member(data, "byte_offset") && value::number(data, "byte_offset", -1) != 0) { return str(""); }
    return verify_read_entry(run, log, name, output);
}

fn ready(run: const agent::Run&, log: const effects::Journal&) -> bool {
    if log.verified { return all_current(run, log); }
    if !run.continuation || log.incomplete || log.entries.len > 0 || log.changed || log.previous.len > 0 ||
        log.checked_read.len == 0 || sync::cancel_token_is_canceled(run.cancel) { return false; }
    var file: u8[>..] = [];
    var bytes: u8[>..] = [];
    if !tools::resolve_for(run, log.checked_read, false, file) || !store::read_bounded(file, 1048576, bytes) { return false; }
    var digest: u8[>..] = [];
    crypto::sha256_hex(bytes, digest);
    return digest[..] == log.read_digest[..];
}

fn checked_report(run: const agent::Run&, log: const effects::Journal&, tool: const u8[:]) -> u8[>..] {
    if !log.verified || !all_current(run, log) { return str(""); }
    let digest = effects::effect_state(log);
    if digest.len != 64 { return str(""); }
    if tool == "bash" && log.verified_suite >= 0 {
        for suite, index in run.suites {
            if index != log.verified_suite { continue; }
            let subject = value::quoted(str("shell:contract:", suite.name));
            let check = value::quoted(str("contract_verify:", suite.name));
            let description = value::quoted(str("The host suite ", suite.command, " returned 0 and covers every changed path."));
            return str("{\"schema\":\"aster.verification_report.v1\",\"subject\":", subject[..], ",\"status\":\"passed\",",
                "\"checks\":[{\"id\":", check[..], ",\"kind\":\"contract_verify\",\"description\":", description[..],
                ",\"status\":\"passed\",\"required\":true}],\"effect_digest\":\"", digest[..], "\"}");
        }
        return str("");
    }
    let kind = if tool == "bash" { "command" } else { "disk_content" };
    let description = if tool == "bash" { "The configured check or path test succeeded against the current workspace identities." }
        else { "The committed bytes match the read-back file at the requested path." };
    return str("{\"schema\":\"aster.verification_report.v1\",\"subject\":\"workspace\",\"status\":\"passed\",",
        "\"checks\":[{\"id\":\"workspace-", kind, "\",\"kind\":\"", kind, "\",\"description\":", value::quoted(description)[..],
        ",\"status\":\"passed\",\"required\":true}],\"effect_digest\":\"", digest[..], "\"}");
}

fn decide(run: const agent::Run&, log: effects::Journal&, stop: const u8[:]) -> i64 {
    if log.verified && !all_current(run, log) { log.verified = false; log.incomplete = true; }
    return policy::verdict(log.changed, log.verified, log.incomplete && log.changed, run.host.strict, log.previous.len > 0,
        stop == "cancelled" || sync::cancel_token_is_canceled(run.cancel));
}

fn worker_ready(run: const agent::Run&, log: effects::Journal&) -> bool {
    let verdict = decide(run, log, "");
    return !log.incomplete && (verdict == 1 || (verdict == 0 && !log.changed));
}

fn message(log: const effects::Journal&, prior: bool) -> u8[>..] {
    let digest = if prior { str(log.previous[..]) } else { effects::current_digest(log) };
    var out = str("completion gate: workspace mutation ", digest[..]);
    for item, i in log.entries {
        if i >= 40 || out.len >= 8192 { out.append(", ..."); break; }
        format(out, if i == 0 { " affecting " } else { ", " }, effects::path_of(log, item));
    }
    out.append(" has no bound Passed verification and no host waiver. Assistant text does not count. Use a read-only check that proves the change.");
    return out;
}
