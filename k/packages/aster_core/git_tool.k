// Git is a host tool. Use argument vectors for every invocation and never
// interpret model text as an option, hook, command, or shell expression.
namespace gitops;
import std;
import os;
import json;
import sync;
import .process;
import .lsp;
import .value;
import .workspace;
import .permission_rules;
import .turn;
import .store;
import .listing;
import .git_view;
import aster_os;

struct Tree {
    path: u8[..4096] = "",
    marker: u8[..16384] = "",
    active: bool = true,
}

fn reference(s: const u8[:]) -> bool {
    if s.len == 0 || s.len > 512 || s[0] == '-' || s[0] == '/' || find(s, "..") >= 0 || find(s, "//") >= 0 { return false; }
    for c in s {
        if !ascii::is_alnum(c) && !contains("-_/+.~^", c) { return false; }
    }
    return true;
}

fn readonly(args: json::Node?) -> bool {
    let command = value::text(args, "command");
    let sub = value::text(args, "subcommand");
    if command == "status" || command == "log" || command == "diff" || command == "remote" { return true; }
    if command == "worktree" { return sub == "" || sub == "list"; }
    if command == "branch" { return !json::member(args, "name"); }
    return command == "stash" && !json::member(args, "message") && !value::flag(args, "include_untracked");
}

fn optional_string(args: json::Node?, key: const u8[:]) -> bool {
    let node = json::member(args, key);
    if !node { return true; }
    let _, string = json::as_string(node);
    return string;
}

// Read-only capability and automatic consent are distinct. For example,
// only the cursor form of a worktree listing gets automatic consent.
fn automatic(args: json::Node?) -> bool {
    if !readonly(args) || !optional_string(args, "cursor") { return false; }
    let cmd = value::text(args, "command");
    if cmd == "status" { return value::fields(args, " command "); }
    if cmd == "log" || cmd == "branch" {
        return value::fields(args, " command limit max_count cursor ") &&
            (!json::member(args, "limit") || value::number(args, "limit") > 0) &&
            (!json::member(args, "max_count") || value::number(args, "max_count") > 0);
    }
    if cmd == "diff" {
        return value::fields(args, " command target byte_offset max_bytes ") &&
            (!json::member(args, "target") || reference(value::text(args, "target"))) &&
            (!json::member(args, "byte_offset") || value::number(args, "byte_offset", -1) >= 0) &&
            (!json::member(args, "max_bytes") || value::number(args, "max_bytes") > 0);
    }
    if cmd == "remote" { return value::fields(args, " command remote_name cursor ") && optional_string(args, "remote_name"); }
    if cmd == "stash" { return value::fields(args, " command cursor "); }
    return cmd == "worktree" && value::fields(args, " command subcommand cursor ") &&
        (!json::member(args, "subcommand") || value::text(args, "subcommand") == "list");
}

fn invoke(root: const u8[:], arguments: const u8[:], token: sync::CancelToken, out: u8[>..]&, input: const u8[:] = "\n",
          overrides: const u8[:] = "", binary: bool = false) -> bool {
    var app: u8[>..] = [];
    if !intelligence::executable(root, "git", app) { out.append("Git is unavailable on this host."); return false; }
    var platform: u8[>..] = [];
    host_os(platform);
    let prefix = str(app[..], "\0--no-pager\0-c\0core.hooksPath=", if platform[..] == "windows" { "NUL" } else { "/dev/null" },
        "\0-c\0core.fsmonitor=false\0-c\0color.ui=false\0-c\0protocol.allow=never\0-c\0submodule.recurse=false\0");
    let argv = str(prefix[..], arguments, "\0\0");
    var data: u8[>..] = [];
    var err: u8[>..] = [];
    let rc = process::run(argv, root, input, 30000, 4194304, token, data, err, -1, "", overrides);
    if rc < 0 { out.append("Git cancelled, timed out or exceeded the output budget."); return false; }
    if rc != 0 {
        format(out, "Git failed with exit status ", rc, ". ");
        each_utf8(err[..]) { cp => push_utf8(out, cp); }
        return false;
    }
    if binary { out.append(data); }
    else { each_utf8(data[..]) { cp => push_utf8(out, cp); } }
    return true;
}

