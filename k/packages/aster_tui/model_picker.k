namespace tui;
import std;
import text.unicode;
import json;
import ktui;
import aster_json;
import aster_acp_client;
import aster_core.capability;
import .welcome;
import .editor;

struct PickerRow {
    start: i64,
    label: i64,
    description: i64,
    end: i64,
    levels: bool,
}

root struct PickerMenu {
    rows: PickerRow[>..] = [],
    data: u8[>..] = [],
    tabs: u8[>..] = [],
    provider: u8[>..] = [],
    model: u8[>..] = [],
    commands: bool = false,
    effort: bool = false,
    exact: bool = false,
}

struct PickerState {
    y: i64 = -1,
    first: i64 = 0,
    count: i64 = 0,
    tab: i64 = -1,
    row: i64 = 0,
    dismissed: bool = false,
}

// The catalog advertises ACP names. Keep the user's spelling in the transcript
// and translate aliases only on the wire. A listing never authorizes changes.
fn agent_request(catalog: const u8[:], name: const u8[:], arg: const u8[:]) -> u8[>..] {
    if name == "mcps" && arg.len > 0 { return str(""); }
    let command = if name == "usage" { "cost" } else if name == "mem" { "memory" }
        else if name == "mcps" { "mcp" } else { name };
    if !agent_command(catalog, command) { return str(""); }
    if arg.len == 0 { return str("/", command); }
    if command == "cost" && arg == "show" { return str("/cost"); }
    if command == "memory" {
        let action, tail, _ = split_once(arg, ' ');
        if action != "list" || arg.len > 4096 || trim(tail).len > 1024 { return str(""); }
    } else if command != "goal" && command != "mcp" && command != "tools" {
        return str("");
    }
    return str("/", command, " ", arg);
}

fn agent_command(catalog: const u8[:], name: const u8[:]) -> bool {
    // A session update can withdraw any of these commands at any time.
    if name != "history" && name != "goal" && name != "mcp" && name != "tools" && name != "cost" &&
       name != "memory" && name != "tasks" { return false; }
    return advertised(catalog, name);
}

fn advertised(catalog: const u8[:], name: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let commands, err = json::parse(catalog, nodes, decoded);
    if err.len != 0 || !value::is_array(commands) { return false; }
    guard commands else { return false; }
    json::each(commands) { command =>
        if value::text(command, "name") == name { return true; }
    }
    return false;
}

fn command(menu: PickerMenu&, filter: const u8[:], name: const u8[:], aliases: const u8[:],
           description: const u8[:], arguments: bool = false) {
    var label = str("/", name);
    var matched = starts_with(name, filter);
    var exact = filter == name;
    for alias in split(aliases, ' ') {
        if alias.len == 0 { continue; }
        matched = matched || starts_with(alias, filter);
        exact = exact || alias == filter;
        if filter.len == 0 { format(label, ", /", alias); }
    }
    if !matched { return; }
    if exact { menu.exact = true; }
    row(menu, name, label, description, "", arguments);
}

