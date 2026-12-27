// Worktree state and cleanup belong to the paired ACP service. The terminal
// forwards only explicitly requested actions and renders the typed replies.
namespace worktreecmd;
import std;
import .command_args;
import os;
import time;
import path;
import aster_core.worktree_db;
import json;
import ktui;
import aster_json;
import aster_acp_client;
import aster_core.config_paths;
import .command_help;
import .command_output;
import .options;

root struct Request {
    action: u8[..24] = "",
    ids: u8[>..] = [],
    types: u8[>..] = [],
    repo: u8[>..] = [],
    age: u8[>..] = [],
    force: bool = false,
    preview: bool = false,
    machine: bool = false,
    all: bool = false,
}

fn parse(req: Request&, start: i32) -> i32 {
    var args = cmdargs::Args { .. };
    let code = cmdargs::parse(args, "worktree", start);
    if code >= 0 { return code; }
    let command = grammar::COMMANDS[args.command];
    if grammar::COMMANDS[command.parent].name == "db" { req.action.append("db/"); }
    req.action.append(command.name);
    req.force = cmdargs::has(args, "force");
    req.preview = cmdargs::has(args, "dry_run");
    req.all = cmdargs::has(args, "all");
    req.machine = cmdargs::has(args, "json");
    for v in args.entries {
        let spec = grammar::option(v.index);
        if spec.maximum == 0 { continue; }
        let input = args.bytes[v.first..v.end];
        if trim(input).len == 0 { return cli::missing(spec.display); }
        if spec.id == "ids" || spec.id == "id_or_path" {
            if !path::is_abs(input) && (contains(input, '/') || (path::is_sep('\\') && contains(input, '\\'))) {
                var dir: u8[>..] = [];
                if !cwd(dir) { return cmdout::fail("Cannot determine working directory"); }
                req.ids.append(config::join_path(dir, input));
            } else { req.ids.append(input); }
            req.ids.push(0);
        } else if spec.id == "repo" { req.repo.append(input); }
        else if spec.id == "max_age" { req.age.append(input); }
        else if spec.id == "type" {
            for name in split(input, ',') {
                if trim(name).len == 0 { return cli::missing(spec.display); }
                var kind = str(trim(name));
                to_lower(kind[..]);
                if !registry::valid_kind(kind) { return cli::argument_error("unknown worktree type", command.path); }
                if !grammar::matches(req.types, kind) {
                    if req.types.len > 0 { req.types.push(' '); }
                    req.types.append(kind[..]);
                }
            }
        }
    }
    return -1;
}

// Paths, labels and branches may contain control bytes. Escape these only
// for terminal display. Keep the original values in machine-readable JSON.
fn display(text: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    each_utf8(text) { cp =>
        if cp < 32 || (cp >= 127 && cp <= 159) { out.push('?'); }
        else { push_utf8(out, cp); }
    }
    return out;
}

fn cell(out: u8[>..]&, input: const u8[:], limit: i64) {
    let text = display(input);
    var width = ktui::string_width(text);
    if width <= limit { out.append(text); }
    else {
        var at = 0;
        width = 0;
        while at < text.len {
            let next, columns = ktui::next_grapheme(text, at);
            if width + columns >= limit { break; }
            width += columns;
            at = next;
        }
        format(out, text[..at], "…");
        width++;
    }
    for _ in width..limit { out.push(' '); }
    out.push(' ');
}

struct Count { kind: const u8[:], total: i64 }