fn remove(root: const u8[:], tree: Tree&, token: sync::CancelToken, out: u8[>..]&, force: bool = false) -> bool {
    if !tree.active { return true; }
    var marker: u8[>..] = [];
    var path: u8[>..] = [];
    if !tools::resolve(root, tree.path[..], false, path) || path[..] != tree.path[..] ||
        !store::read_bounded(str(tree.path[..], "/.git"), 16384, marker) || marker[..] != tree.marker[..] { return false; }
    // Keep any changes, including ignored files, after the owning run.
    var status: u8[>..] = [];
    if !invoke(root, str("-C\0", tree.path[..], "\0status\0--porcelain=v1\0--ignored\0--untracked-files=all"), token, status) || (status.len > 0 && !force) { return false; }
    if !invoke(root, str("worktree\0remove\0", if force { "--force\0" } else { "" }, "--\0", tree.path[..]), token, out) { return false; }
    tree.active = false;
    return true;
}

fn finish(root: const u8[:], trees: Tree[>..]&) {
    if trees.len == 0 { return; }
    let clean = sync::cancel_token_new();
    defer sync::cancel_token_release(clean);
    for i in trees.len {
        var message: u8[>..] = [];
        remove(root, trees[i], clean, message);
    }
}

fn worktree(run: const agent::Run&, args: json::Node?, trees: Tree[>..]&, out: u8[>..]&) -> bool {
    let sub = value::text(args, "subcommand");

    let name = value::text(args, "name");
    let requested = value::text(args, "path");
    var path: u8[>..] = [];
    if !tools::resolve_for(run, requested, false, path) || !tools::inside(run.workspace, path) || path[..] == run.workspace[..] { out.append("Workspace boundary check failed"); return false; }
    if sub == "remove" {
        for tree, i in trees {
            if tree.active && path[..] == tree.path[..] && remove(run.workspace, trees[i], run.cancel, out, value::flag(args, "force")) {
                format(out, "Removed worktree at: ", requested);
                return true;
            }
        }
        out.append("No clean worktree owned by this run at this path.");
        return false;
    }
    let base = value::text(args, "base");
    if sub != "create" || !reference(name) || (base.len > 0 && !reference(base)) ||
        stat_kind(path, false) != 0 || trees.len >= 8 { out.append("Invalid worktree, branch or base."); return false; }
    let create, specified = json::as_bool(json::member(args, "new_branch"));
    let cmd = if !specified || create { str("worktree\0add\0-b\0", name, "\0--\0", path[..], "\0", if base.len > 0 { base } else { "HEAD" }) }
        else { str("worktree\0add\0--\0", path[..], "\0", name) };
    if !invoke(run.workspace, cmd, run.cancel, out) { return false; }
    var marker: u8[>..] = [];
    if !store::read_bounded(str(path[..], "/.git"), 16384, marker) || !starts_with(marker[..], "gitdir: ") {
        out.append("Cannot establish ownership of the created worktree."); return false;
    }
    if path.len > 4096 { out.append("Path too long"); return false; }
    var tracked = Tree { .. };
    tracked.path.append(path[..]);
    tracked.marker.append(marker[..]);
    trees.push(tracked);
    format(out, "Created worktree at: ", path[..], "\nBranch: ", name);
    return true;
}

fn status(run: const agent::Run&, out: u8[>..]&) -> bool {
    var branch: u8[>..] = [];
    var commit: u8[>..] = [];
    var state: u8[>..] = [];
    var gitdir: u8[>..] = [];
    if !invoke(run.workspace, "status\0--porcelain\0--short", run.cancel, state) ||
        !invoke(run.workspace, "rev-parse\0--git-dir", run.cancel, gitdir) { out.append("Unable to inspect repository status"); return false; }
    let head = invoke(run.workspace, "rev-parse\0--abbrev-ref\0HEAD", run.cancel, branch);
    let has_commit = invoke(run.workspace, "log\0--oneline\0-1\0--no-decorate", run.cancel, commit);
    var count = 0;
    each_split(state[..], '\n') { line => if line.len > 0 { count++; } }
    let dirty = if count == 0 { str("clean") } else { str(count, " uncommitted change(s)") };
    format(out, "Workspace: ", run.workspace[..], "\nBranch:    ", if head { trim(branch[..]) } else { "(detached)" },
        "\nCommit:    ", if has_commit { trim(commit[..]) } else { "" }, "\nStatus:    ", dirty[..],
        "\nWorktree:  ", if find(gitdir, ".git/worktrees") >= 0 { "yes (linked)" } else { "no (main)" });
    return true;
}