fn command_choices(menu: PickerMenu&, catalog: const u8[:], filter: const u8[:]) {
    menu.commands = true;
    command(menu, filter, "help", "", "Browse commands and keyboard shortcuts");
    command(menu, filter, "new", "clear", "Start a new session");
    command(menu, filter, "resume", "", "Resume a previous session");
    command(menu, filter, "session-info", "", "Show session info");
    command(menu, filter, "doctor", "terminal-setup terminal-check terminal-info", "Check terminal and clipboard support");
    command(menu, filter, "model", "m", "Switch the active model", true);
    command(menu, filter, "effort", "", "Set reasoning effort for the current model", true);
    command(menu, filter, "plan", "", "Enter plan mode");
    command(menu, filter, "find", "", "Search the conversation scrollback");
    command(menu, filter, "auto", "", "Toggle auto mode");
    command(menu, filter, "yolo", "", "Toggle YOLO mode");
    command(menu, filter, "minimal", "", "Switch to minimal mode");
    command(menu, filter, "fullscreen", "full", "Switch to fullscreen");
    command(menu, filter, "quit", "exit", "Quit Aster");
    command(menu, filter, "history", "", if agent_command(catalog, "history") { "Show conversation stats" } else { "Search and restore a prompt" });
    command(menu, filter, "jump", "", "Jump to a user turn");
    command(menu, filter, "settings", "preferences prefs", "Change session settings");
    command(menu, filter, "theme", "t", "Choose a terminal palette");
    command(menu, filter, "announcements", "", "Control welcome notices");
    command(menu, filter, "vim-mode", "", "Toggle Vim scrollback keys");
    command(menu, filter, "copy", "", "Copy a recent reply");
    command(menu, filter, "export", "", "Export the chat as Markdown");
    command(menu, filter, "transcript", "log", "View this chat in a pager");
    command(menu, filter, "edit-prompt", "", "Draft a message in your editor");
    if agent_command(catalog, "goal") { command(menu, filter, "goal", "", "Set a goal or check /goal status"); }
    if agent_command(catalog, "tools") { command(menu, filter, "tools", "", "List available tools"); }
    if agent_command(catalog, "mcp") { command(menu, filter, "mcps", "mcp", "List connected MCP servers"); }
    if agent_command(catalog, "cost") { command(menu, filter, "usage", "cost", "Show session usage"); }
    if advertised(catalog, "imagine") { command(menu, filter, "imagine", "", "Generate an image with image_gen", true); }
    if advertised(catalog, "imagine-video") { command(menu, filter, "imagine-video", "", "Generate a video with image_to_video", true); }
    if advertised(catalog, "workflow") { command(menu, filter, "workflow", "", "Launch or manage a workflow"); }
    if advertised(catalog, "loop") { command(menu, filter, "loop", "", "Schedule a prompt or list session loops"); }
    if agent_command(catalog, "tasks") { command(menu, filter, "tasks", "", "List background tasks"); }
    if agent_command(catalog, "memory") { command(menu, filter, "memory", "mem", "List memories (list [query])"); }
    if agent_command(catalog, "memory") { command(menu, filter, "remember", "", "Save a workspace note", true); }
    if advertised(catalog, "flush") { command(menu, filter, "flush", "", "Check pending memory writes"); }
    if advertised(catalog, "dream") { command(menu, filter, "dream", "", "Check pending consolidation"); }
    command(menu, filter, "dashboard", "sessions agents-dashboard", "Browse local sessions");
    command(menu, filter, "fork", "", "Branch after the last completed turn");
    command(menu, filter, "rewind", "undo", "Branch at a previous turn");
    command(menu, filter, "recover", "", "Draft a review in a fresh session");
    command(menu, filter, "config-agents", "agents", "Manage agent definitions and the default role");
    command(menu, filter, "personas", "", "Manage task personas");
    command(menu, filter, "init", "", "Preview a project AGENTS.md");
    command(menu, filter, "voice", "", "Toggle dictation with Ctrl+Space or F8");
    command(menu, filter, "share", "", "Review and share this conversation");
    command(menu, filter, "login", "", "Sign in or switch accounts");
    command(menu, filter, "logout", "", "Sign out and return to the sign-in screen");
    command(menu, filter, "privacy", "", "Manage coding data retention and training");
    command(menu, filter, "feedback", "", "Write feedback or review saved drafts");
    command(menu, filter, "config", "", "Configure providers and models");
    command(menu, filter, "import-claude", "", "Preview Claude model settings");
    command(menu, filter, "skills", "", "Inspect installed and disabled skills");
    command(menu, filter, "workflows", "", "Browse project and user workflows");
    command(menu, filter, "plugins", "plugin", "View managed packages and capabilities");
    command(menu, filter, "marketplace", "", "Browse configured plugin sources");
    command(menu, filter, "hooks", "", "Inspect session hooks");
    command(menu, filter, "expand", "", "Reprint collapsed output in minimal mode");
    command(menu, filter, "rename", "title", "Set a session title or --auto", true);
    command(menu, filter, "cd", "", "Choose the directory for /new", true);
    command(menu, filter, "btw", "", "Ask a separate question", true);
    command(menu, filter, "recap", "summarize", "Summarize recent conversation");
    if advertised(catalog, "compact") { command(menu, filter, "compact", "", "Compact context. Use --snapshot to stay local"); }
    command(menu, filter, "reconcile", "", "Confirm reviewed workspace changes");
    command(menu, filter, "delete", "", "Confirm deletion of this session");
    command(menu, filter, "queue", "", "List queued prompts");
    command(menu, filter, "multiline", "ml", "Swap Enter and Shift+Enter");
    command(menu, filter, "compact-mode", "", "Toggle compact spacing");
    command(menu, filter, "timestamps", "", "Toggle message timestamps on/off");
    command(menu, filter, "timeline", "", "Toggle the timeline sidebar");
    command(menu, filter, "toggle-mouse-reporting", "", "Toggle mouse capture");
    command(menu, filter, "scroll-debug", "", "Show scroll position");
    command(menu, filter, "debug", "", "Toggle debug overlays");
    command(menu, filter, "tutorial", "tour onboarding", "Get started");
    command(menu, filter, "docs", "howto guides", "Read how-to guides");
    command(menu, filter, "release-notes", "changelog", "See changes in this build");
    command(menu, filter, "home", "welcome", "Return to the welcome screen");
    command(menu, filter, "context", "", "Inspect the context window");
    command(menu, filter, "view-plan", "show-plan plan-view", "Review plan steps");
}