fn table(items: json::Node?) -> i32 {
    guard items else { return 1; }
    if !items.first { return cmdout::write("No worktrees found.\n"); }
    var id_width = 16;
    var label_width = 5;
    var kind_width = 4;
    var counts: Count[>..] = [];
    var total = 0;
    json::each(items) { row =>
        let kind = value::text(row, "kind");
        id_width = min(40, max(id_width, ktui::string_width(value::text(row, "id"))));
        label_width = min(24, max(label_width, ktui::string_width(value::text(json::member(row, "metadata"), "label"))));
        kind_width = min(24, max(kind_width, ktui::string_width(kind)));
        var seen = false;
        for entry, i in counts {
            if entry.kind == kind { counts[i].total++; seen = true; break; }
        }
        if !seen { counts.push(Count { kind: kind, total: 1 }); }
        total++;
    }
    var out = str("  ");
    cell(out, "ID", id_width);
    cell(out, "TYPE", kind_width);
    cell(out, "REPO", 6);
    cell(out, "LABEL", label_width);
    cell(out, "BRANCH", 20);
    cell(out, "AGE", 10);
    out.append("PATH\n");
    let now = time::now_unix();
    let home = config::home();
    json::each(items) { row =>
        let created = value::number(row, "created_at");
        let delta = max(0, now - max(0, created));
        let age = if delta < 60 { str(delta, "s ago") } else if delta < 3600 { str(delta / 60, "m ago") }
            else if delta < 86400 { str(delta / 3600, "h ago") } else { str(delta / 86400, "d ago") };
        out.append("  ");
        cell(out, value::text(row, "id"), id_width);
        cell(out, value::text(row, "kind"), kind_width);
        cell(out, value::text(row, "repo_name"), 6);
        cell(out, value::text(json::member(row, "metadata"), "label"), label_width);
        let branch, ok = json::as_string(json::member(row, "git_ref"));
        cell(out, if ok { branch } else { "(detached)" }, 20);
        cell(out, age, 10);
        let location = display(value::text(row, "path"));
        if home.len > 0 && starts_with(location, home) && home.len < location.len &&
           (location[home.len] == '/' || location[home.len] == '\\') {
            format(out, "~", location[home.len..], "\n");
        } else { format(out, location, "\n"); }
    }
    sort(counts[..]) { a, b => compare(a.kind, b.kind) < 0 }
    format(out, "  ", total, " worktrees (");
    for count, i in counts {
        if i > 0 { out.append(", "); }
        format(out, count.total, " ", count.kind);
    }
    out.append(")\n");
    return cmdout::write(out);
}

fn gc(item: json::Node?, preview: bool) -> i32 {
    var out: u8[>..] = [];
    if preview { out.append("Dry run: no changes made.\n"); }
    format(out, "GC report:\n  Dead records removed:      ", value::number(item, "dead_removed"),
        "\n  Expired worktrees removed: ", value::number(item, "expired_removed"), "\n");
    let keys = ["no_repo_paths", "skipped_alive", "never_expiring", "kept_unsafe", "names_collected",
        "not_judged", "unnamed", "remove_failed"];
    let labels = ["Non-repository paths:      ", "Skipped (guarded):         ", "Kept (never expires):      ",
        "Kept (not reclaimable):    ", "Reclaimed names dropped:   ", "Not judged this pass:      ",
        "Naming failed (kept):      ", "Removal failures:          "];
    for key, i in keys {
        let n = value::number(item, key);
        if n <= 0 && key != "skipped_alive" { continue; }
        format(out, "  ", labels[i], n, "\n");
        if key == "kept_unsafe" {
            let reasons = json::member(item, "kept_reasons");
            if reasons {
                var entry = reasons.first;
                while entry {
                    let count, _ = json::as_i64(entry);
                    format(out, "    ", display(entry.key)[..], ": ", count, "\n");
                    entry .= entry.next;
                }
            }
            var shown = 0;
            let kept = json::member(item, "kept");
            if kept {
                json::each(kept) { row =>
                    if shown < 20 { format(out, "      ", display(value::text(row, "path"))[..], "  (", display(value::text(row, "reason"))[..], ")\n"); shown++; }
                }
            }
            if n > shown { format(out, "      and ", n - shown, " more, named in the log\n"); }
        }
    }
    let status = cmdout::write(out);
    if status == 0 && value::number(item, "remove_failed") > 0 { return 1; }
    return status;
}