fn list(run: const agent::Run&, args: json::Node?, cmd: const u8[:], out: u8[>..]&) -> bool {
    var w = listing::Window { .. };
    if !gitview::window(args, cmd == "log", w, out) { return false; }
    var argv: u8[>..] = [];
    if cmd == "log" {
        format(argv, "log\0--no-decorate\0-z\0--abbrev=7\0--format=%h - %an (%ad)%n  %s\0--date=format:%Y-%m-%d %H:%M\0--max-count=",
            min(5001, w.offset + w.limit + 1));
    } else if cmd == "branch" { argv.append("branch\0--list\0--format=%(HEAD) %(refname:short)"); }
    else if cmd == "worktree" { argv.append("worktree\0list\0--porcelain\0-z"); }
    else if cmd == "remote" { argv.append("remote\0-v"); }
    else if cmd == "stash" { argv.append("stash\0list\0--format=%s"); }
    else { out.append("Invalid Git collection"); return false; }
    var raw: u8[>..] = [];
    if !invoke(run.workspace, argv, run.cancel, raw) {
        if cmd == "remote" { out.append("Unable to inspect remote configuration."); }
        else { out.append(raw[..]); }
        return false;
    }
    return gitview::rows(cmd, w, raw, value::text(args, "remote_name"), out);
}

fn safe_paths(run: const agent::Run&, argv: const u8[:]) -> bool {
    var files: u8[>..] = [];
    if !invoke(run.workspace, argv, run.cancel, files) { return false; }
    for file in split(files[..], 0) {
        if file.len == 0 { continue; }
        if file.len > 4096 || contains(file, '\\') || starts_with(file, "/") { return false; }
        for part in split(file, '/') { if !tools::safe_component(part) { return false; } }
        var raw = str("{\"file_path\":", value::quoted(file)[..], "}");
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let item, error = json::parse(raw, nodes, buf);
        if error.len != 0 || tools::denied(run, "write", item) || tools::denied(run, "edit", item) { return false; }
    }
    return true;
}

fn mutation(run: const agent::Run&, args: json::Node?, cmd: const u8[:], out: u8[>..]&) -> bool {
    let name = value::text(args, "name");
    let ref = value::text(args, "ref");
    let base = value::text(args, "base");
    let force = value::flag(args, "force");
    var argv: u8[>..] = [];
    var message: u8[>..] = [];
    if cmd == "branch" && reference(name) && (!json::member(args, "base") || reference(base)) {
        let from = if base.len > 0 { base } else { "HEAD" };
        if !safe_paths(run, str("diff\0--name-only\0--no-renames\0--no-ext-diff\0-z\0HEAD\0", from, "\0--")) {
            out.append("Branch would touch a restricted path or invalid revision");
            return false;
        }
        format(argv, "checkout\0-b\0", name, "\0", from, "\0--");
        format(message, "Created branch: ", name, " (based on ", from, ")");
    } else if cmd == "checkout" && reference(ref) {
        if !safe_paths(run, str("diff\0--name-only\0--no-renames\0--no-ext-diff\0-z\0HEAD\0", ref, "\0--")) ||
            (force && !safe_paths(run, "diff\0--name-only\0--no-renames\0--no-ext-diff\0-z\0HEAD\0--")) {
            out.append("Checkout would touch a restricted path or invalid revision");
            return false;
        }
        format(argv, "checkout\0--no-guess\0", if force { "--force\0" } else { "" }, ref, "\0--");
        format(message, "Checked out: ", ref);
    } else if cmd == "stash" {
        let text = value::text(args, "message");
        let untracked = value::flag(args, "include_untracked");
        if contains(text, 0) || text.len > 4096 { out.append("Invalid stash message"); return false; }
        if !safe_paths(run, "diff\0--name-only\0--no-renames\0--no-ext-diff\0-z\0HEAD\0--") ||
            (untracked && !safe_paths(run, "ls-files\0--others\0--exclude-standard\0-z\0--\0.\0:(exclude).aster")) {
            out.append("Stash would touch a restricted path");
            return false;
        }
        argv.append("stash\0push");
        if untracked { argv.append("\0--include-untracked"); }
        if text.len > 0 { format(argv, "\0-m\0", text); }
        argv.append("\0--\0.\0:(exclude).aster");
        message.append("Created stash");
    } else { out.append("Invalid Git command or revision"); return false; }
    var receipt: u8[>..] = [];
    if !invoke(run.workspace, argv, run.cancel, receipt) { out.append(receipt[..]); return false; }
    out.append(message[..]);
    return true;
}

