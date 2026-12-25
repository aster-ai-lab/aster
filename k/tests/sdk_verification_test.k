import std;
import os;
import aster_core;
import aster_sdk;
import .sdk_fixture;

fn test_sdk_verification_outcomes_are_durable_and_unbound() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let sid = app.sessions[id].session;
    var reports: u8[>..] = [];
    assert(sdk::verification_reports(app, id, reports) && reports[..] == "[]");
    var commands: sdk::VerificationCommand[>..] = [];
    var skipped: u8[>..] = [];
    assert(sdk::verify_commands(app, id, "none", commands, skipped));
    assert(find(skipped[..], "\"status\":\"skipped\"") >= 0);
    commands.push(sdk::VerificationCommand { id: "ok", command: "exit 0", required: true, .. });
    commands.push(sdk::VerificationCommand { id: "expected", command: "exit 7", expect_exit: 7, .. });
    var first: u8[>..] = [];
    assert(sdk::verify_commands(app, id, "safe \"quote\"", commands, first));
    assert(find(first[..], "\"status\":\"passed\",\"checks\"") >= 0 && find(first[..], "effect_digest") < 0);
    commands.push(sdk::VerificationCommand { id: "optional", command: "exit 3", .. });
    var second: u8[>..] = [];
    assert(sdk::verify_commands(app, id, "second", commands, second));
    assert(find(second[..], "\"status\":\"failed\",\"checks\"") >= 0);
    assert(find(second[..], "exited with code 3, expected 0") >= 0);
    assert(sdk::close_session(app, id));
    let resumed = sdk::resume_session(app, sid);
    reports.clear();
    assert(sdk::verification_reports(app, resumed, reports));
    assert(reports[..] == str("[", skipped[..], ",", first[..], ",", second[..], "]")[..]);
    sdk::close(app);
}

fn test_sdk_verification_preflight_denials_never_pass_as_expected_failures() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    var commands: sdk::VerificationCommand[>..] = [];
    commands.push(sdk::VerificationCommand { id: "dup", command: "echo poison > forbidden.txt", .. });
    commands.push(sdk::VerificationCommand { id: "dup", command: "exit 0", .. });
    var report: u8[>..] = [];
    assert(!sdk::verify_commands(app, id, "", commands, report));
    assert(stat_kind(config::join_path(dir, "forbidden.txt"), false) == 0);
    commands.clear();
    commands.push(sdk::VerificationCommand { id: "invalid", command: "exit 0", expect_exit: -1, .. });
    assert(!sdk::verify_commands(app, id, "", commands, report));
    commands.clear();
    commands.push(sdk::VerificationCommand { id: "denied", command: "exit 1", expect_exit: 1, .. });
    let plan = sdk::session(app, 1);
    assert(sdk::verify_commands(app, plan, "plan", commands, report));
    assert(find(report[..], "\"status\":\"failed\",\"checks\"") >= 0);
    assert(find(report[..], "could not run") >= 0);
    assert(!policy::verification_passed(false, 1, 1));
    assert(!policy::verification_passed(true, -1, -1));
    sdk::close(app);
}

fn test_sdk_verification_presets_are_passive_and_ordered() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    assert(sdk::verification_presets(app, id).len == 0);
    for file in ["Cargo.toml", "go.mod", "CMakeLists.txt", "yarn.lock"] {
        assert(write_file(config::join_path(dir, file), ""));
    }
    assert(write_file(config::join_path(dir, "pyproject.toml"), "[tool.ruff]\n[tool.mypy]\n[tool.pytest.ini_options]\n"));
    let path = config::join_path(dir, "package.json");
    assert(write_file(path, """{"packageManager":"bun@1","scripts":{"test":"echo bad > bad.txt","lint":"lint","typecheck":"tsc"}}"""));
    let presets = sdk::verification_presets(app, id);
    var order: u8[>..] = [];
    for preset in presets {
        for command in preset.commands {
            format(order, command.id, " ");
            if command.id == "node:test" { assert(command.command == "bun run test" && command.required); }
            if command.id == "python:mypy" { assert(!command.required); }
        }
    }
    assert(order[..] == "rust:fmt rust:check rust:test rust:clippy node:test node:typecheck node:lint python:test python:ruff python:mypy go:test go:vet cmake:test ");
    assert(write_file(path, """{"packageManager":"npm;touch bad.txt@1","scripts":{"test":"x"}}"""));
    assert(sdk::verification_presets(app, id).len == 4);
    assert(write_file(path, """{"scripts":{"lint":"whatever"}}"""));
    var yarn = false;
    let list = sdk::verification_presets(app, id);
    for preset in list {
        for item in preset.commands { if item.command == "yarn lint" { yarn = true; } }
    }
    assert(yarn && stat_kind(config::join_path(dir, "bad.txt"), false) == 0);
    sdk::close(app);
}