// The ACP registry accepts at most one type. For a union, select from
// one consistent listing and preserve the registry's original sort order.
fn listing(items: json::Node?, args: const Request&) -> i32 {
    guard items else { return cmdout::fail("Missing worktree listing"); }
    if !contains(args.types, ' ') {
        if args.machine { return cmdout::machine(items); }
        return table(items);
    }
    var body = str("[");
    json::each(items) { item =>
        if grammar::matches(args.types, value::text(item, "kind")) {
            if body.len > 1 { body.push(','); }
            value::write(body, item);
        }
    }
    body.push(']');
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let result, error = json::parse(body, nodes, strings);
    if error.len > 0 { return cmdout::fail("Invalid worktree listing"); }
    if args.machine { return cmdout::machine(result); }
    return table(result);
}

fn request(client: acpclient::Client&, args: const Request&, id: const u8[:]) -> i32 {
    var params: u8[>..] = [];
    let act = args.action[..];
    if act == "list" {
        format(params, "{\"repo\":", if args.repo.len > 0 { value::quoted(args.repo) } else { str("null") },
            ",\"type\":[", if args.types.len > 0 && !contains(args.types, ' ') { value::quoted(args.types) } else { str("") },
            "],\"includeAll\":", args.all, "}");
    } else if act == "gc" {
        format(params, "{\"dryRun\":", args.preview, ",\"maxAge\":", if args.age.len > 0 { value::quoted(args.age) } else { str("null") },
            ",\"force\":", args.force, "}");
    } else if act == "show" || act == "rm" {
        format(params, "{\"idOrPath\":", value::quoted(id)[..]);
        if act == "rm" { format(params, ",\"force\":", args.force, ",\"dryRun\":", args.preview); }
        params.push('}');
    } else { params.append("{}"); }
    let operation = if act == "rm" { "remove" } else { act };
    let method = str("_aster/git/worktree/", operation);
    if !acpclient::handshake(client, .Extension, method, params) {
        let message = if client.error_code == -32601 { "Method not found" } else if client.error_code == -32602 {
            "Invalid params" } else if client.error_code == -32603 { "Internal error" } else { client.error[..] };
        var error = str(message);
        if client.extension.len > 0 { format(error, ": ", client.extension[..]); }
        if act == "rm" {
            write_stderr(str("  error removing ", display(id)[..], ": ", error[..], "\n"));
            return 1;
        }
        return cmdout::fail(error);
    }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let result, parse_error = json::parse(client.extension, nodes, strings);
    if parse_error.len > 0 { return cmdout::fail("Invalid ACP worktree result"); }
    if act == "list" && value::is_array(result) {
        return listing(result, args);
    }
    if (act == "show" || act == "db/stats" || act == "db/rebuild") && value::is_object(result) {
        return cmdout::machine(result);
    }
    if act == "db/path" {
        let file = value::text(result, "path");
        if file.len == 0 { return cmdout::fail("Invalid worktree database path"); }
        print(display(file)[..]);
        return 0;
    }
    if act == "gc" && value::is_object(result) { return gc(result, args.preview); }
    if act == "rm" && value::is_object(result) {
        let path, ok = json::as_string(json::member(result, "resolvedPath"));
        let removed, valid = json::as_bool(json::member(result, "removed"));
        if !ok || path.len == 0 || !valid || removed == args.preview { return cmdout::fail("Worktree removal failed"); }
        print(if args.preview { "  would remove: " } else { "  removed: " }, display(path)[..]);
        return 0;
    }
    return cmdout::fail("Invalid ACP worktree result");
}

fn run(start: i32, identity: const u8[:], build: const u8[:]) -> i32 {
    var args = Request { .. };
    let code = parse(args, start);
    if code >= 0 { return code; }
    var directory: u8[>..] = [];
    if !cwd(directory) { return cmdout::fail("Cannot determine working directory"); }
    var client = acpclient::Client { .. };
    defer acpclient::close(client);
    var work: u8[>..] = [];
    if !acpclient::connect(client, identity, directory, work, "", "", false, build) { return cmdout::fail(client.error); }
    if args.ids.len == 0 { return request(client, args, ""); }
    var errors: i32 = 0;
    for id in split(args.ids, 0) {
        if id.len == 0 { continue; }
        let status = request(client, args, id);
        if status != 0 {
            if client.error_code == 0 { return status; }
            errors = status;
        }
    }
    return errors;
}
