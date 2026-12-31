namespace tools;
import std;
import crypto;
import os;
import aster_os;
import path;
import regex;
import text.unicode;
import .permission_rules;
import .images;
import json;
import .turn;
import .store;
import .value;
import .file_text;
import .read_page;

fn valid_text(bytes: const u8[:]) -> bool {
    if contains(bytes, 0) { return false; }
    var canonical: u8[>..] = [];
    each_utf8(bytes) { cp => push_utf8(canonical, cp); }
    return canonical[..] == bytes;
}

// No path component may redirect to a different tree. Metadata and credentials
// are reserved for the host. Only explicit file operations can create parents.
fn safe_component(part: const u8[:]) -> bool {
    if part == ".." || part.len > 255 || ends_with(part, ".") || ends_with(part, " ") || contains(part, ':') || contains(part, '\\') || !config::clean(part) { return false; }
    let lower = permissions::lowercase(part);
    return lower[..] != ".aster" && lower[..] != ".git" && lower[..] != ".ssh" && lower[..] != ".env" && !starts_with(lower[..], ".env.");
}

// Only a trusted interactive client supplies these roots. Keep canonical
// paths so replacing a granted directory with a symlink cannot retarget it.
fn valid_directory_grant(root: const u8[:]) -> bool {
    if root.len == 0 || root.len > 4096 || !config::clean(root) || !path::is_abs(root) ||
       path::dir(root).len == 0 || path::dir(root) == root || path::is_sep(root[root.len - 1]) { return false; }
    var name = root;
    while name.len > 0 {
        let parent = path::dir(name);
        if parent.len == 0 || parent == name { break; }
        if !safe_component(path::base(name)) { return false; }
        name = parent;
    }
    var actual: u8[>..] = [];
    return stat_kind(root, false) == 2 && realpath(root, actual) && actual[..] == root;
}

fn directory_grants(entries: json::Node?, out: u8[>..]&) -> bool {
    if !value::is_array(entries) { return false; }
    guard entries else { return false; }
    var count = 0;
    json::each(entries) { entry =>
        count++;
        let root, ok = json::as_string(entry);
        if count > 8 || !ok || !valid_directory_grant(root) { return false; }
        out.append(root);
        out.push(0);
    }
    return true;
}

fn resolve(workspace: const u8[:], requested: const u8[:], create: bool, target: u8[>..]&, allow_missing: bool = false,
           local_links: bool = false, inspect_leaf: bool = false) -> bool {
    if requested.len == 0 || requested.len > 4096 || !config::clean(requested) { return false; }
    var relative = requested;
    if path::is_abs(requested) {
        if requested.len == workspace.len && same_prefix(workspace, requested) { relative = requested[..0]; }
        else if requested.len > workspace.len && same_prefix(workspace, requested) &&
                (path::is_sep(workspace[workspace.len - 1]) || path::is_sep(requested[workspace.len])) {
            relative = requested[if path::is_sep(workspace[workspace.len - 1]) { workspace.len } else { workspace.len + 1 }..];
        } else { return false; }
    }
    var normalized: u8[>..] = [];
    for c in relative {
        if c == ':' { return false; }
        normalized.push(if c == '\\' { '/' } else { c });
    }
    let parts = split(normalized[..], '/');
    target.append(workspace);
    for part, i in parts {
        if part.len == 0 || part == "." { continue; }
        if !safe_component(part) { return false; }
        if !ends_with(target[..], "/") && !ends_with(target[..], "\\") { target.push('/'); }
        target.append(part);
        var kind = stat_kind(target, false);
        if kind == 3 && local_links && !create {
            var link: u8[>..] = [];
            if !realpath(target, link) || link.len <= workspace.len || !inside(workspace, link) { return false; }
            let start = if path::is_sep(workspace[workspace.len - 1]) { workspace.len } else { workspace.len + 1 };
            for name in split(link[start..], '/') { if !safe_component(name) { return false; } }
            target.clear();
            target.append(link[..]);
            kind = stat_kind(target, false);
        }
        if kind == 3 { return false; }
        // Only a read may classify a special leaf. Never traverse it,
        // delegate it to a client, or open it as a byte stream.
        if kind == 4 { return inspect_leaf && !create && i + 1 == parts.len; }
        if i + 1 < parts.len {
            if kind == 0 && allow_missing { continue; }
            if kind == 0 && create && !make_dir(target) { return false; }
            if stat_kind(target, false) != 2 { return false; }
        }
    }
    return true;
}