fn tool(run: const agent::Run&, args: json::Node?, trees: Tree[>..]&, out: u8[>..]&) -> bool {
    let cmd = value::text(args, "command");
    if permissions::restricted(run.denies, "read") { out.append("Git unavailable under file read restrictions"); return false; }
    let marker = stat_kind(config::join_path(run.workspace, ".git"), false);
    if marker != 2 && marker != 1 { out.append("Expected a Git workspace root"); return false; }
    if cmd == "status" { return status(run, out); }
    if cmd == "diff" {
        let target = value::text(args, "target");
        if json::member(args, "target") && !reference(target) { out.append("Invalid diff revision"); return false; }
        var argv = str("diff\0--no-ext-diff\0--no-textconv\0--no-renames");
        if target.len > 0 { format(argv, "\0", target); }
        argv.append("\0--\0.");
        for pattern in [".aster/**", ".ssh/**", ".git/**", ".env", ".env.*"] {
            format(argv, "\0:(exclude,icase,glob)**/", pattern);
        }
        var data: u8[>..] = [];
        if !invoke(run.workspace, argv, run.cancel, data) { out.append("Unable to inspect Git diff"); return false; }
        return gitview::diff(args, data, out);
    }
    if readonly(args) { return list(run, args, cmd, out); }
    let lock = tools::change_lock(run);
    if lock == 0 { out.append("Workspace write lock unavailable"); return false; }
    defer filelock::release(lock);
    if cmd == "worktree" { return worktree(run, args, trees, out); }
    return mutation(run, args, cmd, out);
}

// Capture the same non-ignored workspace as the headless harness while
// keeping both the caller's staging area and private session data out.
fn capture_tree(root: const u8[:]) -> u8[>..] {
    var tmp: u8[>..] = [];
    if !os::create_temp_dir("aster-change-index", tmp) { return str(""); }
    defer { os::remove_dir_all(tmp); }
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    let envp = str("GIT_INDEX_FILE=", tmp[..], "/index\0");
    var result: u8[>..] = [];
    if !invoke(root, "read-tree\0HEAD", token, result, "\n", envp) { return str(""); }
    result.clear();
    if !invoke(root, "add\0-A\0--\0.\0:(exclude).aster\0:(exclude).aster/**", token, result, "\n", envp) { return str(""); }
    result.clear();
    if !invoke(root, "write-tree", token, result, "\n", envp) { return str(""); }
    let tree = trim(result[..]);
    if !tree_id(tree) { return str(""); }
    return str(tree);
}

fn tree_id(tree: const u8[:]) -> bool {
    if tree.len != 40 && tree.len != 64 { return false; }
    for c in tree {
        if (c < '0' || c > '9') && (c < 'a' || c > 'f') { return false; }
    }
    return true;
}

fn diff_trees(root: const u8[:], before: const u8[:], after: const u8[:], patch: u8[>..]&) -> bool {
    if !tree_id(before) || !tree_id(after) { return false; }
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    let args = str("diff\0--binary\0--full-index\0--no-color\0--no-ext-diff\0--no-textconv\0",
        "--src-prefix=a/\0--dst-prefix=b/\0", before, "\0", after, "\0--");
    return invoke(root, args, token, patch, "\n", "", true);
}
