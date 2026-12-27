namespace tui;
import std;
import os;
import path;
import json;
import aster_os;
import aster_json;
import aster_core.config_paths;
import aster_core.ignore;
import aster_core.store_files;
import .exchange;

// Use names and manifest keys only. File contents and package script bodies
// are untrusted and must not become instructions for a future session.
fn overview_label(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 96 || !ascii::is_alnum(name[0]) { return false; }
    for c in name { if !ascii::is_alnum(c) && !contains("._-", c) { return false; } }
    return true;
}

fn package_checks(work: const u8[:], checks: u8[>..]&) {
    var data: u8[>..] = [];
    if !store::read_bounded(config::join_path(work, "package.json"), 1048576, data) { return; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let manifest, problem = json::parse(data, nodes, strings);
    let scripts = json::member(manifest, "scripts");
    if problem.len > 0 || !value::is_object(scripts) { return; }
    var manager: const u8[:] = "npm";
    if stat_kind(config::join_path(work, "pnpm-lock.yaml"), false) == 1 { manager = "pnpm"; }
    else if stat_kind(config::join_path(work, "yarn.lock"), false) == 1 { manager = "yarn"; }
    else if stat_kind(config::join_path(work, "bun.lock"), false) == 1 { manager = "bun"; }
    for key in ["lint", "typecheck", "test", "build"] {
        if trim(value::text(scripts, key)).len > 0 { format(checks, "- ", manager, " run ", key, "\n"); }
    }
}

fn project_overview(work: const u8[:]) -> u8[>..] {
    var rows: dirscan::Entry[>..] = [];
    var rules: u8[>..] = [];
    if work.len == 0 || stat_kind(work, false) != 2 || !dirscan::read(work, rows) || rows.len > 10000 { return []; }
    let ignore = config::join_path(work, ".gitignore");
    if stat_kind(ignore, false) != 0 && !store::read_bounded(ignore, 65536, rules) { return []; }
    sort(rows[..]) { a,b => compare(a.name[..], b.name[..]) < 0 }
    var folders: u8[>..] = [];
    var metadata: u8[>..] = [];
    var checks: u8[>..] = [];
    for row in rows {
        let leaf = row.name[..];
        if !overview_label(leaf) || retrieval::ignored(rules, leaf, leaf) { continue; }
        if row.kind == 2 && folders.len < 4096 && leaf != "node_modules" && leaf != "target" && leaf != "dist" {
            format(folders, "- ", leaf, "/\n");
        }
        if row.kind != 1 { continue; }
        if leaf == "package.json" { package_checks(work, checks); }
        if leaf == "README.md" || leaf == "CONTRIBUTING.md" || leaf == "Makefile" || leaf == "justfile" ||
           leaf == "k.kcl" || leaf == "k.lock" || leaf == "go.mod" || leaf == "pyproject.toml" ||
           leaf == "package.json" || leaf == "CMakeLists.txt" || leaf == "pom.xml" || leaf == "build.gradle" {
            format(metadata, "- ", leaf, "\n");
        }
    }
    let title = path::base(work);
    var doc = str("# ", if overview_label(title) { title } else { "Project" }, "\n\n");
    if metadata.len > 0 { format(doc, "## Project references\n\n", metadata[..], "\n"); }
    if folders.len > 0 { format(doc, "## Top-level directories\n\n", folders[..], "\n"); }
    doc.append("## Working here\n\nCheck for more specific AGENTS.md files in the directories you change. ");
    doc.append("Preserve unrelated edits. Keep credentials and local configuration out of commits.\n\n");
    doc.append("## Verification\n\n");
    if checks.len > 0 {
        doc.append("Review the relevant package scripts before running them from the project root.\n\n");
        doc.append(checks[..]);
        doc.push('\n');
    }
    doc.append("Run the checks that cover the change. Report what passed and what remains unverified.\n");
    return doc;
}

fn publish_overview(work: const u8[:], preview: const u8[:]) -> const u8[:] {
    let file = config::join_path(work, "AGENTS.md");
    if stat_kind(file, false) != 0 { return "AGENTS.md already exists. File unchanged."; }
    if preview.len == 0 || project_overview(work)[..] != preview { return "Project changed. Preview /init again."; }
    if !publish_new(file, preview) { return "Cannot create AGENTS.md. No files replaced."; }
    return "Created AGENTS.md in the current workspace.";
}
