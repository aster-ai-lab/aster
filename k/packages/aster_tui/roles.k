namespace tui;
import std;
import os;
import path;
import aster_os;
import aster_core.definitions;
import aster_core.worker_profiles;
import aster_core.config_paths;
import aster_core.provider_file;
import aster_core.store_files;
import .configuration;
import .exchange;

enum DefinitionAction { List, Create, Edit, Delete, Use, Default }

struct DefinitionChoice {
    action: DefinitionAction = .List,
    persona: bool = false,
    project: bool = false,
    name: u8[..64] = "",
    revision: u8[..64] = "",
    instructions: u8[..4096] = "",
}

fn role_spec() -> workers::Spec {
    return workers::Spec { name: "", description: "", .. };
}

fn default_agent() -> DefinitionChoice {
    let root = store::product_home();
    var data: u8[>..] = [];
    var external: u8[>..] = [];
    if !env("ASTER_ACP_AGENT_BIN", external) && path::is_abs(root) && stat_kind(root, false) == 2 &&
       store::read_bounded(config::join_path(root, "default-agent"), 65, data) {
        let name = trim(data[..]);
        var raw: u8[>..] = [];
        var spec = role_spec();
        if definitions::read(root, name, false, raw) && definitions::parse(raw, name, false, spec) {
            return DefinitionChoice { name: spec.name, instructions: spec.prompt, .. };
        }
    }
    return DefinitionChoice { name: "general", .. };
}

fn role_directory(work: const u8[:], project: bool) -> u8[>..] {
    if project { return config::join_path(work, ".aster"); }
    return store::product_home();
}

fn role_list(work: const u8[:], active: const u8[:], persona: bool) -> u8[>..] {
    var out: u8[>..] = [];
    let verb = if persona { "/personas" } else { "/agents" };
    if !persona {
        let initial = default_agent();
        format(out, "Active  ", active, "\nDefault  ", initial.name[..],
            "\n/agents use <name>   /agents default <name>\nUse general to restore the built-in role.\n");
    } else {
        out.append("User personas are read-only task roles. They do not change the main agent.\n");
    }
    format(out, verb, " create <name>   ", verb, " edit <name>   ", verb, " delete <name>\n");
    out.append("Changes target user files. Project files are listed separately.\n\n");
    if !persona { out.append("general  built-in  Default coding agent\n"); }
    var count = 0;
    for i in 2 {
        let root = role_directory(work, i == 1);
        var items: workers::Spec[>..] = [];
        definitions::catalog(root, persona, work, "", items);
        for item in items {
            format(out, if i == 1 { "project:" } else { "" }, item.name[..],
                if i == 1 { "  project  " } else { "  user  " }, item.description[..], "\n");
            count++;
        }
    }
    if persona && count == 0 { out.append("No custom personas."); }
    return out;
}

fn choose_definition(text: const u8[:], persona: bool, work: const u8[:], choice: DefinitionChoice&) -> u8[>..] {
    let action, arg, found = split_once(text, ' ');
    if !found { return []; }
    let project = starts_with(trim(arg), "project:");
    let name = if project { trim(arg)[8..] } else { trim(arg) };
    let use = !persona && action == "use";
    let preferred = !persona && action == "default";
    let builtin = !project && name == "general" && (use || preferred);
    if (!builtin && !definitions::name_ok(name)) || (project && !use) { return []; }
    choice.persona = persona;
    choice.project = project;
    choice.name.append(name);
    let root = role_directory(work, project);
    if !path::is_abs(root) { return []; }
    if action == "create" || action == "edit" {
        choice.action = if action == "create" { DefinitionAction.Create } else { DefinitionAction.Edit };
        return str("editor");
    }
    if !use && !preferred && action != "delete" { return []; }
    if !builtin {
        var raw: u8[>..] = [];
        var spec = role_spec();
        if !definitions::read(root, name, persona, raw) || !definitions::parse(raw, name, persona, spec) { return []; }
        choice.revision.append(provider_file::digest(raw)[..]);
        choice.instructions = spec.prompt;
    }
    if use || preferred {
        choice.action = if use { DefinitionAction.Use } else { DefinitionAction.Default };
        return str(if use { "Switch this session to " } else { "Set the default agent to " },
            if project { "project:" } else { "" }, name, "?\n\n",
            if builtin { "Built-in coding role" } else { choice.instructions[..] });
    }
    choice.action = .Delete;
    return str("Delete user ", if persona { "persona " } else { "agent " }, name, "?");
}

fn definition_current(work: const u8[:], choice: const DefinitionChoice&) -> bool {
    if !choice.persona && choice.name[..] == "general" { return choice.action == .Use || choice.action == .Default; }
    var raw: u8[>..] = [];
    return definitions::read(role_directory(work, choice.project), choice.name, choice.persona, raw) &&
        provider_file::digest(raw)[..] == choice.revision;
}

fn persist_definition(work: const u8[:], choice: const DefinitionChoice&) -> const u8[:] {
    if choice.project || !definition_current(work, choice) { return "Definition changed. Nothing saved."; }
    let root = store::product_home();
    if !path::is_abs(root) || !store::private_dir(root) { return "Private definition folder unavailable"; }
    if choice.action == .Delete {
        let dir = definitions::folder(root, choice.persona);
        let file = config::join_path(dir, definitions::filename(choice.name, choice.persona));
        if !delete_file(file) { return "Cannot delete this definition"; }
        return "Definition deleted.";
    }
    if choice.action != .Default { return "Invalid action"; }
    let file = config::join_path(root, "default-agent");
    let next = str(choice.name[..], "\n");
    var old: u8[>..] = [];
    let ok = if stat_kind(file, false) == 0 { publish_new(file, next) }
        else { store::read_bounded(file, 65, old) && provider_file::replace_host_file(file, old, next) };
    if !ok { return "Cannot save default agent"; }
    return "Default agent saved. Use /new to start with it.";
}

fn edit_definition(choice: const DefinitionChoice&, program: const u8[:]) -> const u8[:] {
    if choice.project || !definitions::name_ok(choice.name) ||
       (choice.action != .Create && choice.action != .Edit) { return "Invalid definition selection"; }
    let root = store::product_home();
    let folder = definitions::folder(root, choice.persona);
    if !path::is_abs(root) || !store::private_dir(root) || !store::private_dir(folder) {
        return "Cannot prepare the user definitions directory";
    }
    let leaf = definitions::filename(choice.name, choice.persona);
    let file = config::join_path(folder, leaf);
    var source: u8[>..] = [];
    if choice.action == .Create {
        if stat_kind(file, false) != 0 { return "Definition already exists"; }
        if choice.persona { source.append("description = \"\"\ninstructions = \"\"\n"); }
        else { format(source, "---\nname: ", choice.name[..], "\ndescription: Describe this agent\n---\n"); }
    } else if !definitions::read(root, choice.name, choice.persona, source) { return "Cannot read the selected definition"; }
    var updated: u8[>..] = [];
    let error = private_editor(program, leaf, source, updated);
    if error.len != 0 { return error; }
    if source[..] == updated[..] { return "Definition unchanged."; }
    var spec = role_spec();
    if !definitions::parse(updated, choice.name, choice.persona, spec) { return "Invalid definition. Nothing saved."; }
    let saved = if choice.action == .Create { publish_new(file, updated) }
        else { provider_file::replace_host_file(file, source, updated) };
    if !saved { return "Definition changed or locked. Nothing saved."; }
    return "Definition saved.";
}