fn picker_choices(menu: PickerMenu&, client: const acpclient::Client&, text: const u8[:], tab: i64) {
    if !contains(text, ' ') { command_choices(menu, client.available_commands, text[1..]); }
    else if starts_with(text, "/workflow ") { workflow_choices(menu, client, text[10..]); }
    else { model_choices(menu, client, text, tab); }
}

fn picker_input(text: const u8[:]) -> bool {
    if text.len == 0 || text[0] != '/' || contains(text, '\n') { return false; }
    if !contains(text, ' ') { return !contains(text[1..], '/'); }
    return starts_with(text, "/workflow ") || starts_with(text, "/model ") || starts_with(text, "/m ") || starts_with(text, "/effort ");
}

fn provider_id(model: const u8[:]) -> const u8[:] {
    let slash = find(model, "/");
    return if slash > 0 { model[..slash] } else { "" };
}

fn row(menu: PickerMenu&, id: const u8[:], label: const u8[:], description: const u8[:],
       filter: const u8[:], levels: bool) {
    if id.len == 0 || !acpclient::display_id(id) { return; }
    let name = if label.len > 0 && acpclient::display_id(label) { label } else { id };
    if filter.len > 0 {
        var searchable = str(id, " ", name);
        to_lower(searchable[..]);
        if find(searchable, filter) < 0 { return; }
    }
    let start = menu.data.len;
    menu.data.append(id);
    let title = menu.data.len;
    menu.data.append(name);
    let detail = menu.data.len;
    if acpclient::display_id(description) { menu.data.append(description); }
    menu.rows.push(PickerRow { start: start, label: title, description: detail, end: menu.data.len, levels: levels });
}

