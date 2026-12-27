namespace tui;
import std;
import os;
import path;
import json;
import text.unicode;
import aster_core.provider_file;
import aster_core.config;
import aster_core.store_files;
import aster_json;
import .exchange;
import .terminal;
import aster_acp_client;

fn report_startup(client: const acpclient::Client&, workspace: const u8[:], version: const u8[:]) {
    if client.timed_out {
        let ms = (clock_ns() - client.connect_start) / 1000000;
        let tenths = (ms + 50) / 100;
        let step = if client.kind == .Initialize { "acp_initialize" } else if client.kind == .Load { "session_load" } else { "session_new" };
        write_stderr(str("Couldn't start Aster: startup timed out after ", (ms + 500) / 1000, "s.\n\n",
            "  The longest step was waiting for the agent to respond. Start Aster again.\n",
            "  On a slow machine or network filesystem, a larger startup budget can help.\n",
            "  Set it with the command below.\n\n  Mode:    local agent\n  Version: ", version,
            "\n  Steps:   ", step, "=", tenths / 10, ".", tenths % 10, "s+\n  Try:     ASTER_CONNECT_TIMEOUT_SECS=60 aster\n"));
        return;
    }
    // An external agent can supply arbitrary text. Reproduce the configuration
    // diagnostic only from the trusted, bounded host ACL on this machine.
    if client.kind == .Initialize && client.error_code == -32603 {
        var cat = config::Catalog { .. };
        let file = host_acl(workspace);
        if file.len > 0 && config::load_file(cat, file, true) && cat.models.len == 0 &&
           !cat.configured_only && cat.preferred.len > 0 && config::clean(cat.preferred) {
            let reason = str("Cannot load trusted ACL configuration. Default model ", cat.preferred[..],
                " is not declared. Check ~/.aster/config.acl or ASTER_CONFIG.");
            write_stderr(str("Error: ", reason[..], ": ", reason[..], "\n"));
            return;
        }
    }
    acpclient::startup_error(client, "Aster: ");
}

fn host_acl(workspace: const u8[:]) -> u8[>..] {
    let file = provider_file::configured_path("");
    if file.len == 0 || !config::clean(file) { return []; }
    if path::is_abs(file) { return str(file[..]); }
    return config::join_path(workspace, file);
}

fn valid_acl(data: const u8[:]) -> bool {
    if data.len == 0 || data.len > 1048576 || !unicode::valid_utf8(data) || contains(data, 0) { return false; }
    var parsed = provider_file::Document { .. };
    var cat = config::Catalog { .. };
    if !provider_file::scan(data, parsed) || !config::parse(data, cat, true) { return false; }
    for provider in cat.providers {
        if provider.invalid || !provider_file::public_url(provider.url) { return false; }
    }
    for model in cat.models {
        if model.invalid || !provider_file::public_url(model.url) { return false; }
    }
    return cat.providers.len > 0 && (cat.preferred.len == 0 || config::lookup(cat, cat.preferred) >= 0);
}

fn configuration_text(active: const u8[:], models: const u8[:]) -> u8[>..] {
    var text = str("Current model  ", active, "\n\n");
    text.append("Press e to edit providers, models and the default in your private ACL.\n");
    text.append("The editor will see the file including any API keys. Use only a trusted editor.\n");
    text.append("Save and close the editor. Open /new to load validated changes.\n\nSession models\n");
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let rows, err = json::parse(models, nodes, strings);
    guard rows else { return text; }
    if err.len != 0 || !value::is_array(rows) { return text; }
    json::each(rows) { row =>
        let id = value::text(row, "modelId");
        if id.len > 0 && config::clean(id) {
            if text.len + id.len > 65536 { text.append("More models omitted."); return str(text[..]); }
            format(text, "  ", id, "\n");
        }
    }
    return text;
}

// The ACL never enters the prompt editor, history, subprocess arguments or
// screen buffers. Commit only after verifying the editor's result and revision.
fn edit_configuration(workspace: const u8[:], program: const u8[:]) -> const u8[:] {
    let file = host_acl(workspace);
    var source: u8[>..] = [];
    if file.len == 0 || !store::read_bounded(file, 1048576, source) { return "Cannot read private model configuration"; }
    var updated: u8[>..] = [];
    let error = private_editor(program, "config.acl", source, updated);
    if error.len > 0 { return error; }
    if updated[..] == source[..] { return "Configuration unchanged."; }
    if !valid_acl(updated) { return "Invalid provider or model configuration. File unchanged."; }
    if !provider_file::replace_host_file(file, source, updated) { return "Configuration changed or locked. Edits not saved."; }
    return "Configuration saved. Use /new to load changes.";
}

