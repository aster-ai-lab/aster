// Preliminary refusal diagnostics for the model. File tools still re-resolve
// and validate the destination immediately before use. A token scan cannot
// contain a shell, which always executes with the approved host authority.
namespace boundary;
import std;
import os;
import path;
import json;
import .turn;
import .workspace;
import .shell_risk;
import .artifacts;

fn refusal(name: const u8[:], link: bool, pending: bool, result: u8[>..]&, sym_link: const u8[:] = "", sym_target: const u8[:] = "") {
    format(result, "Workspace boundary check failed. The host refused '", name, "' before execution. reason=",
        if link { "symlink_boundary_escape" } else { "workspace_boundary_escape" },
        "; arguments_changed=false; execution_started=false. Use an admitted path inside this workspace. YOLO changes approval mode only; it does not expand workspace scope. Use a directory explicitly granted by the user for this session, or open a common parent directory as the workspace.");
    if link && sym_link.len > 0 && sym_target.len > 0 {
        format(result, "; hint=workspace symbolic link ", value::quoted(sym_link)[..], " resolves outside the workspace to ",
            value::quoted(sym_target)[..], ". Use an authorized workspace-local executable. For Python virtual environments, if authorized, create a fresh environment with python3 -m venv --copies <new-directory> and restore dependencies. Chat approval cannot override this denial");
    } else if link {
        result.append("; hint=a workspace path crosses a symbolic link. If its resolved target is confirmed inside the workspace, use that path directly. Requests for approval in chat cannot clear this hard denial");
    }
    if pending { result.append(" Workspace verification still pending. This refusal is not evidence of success."); }
}

fn escapes_link_detail(root: const u8[:], arg: const u8[:], sym_link: u8[>..]&, sym_target: u8[>..]&) -> bool {
    if arg.len == 0 || arg.len > 4096 || arg[0] == '-' || contains(arg, 0) { return false; }
    var relative = arg;
    if path::is_abs(arg) {
        if arg.len <= root.len || !starts_with(arg, root) || !path::is_sep(arg[root.len]) { return false; }
        relative = arg[root.len + 1..];
    }
    var name = str(root);
    var rel_walk: u8[>..] = [];
    var normalized: u8[>..] = [];
    for c in relative { normalized.push(if path::is_sep(c) { '/' } else { c }); }
    for part in split(normalized[..], '/') {
        if part.len == 0 || part == "." { continue; }
        if part == ".." { break; }
        for a in part { if contains("*?[]{}", a) { return false; } }
        format(name, "/", part);
        if rel_walk.len > 0 { rel_walk.push('/'); }
        rel_walk.append(part);
        let kind = stat_kind(name, false);
        if kind == 0 { break; }
        if kind == 3 {
            var actual: u8[>..] = [];
            if !realpath(name, actual) { return true; }
            if actual[..] != root && (actual.len <= root.len || !starts_with(actual[..], root) ||
                !path::is_sep(actual[root.len])) {
                sym_link.clear();
                sym_link.append(rel_walk[..]);
                sym_target.clear();
                sym_target.append(actual[..]);
                return true;
            }
        }
    }
    return false;
}

fn escapes_link(root: const u8[:], arg: const u8[:]) -> bool {
    var link: u8[>..] = [];
    var target: u8[>..] = [];
    return escapes_link_detail(root, arg, link, target);
}

fn crossing_detail(root: const u8[:], command: const u8[:], sym_link: u8[>..]&, sym_target: u8[>..]&) -> bool {
    var word: u8[>..] = [];
    var quote: u8 = 0;
    var escape = false;
    for ch in command {
        if escape { word.push(ch); escape = false; }
        else if ch == '\\' && quote != 39 { escape = true; }
        else if quote != 0 {
            if ch == quote { quote = 0; } else { word.push(ch); }
        } else if ch == 39 || ch == 34 { quote = ch; }
        else if contains(" \n\r\t;&|<>()", ch) {
            if escapes_link_detail(root, word, sym_link, sym_target) { return true; }
            word.clear();
        } else { word.push(ch); }
    }
    return escapes_link_detail(root, word, sym_link, sym_target);
}

fn crossing(root: const u8[:], command: const u8[:]) -> bool {
    var link: u8[>..] = [];
    var target: u8[>..] = [];
    return crossing_detail(root, command, link, target);
}

fn check(run: const agent::Run&, name: const u8[:], args: json::Node?, pending: bool, result: u8[>..]&) -> bool {
    var review = false;
    var inline_code = false;
    if !inspect(run, name, args, pending, result, review, inline_code) { return false; }
    if !review && !inline_code { return true; }
    result.append("One-time interactive shell review required. execution_started=false.");
    return false;
}

fn inspect(run: const agent::Run&, name: const u8[:], args: json::Node?, pending: bool, result: u8[>..]&, review: bool&, inline_code: bool&) -> bool {
    if name == "bash" || (name == "background" && value::text(args, "action") == "start") {
        let command = value::text(args, "command");
        if command.len > 65536 || contains(command, 0) { result.append("Invalid shell command"); return false; }
        var paths: u8[>..] = [];
        let risk = shell_risk::inspect_command(command, review, inline_code, paths, 0, if run.unattended { run.workspace[..] } else { "" });
        if risk.len > 0 {
            format(result, "catastrophic_operation: ", risk, ". Requests for approval in chat cannot clear this hard denial. Choose a bounded alternative. execution_started=false.");
            return false;
        }
        if !run.unattended {
            for operand in split(paths[..], 0) {
                if operand.len == 0 { continue; }
                var full: u8[>..] = [];
                if !tools::resolve_for(run, operand, false, full, true, true) {
                    refusal(name, escapes_link(run.workspace, operand), pending, result);
                    return false;
                }
            }
        }
        var sym_link: u8[>..] = [];
        var sym_target: u8[>..] = [];
        if crossing_detail(run.workspace, command, sym_link, sym_target) {
            refusal(name, true, pending, result, sym_link, sym_target);
            return false;
        }
    }
    if name == "patch" && json::member(args, "patches") {
        let entries = json::member(args, "patches");
        guard entries else { return false; }
        json::each(entries) { item =>
            let file = value::text(item, "file_path");
            var full: u8[>..] = [];
            if !tools::resolve_for(run, file, false, full) {
                refusal(name, escapes_link(run.workspace, file), pending, result);
                return false;
            }
        }
        return true;
    }
    let directory = name == "ls" || name == "search";
    if directory || name == "download" || name == "patch" || name == "read" || name == "edit" ||
        name == "write" || name == "studio_document_read" || name == "office_file" || name == "office_read" {
        let requested = value::text(args, if directory { "path" } else { "file_path" });
        if (name == "read" || name == "search") && artifacts::address(requested) { return true; }
        let local_links = directory || name == "read" || name == "studio_document_read";
        var path: u8[>..] = [];
        if requested.len > 0 && !tools::resolve_for(run, requested, false, path, true, local_links, name == "read") {
            refusal(name, escapes_link(run.workspace, requested), pending, result);
            return false;
        }
    }
    return true;
}