fn model_choices(menu: PickerMenu&, client: const acpclient::Client&, text: const u8[:], tab: i64) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let models, err = json::parse(client.catalog, nodes, decoded);
    guard models else { return; }
    if err.len > 0 || !value::is_array(models) { return; }
    let args = text[find(text, " ") + 1..];
    let separator = find(args, " ");
    menu.effort = starts_with(text, "/effort ") || separator >= 0;
    let selected = if starts_with(text, "/effort ") { client.current_model[..] }
        else if separator >= 0 { args[..separator] } else { "" };
    menu.model.append(selected);
    let query = if separator >= 0 { trim(args[separator + 1..]) } else { trim(args) };
    var filter = str(query);
    to_lower(filter[..]);
    if !menu.effort {
        json::each(models) { item =>
            let id = value::text(item, "modelId");
            let provider = provider_id(id);
            if provider.len > 0 && acpclient::display_id(id) {
                var seen = false;
                for name in split(menu.tabs[..], '\n') { if name == provider { seen = true; break; } }
                if !seen {
                    if menu.tabs.len > 0 { menu.tabs.push('\n'); }
                    menu.tabs.append(provider);
                }
            }
            if id == query { menu.exact = true; }
        }
        if tab < 0 { menu.provider.append(provider_id(client.current_model)); }
        else {
            var index = 0;
            for name in split(menu.tabs[..], '\n') {
                if index == tab { menu.provider.append(name); break; }
                index++;
            }
        }
    }
    json::each(models) { item =>
        let id = value::text(item, "modelId");
        let meta = json::member(item, "_meta");
        if menu.effort && id == selected {
            let default_level = value::text(meta, "defaultReasoningEffort");
            let label = if config::effort_budget(default_level) > 0 { str("Default (", default_level, ")") } else { str("Default") };
            row(menu, "default", label, "Use the model default", filter, false);
            menu.exact = query == "default";
            let levels = json::member(meta, "reasoningEfforts");
            if levels && value::is_array(levels) {
                json::each(levels) { level =>
                    let key = value::text(level, "value");
                    if config::effort_budget(key) > 0 {
                        row(menu, key, value::text(level, "label"), value::text(level, "description"), filter, false);
                        if key == query { menu.exact = true; }
                    }
                }
            }
            return;
        }
        if !menu.effort && (menu.provider.len == 0 || provider_id(id) == menu.provider[..]) {
            row(menu, id, value::text(item, "name"), value::text(item, "description"), filter,
                value::flag(meta, "supportsReasoningEffort"));
        }
    }
}

fn render_picker(frame: ktui::Frame&, menu: const PickerMenu&, state: PickerState&) {
    let area = frame.area();
    let width = area.width as i64;
    let height = area.height as i64;
    if width < 14 || height < 9 { return; }
    let visible = min(10, min(height - 8, max(1, menu.rows.len)));
    let top = area.y + height - 7 - visible;
    var tabs: u8[>..] = [];
    if menu.commands { tabs.append("Commands"); }
    else if menu.effort { tabs.append("Reasoning effort"); }
    else {
        for provider in split(menu.tabs[..], '\n') {
            if provider == menu.provider[..] { format(tabs, " [", provider, "] "); }
            else { format(tabs, "  ", provider, "  "); }
        }
    }
    frame.render_widget(ktui::Clear { }, ktui::rect(0, top - 1, width, visible + 2));
    frame.buffer.set_style(ktui::rect(0, top - 1, width, visible + 2), ktui::style().bg(base_color()));
    frame.buffer.set_stringn(2, top - 1, tabs, width - 4, gray(235).bold());
    let active = min(state.row, menu.rows.len - 1);
    let first = max(0, active - visible + 1);
    state.y = top;
    state.first = first;
    state.count = min(visible, menu.rows.len);
    if menu.rows.len == 0 {
        frame.buffer.set_stringn(3, top, if menu.effort { "No matching effort" } else { "No matching models" }, width - 5, gray(150));
    }
    var col = 0;
    for i in min(visible, menu.rows.len) {
        let item = menu.rows[first + i];
        col = max(col, ktui::string_width(menu.data[item.label..item.description]));
    }
    col = min(col + 6, width * 2 / 3);
    for i in min(visible, menu.rows.len) {
        let item = menu.rows[first + i];
        let highlighted = first + i == active;
        let style = if highlighted { gray(245).bold() } else { gray(180) };
        if highlighted { frame.buffer.set_string(2, top + i, "›", style); }
        frame.buffer.set_stringn(4, top + i, menu.data[item.label..item.description], col - 5, style);
        frame.buffer.set_stringn(col, top + i, menu.data[item.description..item.end], width - col - 1, gray(145));
    }
    let hint = if menu.commands { "↑↓ select    Tab complete    Esc close" }
        else if menu.effort { "↑↓ select    Enter confirm    Esc close" }
        else { "← → provider    ↑↓ select    Enter confirm    Esc close" };
    frame.buffer.set_stringn(2, top + visible, hint, width - 4, gray(130));
}

