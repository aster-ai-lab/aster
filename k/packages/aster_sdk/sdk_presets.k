namespace sdk;
import std;
import os;
import json;
import aster_core;
import .sdk;
import .sdk_verification;

struct VerificationPreset {
    id: u8[],
    project_kind: u8[],
    description: u8[],
    commands: VerificationCommand[],
}

fn project_file(root: const u8[:], name: const u8[:]) -> bool {
    return stat_kind(config::join_path(root, name), false) == 1;
}

fn node_manager(root: const u8[:], package: json::Node?) -> u8[>..] {
    let label = value::text(package, "packageManager");
    let at = find(label, "@");
    if at >= 0 {
        let name = label[..at];
        if name.len == 0 || name[0] == '-' { return str(""); }
        for c in name {
            if !ascii::is_alnum(c) && c != '-' && c != '_' { return str(""); }
        }
        return str(name);
    }
    if project_file(root, "pnpm-lock.yaml") { return str("pnpm"); }
    if project_file(root, "yarn.lock") { return str("yarn"); }
    if project_file(root, "bun.lockb") || project_file(root, "bun.lock") { return str("bun"); }
    return str("npm");
}

fn node_presets(root: const u8[:], out: VerificationPreset[>..]&) {
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(root, "package.json"), 4194304, raw) { return; }
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let package, err = json::parse(raw, table, buf);
    let scripts = json::member(package, "scripts");
    if err.len > 0 || !value::is_object(scripts) { return; }
    let manager = node_manager(root, package);
    if manager.len == 0 { return; }
    var commands: VerificationCommand[>..] = [];
    for script in ["test", "typecheck", "lint"] {
        if !json::member(scripts, script) { continue; }
        let bare = manager[..] == "pnpm" || manager[..] == "yarn" || (manager[..] == "npm" && script == "test");
        let text = if script == "test" { "Run JavaScript tests" }
            else if script == "typecheck" { "Run JavaScript type checks" } else { "Run JavaScript lint checks" };
        commands.push(VerificationCommand { id: str("node:", script)[..],
            kind: if script == "typecheck" { "type_check" } else if script == "test" { "test" } else { "lint" },
            description: text, command: str(manager[..], if bare { " " } else { " run " }, script)[..],
            required: script == "test", .. });
    }
    if commands.len > 0 {
        out.push(VerificationPreset { id: "node-default", project_kind: "node",
            description: "Node.js package verification", commands: commands[..] });
    }
}

fn python_presets(root: const u8[:], out: VerificationPreset[>..]&) {
    let pytest = project_file(root, "pytest.ini");
    if !pytest && !project_file(root, "pyproject.toml") { return; }
    var py: u8[>..] = [];
    store::read_bounded(config::join_path(root, "pyproject.toml"), 4194304, py);
    var commands: VerificationCommand[>..] = [];
    if pytest || find(py[..], "[tool.pytest") >= 0 || stat_kind(config::join_path(root, "tests"), false) == 2 {
        commands.push(VerificationCommand { id: "python:test", kind: "test", description: "Run Python tests",
            command: "python -m pytest", required: true, .. });
    }
    if project_file(root, "ruff.toml") || project_file(root, ".ruff.toml") || find(py[..], "[tool.ruff") >= 0 {
        commands.push(VerificationCommand { id: "python:ruff", kind: "lint", description: "Run Ruff lint checks",
            command: "python -m ruff check .", .. });
    }
    if project_file(root, "mypy.ini") || project_file(root, ".mypy.ini") || find(py[..], "[tool.mypy") >= 0 {
        commands.push(VerificationCommand { id: "python:mypy", kind: "type_check", description: "Run mypy type checking",
            command: "python -m mypy .", .. });
    }
    if commands.len > 0 {
        out.push(VerificationPreset { id: "python-default", project_kind: "python",
            description: "Python project verification", commands: commands[..] });
    }
}

// Discovery is passive. The host selects explicit commands separately.
fn verification_presets(app: const Agent&, id: i64) -> VerificationPreset[>..] {
    var out: VerificationPreset[>..] = [];
    if !valid(app, id) { return out; }
    let root = app.workspace;
    if project_file(root, "Cargo.toml") {
        var cargo: VerificationCommand[>..] = [];
        cargo.push(VerificationCommand { id: "rust:fmt", kind: "format", description: "Check Rust formatting",
            command: "cargo fmt -- --check", required: true, .. });
        cargo.push(VerificationCommand { id: "rust:check", kind: "type_check", description: "Run Rust type checking",
            command: "cargo check", required: true, .. });
        cargo.push(VerificationCommand { id: "rust:test", kind: "test", description: "Run Rust tests",
            command: "cargo test", required: true, .. });
        cargo.push(VerificationCommand { id: "rust:clippy", kind: "lint", description: "Run Rust clippy lints",
            command: "cargo clippy -- -D warnings", .. });
        out.push(VerificationPreset { id: "rust-default", project_kind: "rust",
            description: "Rust cargo verification", commands: cargo[..] });
    }
    node_presets(root, out);
    python_presets(root, out);
    if project_file(root, "go.mod") {
        var go: VerificationCommand[>..] = [];
        go.push(VerificationCommand { id: "go:test", kind: "test", description: "Run Go tests",
            command: "go test ./...", required: true, .. });
        go.push(VerificationCommand { id: "go:vet", kind: "lint", description: "Run go vet",
            command: "go vet ./...", .. });
        out.push(VerificationPreset { id: "go-default", project_kind: "go",
            description: "Go module verification", commands: go[..] });
    }
    if project_file(root, "CMakeLists.txt") {
        var cmake: VerificationCommand[>..] = [];
        cmake.push(VerificationCommand { id: "cmake:test", kind: "test", description: "Run CTest tests",
            command: "ctest", required: true, .. });
        out.push(VerificationPreset { id: "cmake-default", project_kind: "cmake",
            description: "CMake CTest verification", commands: cmake[..] });
    }
    return out;
}
