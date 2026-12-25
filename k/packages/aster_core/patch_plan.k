// Patch publication validates all target paths and all hunks first. Each
// replacement uses an atomic file write. On failure, roll back in reverse,
// but never replace content an external writer has subsequently changed.
namespace tools;
import std;
import os;
import json;
import sync;
import crypto;
import aster_os;
import .workspace;
import .turn;
import .value;
import .store;
import .permission_rules;
import .patch_text;
import .file_text;

struct Target {
    path: u8[..4096] = "",
    mode: i32,
    start: i64,
    middle: i64,
    end: i64,
}

root struct PatchSet {
    entries: Target[>..] = [],
    data: u8[>..] = [],
    original_bytes: i64 = 0,
}

fn stage_patch(run: const agent::Run&, plan: PatchSet&, entry: json::Node?, error: u8[>..]&) -> bool {
    let path = value::text(entry, "file_path");
    let delta = value::text(entry, "diff");
    var file: u8[>..] = [];
    if plan.entries.len >= 64 || delta.len == 0 || !resolve_for(run, path, false, file) ||
        file.len > 4096 || stat_kind(file, false) != 1 {
        error.append("Expected up to 64 unified diffs targeting existing workspace files");
        return false;
    }
    if permissions::matches(run.denies, "patch", true, run.workspace, entry) ||
        permissions::matches(run.denies, "patch", true, run.client_workspace, entry) {
        error.append("Patch target denied by policy");
        return false;
    }
    let identity = permissions::lowercase(file);
    for item in plan.entries {
        if permissions::lowercase(item.path)[..] == identity[..] { error.append("Duplicate patch target"); return false; }
    }
    let mode = stat_mode(file, false);
    var before: u8[>..] = [];
    if mode < 0 || !store::read_bounded(file, textops::MAX_TEXT, before) || !valid_text(before) {
        error.append("Unable to read regular UTF-8 file");
        return false;
    }
    var after: u8[>..] = [];
    if !patchtext::apply(before, delta, after, error) { return false; }
    if plan.original_bytes + before.len > 16777216 || plan.data.len + before.len + after.len > 50331648 || !valid_text(after) {
        error.append("Patch batch too large or invalid UTF-8");
        return false;
    }
    var row = Target { mode: mode & 511, start: plan.data.len, middle: plan.data.len + before.len,
        end: plan.data.len + before.len + after.len, .. };
    row.path.append(file[..]);
    plan.original_bytes += before.len;
    plan.entries.push(row);
    plan.data.append(before[..]);
    plan.data.append(after[..]);
    return true;
}

fn matches_file(run: const agent::Run&, row: const Target&, expected: const u8[:], mode: bool = true) -> bool {
    var actual: u8[>..] = [];
    var full: u8[>..] = [];
    return resolve_for(run, row.path, false, full) && full[..] == row.path[..] && stat_kind(full, false) == 1 &&
        (!mode || (stat_mode(full, false) & 511) == row.mode) && store::read_bounded(full, textops::MAX_TEXT, actual) && actual[..] == expected;
}

fn restore_patches(run: const agent::Run&, plan: const PatchSet&, published: i64, message: u8[>..]&) -> bool {
    var n = published;
    var clean = true;
    while n > 0 {
        n--;
        let item = plan.entries[n];
        let before = plan.data[item.start..item.middle];
        let after = plan.data[item.middle..item.end];
        if !matches_file(run, item, after, false) || !write_file_atomic(item.path, before) ||
            !chmod(item.path, item.mode) || !matches_file(run, item, before) {
            format(message, "\nCould not safely restore ", item.path[..], ". Inspect the current file.");
            clean = false;
        }
    }
    if clean && published > 0 { message.append("\nEarlier writes were rolled back."); }
    return clean;
}

fn publish_patches(run: const agent::Run&, plan: const PatchSet&, message: u8[>..]&) -> bool {
    for row in plan.entries {
        if !matches_file(run, row, plan.data[row.start..row.middle]) {
            format(message, "Patch target changed before commit: ", row.path[..]);
            return false;
        }
    }
    for row, i in plan.entries {
        let before = plan.data[row.start..row.middle];
        let after = plan.data[row.middle..row.end];
        if sync::cancel_token_is_canceled(run.cancel) || !matches_file(run, row, before) || !write_file_atomic(row.path, after) {
            format(message, "Patch commit stopped at ", row.path[..]);
            restore_patches(run, plan, i, message);
            return false;
        }
        if !chmod(row.path, row.mode) || !matches_file(run, row, after) {
            format(message, "Patch read-back failed for ", row.path[..]);
            restore_patches(run, plan, i + 1, message);
            return false;
        }
    }
    return true;
}

fn patch(run: const agent::Run&, args: json::Node?, message: u8[>..]&, diff: u8[>..]&, committed: u8[>..]&) -> bool {
    let list = json::member(args, "patches");
    var plan = PatchSet { .. };
    let lock = change_lock(run);
    if lock == 0 { message.append("Workspace write lock unavailable"); return false; }
    defer filelock::release(lock);
    if list {
        if !value::is_array(list) { message.append("Expected patches array"); return false; }
        json::each(list) { row =>
            if !stage_patch(run, plan, row, message) { return false; }
        }
    } else if !stage_patch(run, plan, args, message) { return false; }
    if plan.entries.len == 0 { message.append("Expected at least one patch"); return false; }
    if !publish_patches(run, plan, message) { return false; }
    for row, i in plan.entries {
        let after = plan.data[row.middle..row.end];
        let rel = row.path[run.workspace.len + 1..];
        if i > 0 { message.push('\n'); }
        format(message, "Patched ", rel, " (", after.len, " bytes)");
        if plan.data.len <= 4194304 {
            if i > 0 { diff.push(','); }
            format(diff, "{\"type\":\"diff\",\"path\":", value::quoted(row.path)[..],
                ",\"oldText\":", value::quoted(plan.data[row.start..row.middle])[..], ",\"newText\":", value::quoted(after)[..], "}");
        }
        if plan.entries.len == 1 {
            committed.append("sha256:");
            crypto::sha256_hex(after, committed);
            committed.append(rel);
        }
    }
    return true;
}