fn picker_key(state: PickerState&, client: const acpclient::Client&, draft: Editor&, key: ktui::KeyEvent) -> bool {
    let code = key.code;
    let plain = key.modifiers == 0;
    let select = plain && (code == ktui::KeyCode.Enter || code == ktui::KeyCode.Tab);
    let horizontal = plain && (code == ktui::KeyCode.Left || code == ktui::KeyCode.Right);
    let vertical = plain && (code == ktui::KeyCode.Up || code == ktui::KeyCode.Down);
    if !picker_input(draft.text) { state = PickerState { .. }; return false; }
    if !select && !vertical && !horizontal && code != ktui::KeyCode.Esc {
        state.dismissed = false;
        state.row = 0;
        return false;
    }
    if state.dismissed { return false; }
    if code == ktui::KeyCode.Esc {
        if !contains(draft.text, ' ') {
            draft.text.clear();
            draft.cursor = 0;
            state = PickerState { .. };
        } else { state.dismissed = true; }
        return true;
    }
    var menu = PickerMenu { .. };
    picker_choices(menu, client, draft.text, state.tab);
    if horizontal {
        if menu.effort || menu.tabs.len == 0 { return false; }
        var current = 0;
        var count = 0;
        for name in split(menu.tabs[..], '\n') {
            if name == menu.provider[..] { current = count; }
            count++;
        }
        state.tab = (current + count + (if code == ktui::KeyCode.Right { 1 } else { -1 })) % count;
        state.row = 0;
        return true;
    }
    let count = menu.rows.len;
    if count == 0 { return vertical; }
    if vertical {
        state.row = (state.row + count + (if code == ktui::KeyCode.Down { 1 } else { -1 })) % count;
        return true;
    }
    if key.kind != ktui::KeyEventKind.Press { return true; }
    if state.row == 0 && code == ktui::KeyCode.Enter {
        if !menu.commands && menu.exact { return false; }
        if menu.commands && draft.text[..] != "/model" && draft.text[..] != "/m" && draft.text[..] != "/effort" {
            return false;
        }
    }
    let choice = menu.rows[min(count - 1, state.row)];
    let id = menu.data[choice.start..choice.label];
    var command = str("/model ");
    if menu.commands { command = str("/"); }
    else if starts_with(draft.text, "/effort ") { command = str("/effort "); }
    else if menu.effort { format(command, menu.model[..], " "); }
    command.append(id);
    if choice.levels { command.push(' '); }
    draft.text.clear();
    draft.cursor = 0;
    edit_insert(draft, command);
    state = PickerState { dismissed: !choice.levels, .. };
    return true;
}

fn workflow_choices(menu: PickerMenu&, client: const acpclient::Client&, args: const u8[:]) {
    menu.commands = true;
    if !client.paired || !client.aster || !advertised(client.available_commands, "workflow") { return; }
    let verb, tail, spaced = split_once(args, ' ');
    if !spaced {
        for action in ["runs", "pause", "resume", "stop", "save"] {
            if starts_with(action, verb) {
                row(menu, str("workflow ", action), action, "Manage workflow runs", "", action != "runs");
            }
        }
        for name in split(client.workflow_names[..], '\n') {
            if name.len > 0 && starts_with(name, verb) {
                row(menu, str("workflow ", name), name, "Saved workflow", "", true);
            }
        }
    } else if verb == "pause" || verb == "resume" || verb == "stop" || verb == "save" {
        for item in client.workflow_rows {
            if (verb != "save" || item.can_save) && starts_with(item.handle[..], tail) {
                row(menu, str("workflow ", verb, " ", item.handle[..]), item.handle,
                    unicode::truncate_utf8(item.summary, 96), "", false);
            }
        }
    } else if acpclient::workflow_id(verb) && (tail.len == 0 || starts_with(tail, "-")) {
        for flag in ["--agent-budget", "--effort"] {
            if starts_with(flag, tail) {
                row(menu, str("workflow ", verb, " ", flag), flag,
                    if flag == "--effort" { "Reasoning effort" } else { "Maximum agent calls" }, "", true);
            }
        }
    }
}