fn model_token(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 256 || !ascii::is_alnum(name[0]) { return false; }
    for c in name { if !ascii::is_alnum(c) && !contains("-._:", c) { return false; } }
    return true;
}

// Accept model identifiers only. Never copy credentials, permissions, hooks,
// command lines or a custom endpoint to which an existing key could be sent.
fn claude_models(raw: const u8[:]) -> u8[>..] {
    if raw.len > 1048576 || !unicode::valid_utf8(raw) { return []; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, strings);
    if err.len > 0 || !value::is_object(doc) { return []; }
    let variables = json::member(doc, "env");
    if variables && !value::is_object(variables) { return []; }
    let endpoint = value::text(variables, "ANTHROPIC_BASE_URL");
    if json::member(variables, "ANTHROPIC_BASE_URL") && endpoint != "https://api.anthropic.com" &&
       endpoint != "https://api.anthropic.com/" { return []; }
    var names = str("\n");
    for key in ["model", "ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL",
                "ANTHROPIC_DEFAULT_HAIKU_MODEL"] {
        let object = if key == "model" { doc } else { variables };
        if !json::member(object, key) { continue; }
        let name = value::text(object, key);
        if !model_token(name) { return []; }
        if name == "sonnet" || name == "opus" || name == "haiku" || name == "opusplan" { continue; }
        if find(names, str("\n", name, "\n")) < 0 { format(names, name, "\n"); }
    }
    if names.len == 1 { return []; }
    return names;
}

fn import_preview(work: const u8[:], revision: u8[>..]&, addition: u8[>..]&) -> u8[>..] {
    revision.clear();
    addition.clear();
    let home = config::home();
    let folder = config::join_path(home, ".claude");
    var raw: u8[>..] = [];
    if home.len == 0 || !path::is_abs(home) || stat_kind(folder, false) != 2 ||
       !store::read_bounded(config::join_path(folder, "settings.json"), 1048576, raw) {
        return str("No readable Claude settings in ~/.claude/settings.json.");
    }
    let names = claude_models(raw);
    if names.len == 0 { return str("No compatible Claude model IDs. Custom endpoints are not imported."); }
    var source: u8[>..] = [];
    var cat = config::Catalog { .. };
    if !store::read_bounded(host_acl(work), 1048576, source) || !config::parse(source, cat, true) {
        return str("Cannot inspect the private model configuration.");
    }
    if config::provider_number(cat, "claude") >= 0 { return str("Provider claude already exists. Use /config to edit it."); }
    var preview = str("Proposed provider  claude  (https://api.anthropic.com)\n");
    var change = str("\nproviders \"claude\" {\n  protocol = \"anthropic\"\n  base_url = \"https://api.anthropic.com\"\n",
                     "  api_key = env(\"ANTHROPIC_API_KEY\")\n");
    for name in split(names, '\n') {
        if name.len > 0 {
            format(preview, "  claude/", name, "\n");
            format(change, "  models \"", name, "\" {}\n");
        }
    }
    change.append("}\n");
    revision.append(provider_file::digest(source)[..]);
    addition.append(change[..]);
    preview.append("\nUses ANTHROPIC_API_KEY from your environment. Credentials, permissions and hooks stay unchanged.\n");
    preview.append("Press y to add these models. Esc cancels.");
    return preview;
}

fn confirm_import(work: const u8[:], revision: const u8[:], addition: const u8[:]) -> const u8[:] {
    let file = host_acl(work);
    var source: u8[>..] = [];
    if revision.len == 0 || addition.len == 0 || !store::read_bounded(file, 1048576, source) ||
       provider_file::digest(source)[..] != revision { return "Configuration changed. Nothing imported."; }
    let updated = str(source[..], addition);
    if !valid_acl(updated) || !provider_file::replace_host_file(file, source, updated) {
        return "Cannot save Claude models. Nothing imported.";
    }
    return "Claude models imported. Use /new to load changes.";
}

fn private_editor(program: const u8[:], leaf: const u8[:], source: const u8[:], updated: u8[>..]&) -> const u8[:] {
    var dir: u8[>..] = [];
    if !os::create_temp_dir("aster-config-", dir) { return "Cannot create private editor directory"; }
    defer os::remove_dir_all(dir);
    let scratch = config::join_path(dir, leaf);
    if !chmod(dir, 448) || !store::write_private(scratch, source) { return "Cannot prepare private editor file"; }
    let argv = program_arguments(program, scratch);
    if argv.len == 0 { return "Invalid editor command"; }
    let status = foreground_exit(argv);
    if status < 0 { return "Cannot start editor"; }
    if status != 0 { return "Editor failed. Configuration unchanged."; }
    if !store::read_bounded(scratch, 1048576, updated) { return "Cannot load edited file"; }
    return "";
}