fn lower_ascii(ch: u8) -> u8 {
    return if ch >= 'A' && ch <= 'Z' { ch + 32 } else { ch };
}

fn same_prefix(root: const u8[:], file: const u8[:]) -> bool {
    if file.len < root.len { return false; }
    let drive = root.len >= 2 && root[1] == ':' && file.len >= 2 && file[1] == ':' &&
        ((root[0] >= 'A' && root[0] <= 'Z') || (root[0] >= 'a' && root[0] <= 'z')) &&
        ((file[0] >= 'A' && file[0] <= 'Z') || (file[0] >= 'a' && file[0] <= 'z'));
    for i in root.len {
        let a = root[i];
        let b = file[i];
        if i == 0 && drive {
            if lower_ascii(a) != lower_ascii(b) { return false; }
        } else if path::is_sep(a) && path::is_sep(b) {
            continue;
        } else if a != b {
            return false;
        }
    }
    return true;
}

fn inside(workspace: const u8[:], file: const u8[:]) -> bool {
    return (file.len == workspace.len && same_prefix(workspace, file)) ||
        (workspace.len > 0 && file.len > workspace.len && same_prefix(workspace, file) &&
         (path::is_sep(workspace[workspace.len - 1]) || path::is_sep(file[workspace.len])));
}

fn display(run: const agent::Run&, file: const u8[:]) -> u8[>..] {
    if inside(run.workspace, file) && file.len > run.workspace.len + 1 { return str(file[run.workspace.len + 1..]); }
    if file[..] == run.workspace[..] { return str("."); }
    return str(file);
}

// A macOS client may use /var while the session owns /private/var.
// Only map the exact original mount after checking its current identity.
fn resolve_for(run: const agent::Run&, file: const u8[:], create: bool, out: u8[>..]&, allow_missing: bool = false,
               local_links: bool = false, inspect_leaf: bool = false) -> bool {
    let base = run.client_workspace[..];
    if base.len > 0 && base != run.workspace[..] && path::is_abs(file) && starts_with(file, base) &&
        file.len > base.len && path::is_sep(file[base.len]) {
        var real: u8[>..] = [];
        if !realpath(base, real) || real[..] != run.workspace[..] { return false; }
        return resolve(run.workspace, file[base.len + 1..], create, out, allow_missing, local_links, inspect_leaf);
    }
    // TUI may have already canonicalized the session root, while model tool
    // arguments retain the system-provided /var path on macOS.
    if starts_with(file, "/var/") && starts_with(run.workspace[..], "/private/var/") {
        let alias = run.workspace[8..];
        if file.len > alias.len && starts_with(file, alias) && file[alias.len] == '/' {
            var real: u8[>..] = [];
            if !realpath(alias, real) || real[..] != run.workspace[..] { return false; }
            return resolve(run.workspace, file[alias.len + 1..], create, out, allow_missing, local_links, inspect_leaf);
        }
    }
    if run.additional_directories.len > 0 && path::is_abs(file) && !inside(run.workspace, file) {
        for root in split(run.additional_directories[..], 0) {
            if root.len == 0 || !inside(root, file) { continue; }
            var actual: u8[>..] = [];
            if !realpath(root, actual) || actual[..] != root || stat_kind(root, false) != 2 { return false; }
            return resolve(root, file, create, out, allow_missing, local_links, inspect_leaf);
        }
    }
    return resolve(run.workspace, file, create, out, allow_missing, local_links, inspect_leaf);
}

fn read_client(run: const agent::Run&, file: const u8[:], rich: bool, out: u8[>..]&) -> i64 {
    // The host may have opened the same root through an alias, e.g. /var on macOS.
    var verified: u8[>..] = [];
    if !realpath(run.client_workspace, verified) || verified[..] != run.workspace[..] || !starts_with(file, run.workspace[..]) {
        out.append("Client workspace changed");
        return -1;
    }
    let display = str(run.client_workspace[..], file[run.workspace.len..]);
    var response: u8[>..] = [];
    let params = str("{\"sessionId\":\"", run.session[..], "\",\"path\":", value::quoted(display)[..], "}");
    let ok = agent::request(run, "fs/read_text_file", params, 5, response);
    if response.len == 0 { out.append("Client file read timeout"); return -1; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let result, err = json::parse(response, doc, decoded);
    if !ok || err.len > 0 {
        let code = value::number(result, "code");
        if code == -32002 || code == -32601 { return 0; }
        out.append("Client file read transport failure");
        return -1;
    }
    let s, has = json::as_string(json::member(result, "content"));
    if !has { out.append("Client file read transport failure"); return -1; }
    let observation = json::member(json::member(result, "_meta"), "asterDocument");
    if observation {
        if value::text(observation, "path") != display[..] { out.append("Client returned a foreign document"); return -1; }
        if value::flag(json::member(observation, "snapshot"), "diskConflict") { out.append("Client document conflict"); return -1; }
    }
    if rich { value::write(out, result); }
    else { out.append(s); }
    return 1;
}

fn read_blocked(run: const agent::Run&, file: const u8[:]) -> bool {
    return permissions::read_denied(run.denies, run.workspace, file) ||
        (run.workspace[..] != run.client_workspace[..] && permissions::read_denied(run.denies, run.client_workspace, file));
}

const READ_TEXT_LIMIT = 16777216;

fn read_failure(name: const u8[:], kind: i32, size: i64, problem: u8[>..]&) {
    format(problem, "Failed to read file ", name, ": ");
    if kind == 0 { problem.append("no file found at this exact workspace path."); }
    else if kind != 1 { format(problem, "Refusing to read ", name, ": not a regular file"); }
    else if size > READ_TEXT_LIMIT {
        format(problem, "file too large to read as text: ", name, " is ", size, " bytes, limit is ", READ_TEXT_LIMIT);
    } else { problem.append("Unable to read workspace file"); }
}

// Return 0 for disk, 1 for a client buffer and -1 for an explicit failure.
// File size is checked before allocation and by the bounded reader after open.
fn read_source(run: const agent::Run&, file: const u8[:], rich: bool, allow_image: bool, data: u8[>..]&, problem: u8[>..]&) -> i64 {
    let name = display(run, file);
    let kind = stat_kind(file, false);
    if kind != 0 && kind != 1 { read_failure(name, kind, 0, problem); return -1; }
    if run.client_read && inside(run.workspace, file) {
        let status = read_client(run, file, rich, data);
        if status < 0 { problem.append(data[..]); return -1; }
        if status > 0 {
            if data.len > READ_TEXT_LIMIT { read_failure(name, 1, data.len, problem); return -1; }
            return 1;
        }
    }
    let lower = permissions::lowercase(name);
    let image = allow_image && (ends_with(lower[..], ".png") || ends_with(lower[..], ".jpg") ||
        ends_with(lower[..], ".jpeg") || ends_with(lower[..], ".gif") || ends_with(lower[..], ".webp"));
    let cap = if image { images::MAX_IMAGE } else { READ_TEXT_LIMIT };
    if !store::read_bounded(file, cap, data) {
        read_failure(name, stat_kind(file, false), stat_size(file, false), problem);
        return -1;
    }
    if data.len > READ_TEXT_LIMIT && images::kind(data).len == 0 {
        read_failure(name, 1, data.len, problem);
        return -1;
    }
    return 0;
}

fn read_batch(run: const agent::Run&, args: json::Node?, out: u8[>..]&, details: u8[>..]&) -> bool {
    let files = json::member(args, "files");
    guard files else { return false; }
    let limit = if json::member(args, "max_output_bytes") { value::number(args, "max_output_bytes", 0) } else { 65536 };
    if !value::is_array(files) || limit < 1024 || limit > 98304 || json::member(args, "file_path") ||
        json::member(args, "offset") || json::member(args, "byte_offset") || json::member(args, "limit") {
        out.append("Invalid arguments for tool 'read': use files or file_path, and put line and byte ranges on each batch entry");
        return false;
    }
    var items: readpage::Item[>..] = [];
    json::each(files) { item =>
        let requested = value::text(item, "path");
        var full: u8[>..] = [];
        var row = readpage::Item { .. };
        if !value::fields(item, " path offset limit byte_offset ") || trim(requested).len == 0 || items.len >= 32 ||
            !readpage::window(item, true, row.window) {
            format(out, "Invalid arguments for tool 'read': /files/", items.len,
                " requires a non-empty path and optional offset, limit, byte_offset [permanent - change the arguments before retrying]");
            return false;
        }
        if !resolve_for(run, requested, false, full, true, true, true) ||
            full.len == 0 || full.len > 4096 || read_blocked(run, requested) || read_blocked(run, full) {
            out.append("Invalid or denied batch read target");
            return false;
        }
        row.file.append(display(run, full)[..]);
        for previous in items {
            if row.file[..] == previous.file[..] { out.append("Invalid arguments for tool 'read': duplicate path in files"); return false; }
        }
        items.push(row);
    }
    if items.len == 0 { out.append("Invalid arguments for tool 'read': files must contain at least one entry"); return false; }
    var successes = 0;
    var failures = 0;
    var lines = 0;
    var completed = 0;
    var progress = 0;
    var discarded = 0;
    var sources: u8[>..] = [];
    for item, i in items {
        if sync::cancel_token_is_canceled(run.cancel) { return false; }
        var current: u8[>..] = [];
        var bytes: u8[>..] = [];
        var problem: u8[>..] = [];
        var page = readpage::Page { .. };
        if !resolve_for(run, item.file, false, current, true, false, true) || read_blocked(run, current) {
            problem.append("Workspace path changed");
        } else if read_source(run, current, false, false, bytes, problem) >= 0 {
            if !valid_text(bytes) { format(problem, "Failed to read file ", item.file[..], ": stream did not contain valid UTF-8"); }
            else if !readpage::numbered(bytes, item.window, page, problem, true, limit) && problem.len == 0 {
                problem.append("Unable to read requested range");
            }
        }
        if problem.len > 0 {
            page.text.append(problem[..]);
            page.ends.push(page.text.len);
        }
        let action = readpage::append_segment(out, items, i, page, limit);
        if action < 0 { out.clear(); out.append("Batch read budget too small for a line plus continuation"); return false; }
        discarded += page.discarded_bytes;
        if page.included > 0 {
            if problem.len == 0 {
                if sources.len > 0 { sources.push(','); }
                json::format_string(sources, item.file);
                successes++;
                if !page.empty { lines += page.included; }
            } else { failures++; }
            if page.included == page.ends.len && !page.more { completed++; }
            else { progress = page.included; }
        } else { discarded += page.text.len; }
        if action == 0 { break; }
    }
    let partial = completed < items.len;
    let status = if partial { "partial" } else if failures > 0 { "partial_failure" } else { "complete" };
    format(details, "{\"source_anchors\":[", sources[..], "],\"batch\":{\"status\":\"", status, "\",\"requested_files\":", items.len,
        ",\"successful_files\":", successes, ",\"failed_files\":", failures, ",\"completed_files\":", completed,
        ",\"partial_files\":", if progress > 0 { 1 } else { 0 }, ",\"returned_lines\":", lines,
        ",\"max_output_bytes\":", limit, ",\"output_bytes\":", out.len, ",\"discarded_bytes\":", discarded,
        ",\"discarded_items\":", items.len - completed, ",\"truncated\":", partial,
        ",\"continuation\":", readpage::continuation(items, completed, progress)[..], "}}");
    return successes > 0 || partial;
}

fn read_text(run: const agent::Run&, args: json::Node?, rich: bool, out: u8[>..]&, dir: const u8[:], photos: images::Batch&, details: u8[>..]&) -> bool {
    // Models commonly emit the optional batch field as an empty array while
    // using the single-file form. Treat that shape as the single-file request
    // described by file_path. A non-empty files array remains batch-only.
    let files = json::member(args, "files");
    if !rich && files && value::is_array(files) && files.first != null { return read_batch(run, args, out, details); }
    var file: u8[>..] = [];
    if value::text(args, "file_path").len == 0 { out.append("Invalid arguments for tool 'read': /file_path must be a non-empty string"); return false; }
    if !resolve_for(run, value::text(args, "file_path"), false, file, true, true, true) { out.append("Invalid workspace path"); return false; }
    if read_blocked(run, file) { out.append("Tool denied by the active policy"); return false; }
    var data: u8[>..] = [];
    let status = read_source(run, file, rich, !rich, data, out);
    if status < 0 { return false; }
    if status == 0 && !rich && images::kind(data).len > 0 {
        if !images::tool(dir, data, photos) { out.append("Unable to store the image safely"); return false; }
        format(details, "{\"source_anchors\":[", value::quoted(display(run, file))[..],
            "],\"media_type\":\"", images::kind(data), "\",\"bytes\":", data.len, "}");
        format(out, "Read image ", value::text(args, "file_path"), " (", images::kind(data), ", ", data.len, " bytes).");
        return true;
    }
    if !valid_text(data) {
        format(out, "Failed to read file ", display(run, file)[..], ": stream did not contain valid UTF-8");
        return false;
    }
    if rich { out.append(data[..]); return true; }
    var request = readpage::Range { .. };
    if !readpage::window(args, false, request) { out.append("Invalid read range"); return false; }
    var page = readpage::Page { .. };
    if !readpage::numbered(data, request, page, out, false) { return false; }
    readpage::describe(display(run, file), data, request, value::number(args, "limit", 2000), page, details);
    out.append(page.text[..]);
    return true;
}

// Serialize native writes across ACP workers sharing this state root.
fn change_lock(run: const agent::Run&) -> u64 {
    if run.root.len == 0 || stat_kind(run.root, false) != 2 { return 0; }
    let lock = config::join_path(run.root, "workspace-write.lock");
    if stat_kind(lock, false) == 0 && (!append_file(lock, "") || !chmod(lock, 384)) { return 0; }
    for _ in 250 {
        if sync::cancel_token_is_canceled(run.cancel) { return 0; }
        let handle = filelock::acquire(lock, true);
        if handle != 0 { return handle; }
        sleep_ms(4);
    }
    return 0;
}

fn change(run: const agent::Run&, args: json::Node?, edit: bool, out: u8[>..]&, diff: u8[>..]&, committed: u8[>..]&) -> bool {
    let lock = change_lock(run);
    if lock == 0 { out.append("Workspace write lock unavailable"); return false; }
    defer filelock::release(lock);
    let rel = value::text(args, "file_path");
    var file: u8[>..] = [];
    let mode = value::text(args, "mode");
    let preview, boolean = json::as_bool(json::member(args, "dry_run"));
    if json::member(args, "dry_run") && !boolean { out.append("dry_run must be a boolean"); return false; }
    let create = !edit && !preview && (mode == "overwrite" || !json::member(args, "mode"));
    if !resolve_for(run, rel, create, file, preview && !edit) { out.append("Workspace boundary or invalid workspace path"); return false; }
    let kind = stat_kind(file, false);
    if kind != 0 && kind != 1 { out.append("Expected a regular workspace file"); return false; }
    var before: u8[>..] = [];
    if kind == 1 && (!store::read_bounded(file, 8388608, before) || !valid_text(before)) { out.append("Unable to read original text"); return false; }
    var after: u8[>..] = [];
    var replacements = 0;
    var repeated = false;
    if edit {
        if kind != 1 { out.append("Edit needs an existing file"); return false; }
        if !textops::edit(args, before, after, out, replacements) { return false; }
    } else if !textops::write(args, before, kind == 1, after, out, repeated) { return false; }
    if !valid_text(after) { out.append("Expected a UTF-8 text file"); return false; }
    if repeated {
        format(out, "Append already applied to ", rel, " (", after.len, " bytes). Next expected_offset=", after.len);
        return true;
    }
    if after.len > 8388608 { out.append("File too large"); return false; }
    if !preview {
        let permissions = stat_mode(file, false);
        var original: u8[>..] = [];
        var target: u8[>..] = [];
        if !resolve_for(run, rel, false, target) || file[..] != target[..] ||
            (kind == 1 && (!store::read_bounded(file, 8388608, original) || original[..] != before[..])) ||
            sync::cancel_token_is_canceled(run.cancel) || stat_kind(file, false) != kind || !write_file_atomic(file, after) {
            out.append("Write failed");
            return false;
        }
        if permissions >= 0 && !chmod(file, permissions & 511) { out.append("File mode could not be restored"); return false; }
        var fresh: u8[>..] = [];
        if !store::read_bounded(file, 8388608, fresh) || fresh[..] != after[..] { out.append("File changed during commit"); return false; }
        committed.append("sha256:");
        crypto::sha256_hex(after, committed);
        committed.append(display(run, file)[..]);
    }
    if before.len + after.len <= 4194304 {
        let original = if kind == 0 { str("null") } else { value::quoted(before) };
        format(diff, "{\"type\":\"diff\",\"path\":", value::quoted(file)[..], ",\"oldText\":", original[..], ",\"newText\":", value::quoted(after)[..], "}");
    }
    format(out, if preview { "Preview " } else { "Updated " }, rel, " (", after.len, " bytes)");
    if edit { format(out, ", ", replacements, " replacements"); }
    else { format(out, ". Next expected_offset=", after.len); }
    return true;
}
