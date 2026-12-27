namespace tui;
import std;
import os;
import term;
import ktui;
import json;
import text.unicode;
import aster_json;
import aster_acp_client;
import aster_acp_client.history;
import aster_core.memory_record;
import aster_core.recurring;
import aster_cli.persistence;
import aster_cli.doctor;
import .editor;
import .input;
import .terminal;
import .welcome;
import .turn;
import .overlay;
import .model_picker;
import .file_picker;
import aster_core.ignore;
import aster_core.capability;
import aster_cli.permission_mode;
import aster_cli.preferences;
import .panels;
import .search;
import .appearance;
import .exchange;
import .dashboard;
import .maintenance;
import .configuration;
import .project;
import .roles;
import .feedback_form;
import .privacy_panel;
import .login_panel;
import aster_cli.dictation;
import aster_http;
import .voice_panel;
import aster_cli.local_commands;
import aster_cli.login_flow;
import aster_cli.privacy;
import aster_cli.feedback;
import aster_core.config_paths;

enum QueueMode { Composer, Selected, Editing }
enum HelpPage { Closed, Commands, Shortcuts, Doctor, Queue, Tutorial, Guides, Release, Context, Plan, Match, Settings, Theme, Announcements, Burst, Transcript, Confirm, Operation, Rewind, Providers, ImportClaude, Init, Roles, RoleConfirm, WorkflowRuns, Feedback, Privacy, Login, Share, Voice }

root struct Chat {
    transcript: Transcript = Transcript { .. },
    entries: TurnBlock[>..] = [],
    queued: u8[>..] = [],
    queue_breaks: i64[>..] = [],
    queue_index: i64 = 0,
    interjection: u8[>..] = [],
    interjection_index: i64 = 0,
    queue_paused: bool = false,
    queue_mode: QueueMode = .Composer,
    history: u8[>..] = [],
    prompts: PromptRange[>..] = [],
    committed: i64 = 0,
    collapsed: u8[>..] = [],
    expand: bool = false,
    rewinding: bool = false,
    next_draft: u8[>..] = [],
    branch_draft: u8[>..] = [],
    mode: ScreenMode = .Fullscreen,
    mouse_reporting: bool = true,
    overlay: Overlay = .Off,
    hud: Hud = Hud { .. },
    scroll: i64 = 0,
    permission: u8[>..] = [],
    request_id: u8[>..] = [],
    choice: i64 = -1,
    note: u8[..128] = "",
    stopping: bool = false,
    done: bool = false,
    new_session: bool = false,
    resume_id: u8[>..] = [],
    session_rows: SessionRow[>..] = [],
    session_labels: u8[>..] = [],
    next_workspace: u8[>..] = [],
    session_info: bool = false,
    help: HelpPage = .Closed,
    help_scroll: i64 = 0,
    doctor_report: u8[>..] = [],
    files: FileSelection = FileSelection { .. },
    picker: PickerState = PickerState { .. },
    banner: u8[>..] = [],
    banner_until: i64 = 0,
    pending_plan: u8[>..] = [],
    selection_changed: bool = false,
    model_set: bool = false,
    operation: acpclient::Operation = .None,
    completing_workflow: bool = false,
    selected_run: i64 = 0,
    save_run: bool = false,
    report: Report = Report { .. },
    dictation: voice::State = voice::State { .. },
    login: LoginPanel = LoginPanel { .. },
    require_login: bool = false,
    retention: privacy::Preference = privacy::Preference { .. },
    operation_text: u8[>..] = [],
    share_revision: u8[>..] = [],
    config_revision: u8[>..] = [],
    config_addition: u8[>..] = [],
    context_report: u8[>..] = [],
    plan: u8[>..] = [],
    guide_topic: u8[>..] = [],
    home: bool = false,
    external: ExternalProgram = .Closed,
    definition: DefinitionChoice = DefinitionChoice { .. },
    active_agent: u8[..72] = "",
    switch_agent: bool = false,
    workspace: u8[>..] = [],
    theme: Theme = .Dark,
    settings_index: i64 = 0,
    announcements: bool = false,
    vim: bool = false,
    normal: bool = false,
    vim_index: i64 = -1,
    search: Search = Search { .. },
    match_text: u8[>..] = [],
}

fn run(directory: const u8[:], model: const u8[:], effort: const u8[:],
       initial: const u8[:], build_id: const u8[:], resume: const u8[:] = "",
       continue_last: bool = false, no_alt_screen: bool = false, minimal: bool = false,
       version: const u8[:] = "", posture: const u8[:] = "default", disable_web_search: bool = false,
       fork_session: bool = false, session_id: const u8[:] = "", force_login: bool = false,
       tool_options: acpclient::ToolOptions = acpclient::ToolOptions { .. }) -> i32 {
    var terminal: u8[>..] = [];
    if env("TERM", terminal) && terminal[..] == "dumb" {
        write_stderr("Error: The interactive TUI requires a terminal with cursor controls. Use a supported terminal or run aster -p with a prompt.\n");
        return 1;
    }
    var mode = if minimal { ScreenMode.Minimal } else if no_alt_screen { ScreenMode.Inline }
        else { ScreenMode.Fullscreen };
    var current = str(directory);
    var target = str(resume);
    var previous: u8[>..] = [];
    var previous_workspace: u8[>..] = [];
    var active_agent = default_agent();
    var previous_agent = active_agent;
    var pending: u8[>..] = [];
    var failed = false;
    var first = true;
    loop {
        var client = acpclient::Client { disable_web_search: disable_web_search, tool_options: tool_options, .. };
        defer acpclient::close(client);
        let opened = acpclient::open(client, build_id, current, model, effort, true, target, first && continue_last, posture,
            active_agent.instructions, first && fork_session, if first { session_id } else { "" });
        if !opened || !projection::interactive(client, current) {
            if previous.len > 0 && !failed {
                target = str(previous[..]);
                current = str(previous_workspace[..]);
                active_agent = previous_agent;
                failed = true;
                continue;
            }
            if !opened { write_stderr(str("Aster: ", client.error[..], "\n")); }
            else { write_stderr("Aster: Cannot open local session history\n"); }
            return 1;
        }
        let location = welcome_location(current);
        var screen = ktui::Terminal { .. };
        var output = TerminalOutput { .. };
        if !terminal_open(screen, output, mode) {
            write_stderr("Aster: cannot initialize the terminal.\n");
            return 1;
        }
        defer terminal_close(screen, output);
        var chat = Chat { mode: mode, mouse_reporting: mode != .Minimal, .. };
        if first && force_login {
            chat.require_login = true;
            login_open(chat.login, false);
            chat.help = .Login;
        }
        if active_agent.project { chat.active_agent.append("project:"); }
        chat.active_agent.append(active_agent.name[..]);
        if active_agent.action == .Use { chat.note = "Active agent changed."; }
        if failed { chat.note = "Cannot open the selected session. Returned to your previous session."; }
        if !failed { chat.next_draft = str(pending[..]); }
        let ok = chat_loop(chat, client, screen, output, if first { initial } else { "" }, location, version, current);
        let closed = terminal_close(screen, output);
        if !ok || !closed {
            if client.error.len > 0 { write_stderr(str("Aster: ", client.error[..], "\n")); }
            else { write_stderr("Aster: terminal or session input/output failed.\n"); }
            return 1;
        }
        if !chat.new_session { return 0; }
        previous = str(client.session[..]);
        previous_workspace = str(current[..]);
        previous_agent = active_agent;
        active_agent = if chat.switch_agent { chat.definition } else { default_agent() };
        target = str(chat.resume_id[..]);
        pending = str(chat.next_draft[..]);
        if target.len == 0 && chat.next_workspace.len > 0 { current = str(chat.next_workspace[..]); }
        failed = false;
        mode = chat.mode;
        first = false;
    }
}

fn chat_loop(chat: Chat&, client: acpclient::Client&, screen: ktui::Terminal&, output: TerminalOutput&,
             initial: const u8[:], location: const u8[:], version: const u8[:], directory: const u8[:]) -> bool {
    defer signin::finish(chat.login.flow, .Cancelled);
    var speech = agent_http::Flow { .. };
    var voice_frame: u8[>..] = [];
    defer voice::stop(chat.dictation, speech);
    var mode = chat.mode;
    var files = FileIndex { .. };
    var walker = retrieval::Scanner { paths: [], rules: [], dirs: [], .. };
    chat.workspace.append(directory);
    var draft = Editor { .. };
    if chat.next_draft.len > 0 {
        if !edit_insert(draft, chat.next_draft) { chat.note = "Could not restore the draft"; }
        chat.next_draft.clear();
    }
    var line: u8[>..] = [];
    while client.replay.len > 0 {
        if acpclient::receive(client, line, 0) != 1 || !apply_update(chat, client, line, 1) { return false; }
    }
    if chat.history.len > 0 { chat.history.append("\n\n"); }
    var has_initial = initial.len > 0;
    var redraw = true;
    let start = clock_ns();
    var rendered = -1;
    var title: u8[..96] = "aster";
    while !chat.done {
        // Bound the amount of ACP work between input polls, including during streaming.
        for _ in 32 {
            let status = acpclient::receive(client, line, 0);
            if status < 0 { return false; }
            if status == 0 { break; }
            if chat.overlay == .Log { hud_event(chat.hud, "ACP"); }
            if !apply_update(chat, client, line, status) { return false; }
            redraw = true;
            if status == 3 || chat.done { break; }
        }
        if chat.done { break; }
        if has_initial && !chat.require_login {
            has_initial = false;
            if !submit(chat, client, initial) { return false; }
            if chat.done { break; }
        }
        if chat.selection_changed {
            chat.selection_changed = false;
            chat.model_set = true;
            if client.aster {
                let saved = preferences::save(preferences::destination(), client.current_model, client.effort);
                let recorded = projection::interactive(client, directory, true);
                if !saved || !recorded { chat.banner.append(" (couldn't save preference)"); }
            }
        }
        if !client.active && client.change_id == 0 && client.operation.id == 0 && chat.help != .Confirm && ready_followup(chat) {
            let next = str(queue_text(chat, 0));
            if !submit(chat, client, next) { return false; }
            queue_remove(chat, 0);
            if chat.done { break; }
        }
        let completing = !client.active && client.interactive && client.aster && client.paired &&
            chat.help == .Closed && starts_with(draft.text, "/workflow ") &&
            advertised(client.available_commands, "workflow");
        if completing && !chat.completing_workflow && !acpclient::request_workflow_names(client) { return false; }
        chat.completing_workflow = completing;
        if chat.external != .Closed {
            let kind = chat.external;
            chat.external = .Closed;
            let program = program_name(kind);
            if !terminal_close(screen, output) { return false; }
            chat.note = if kind == .Definition { edit_definition(chat.definition, program) }
                else if kind == .Configuration { edit_configuration(chat.workspace, program) }
                else { run_program(kind, program, chat.history, draft) };
            if !terminal_open(screen, output, chat.mode) { return false; }
            redraw = true;
        }
        if chat.mode != mode {
            if !terminal_close(screen, output) || !terminal_open(screen, output, chat.mode) { return false; }
            mode = chat.mode;
            chat.mouse_reporting = mode != .Minimal;
            chat.scroll = 0;
        }
        if chat.mouse_reporting != screen.mouse_capture {
            if chat.mouse_reporting {
                if !terminal_selection(true) || !screen.set_mouse_motion(true) { return false; }
            } else if !screen.set_mouse_capture(false) || !terminal_selection(false) { return false; }
        }
        if chat.session_info && chat.mode == .Minimal {
            chat.history.append(session_details(client, directory, version));
            chat.history.append("\n\n");
            chat.session_info = false;
        }
        let multiline_draft = chat.mode == .Fullscreen && contains(draft.text, '\n');
        let welcome = !multiline_draft && chat.search.kind == .Off && !chat.search.browsing && chat.mode != .Minimal && (chat.home || (chat.history.len == 0 && !chat.model_set)) && chat.request_id.len == 0 &&
            !client.active && chat.note.len == 0;
        let fullscreen = chat.mode == .Fullscreen && chat.request_id.len == 0 &&
            draft.recall < 0 && (chat.entries.len > 0 || chat.model_set || multiline_draft);
        let now = clock_ns();
        if chat.transcript.tip_until == 0 && (fullscreen || draft.text.len > 0) {
            chat.transcript.tip_until = now + 3000000000;
        }
        if chat.transcript.tip_until > 0 && now >= chat.transcript.tip_until {
            chat.transcript.tip_until = -1;
            redraw = true;
        }
        if chat.banner.len > 0 && now >= chat.banner_until {
            chat.banner.clear();
            redraw = true;
        }
        if chat.help == .Login && login_progress(chat.login) { redraw = true; }
        if chat.help == .Voice && voice::advance(chat.dictation, speech, voice_frame) {
            if chat.dictation.phase == .Insert {
                if !edit_insert(draft, chat.dictation.transcript) { chat.note = "Could not insert dictated text"; }
                chat.dictation = voice::State { .. };
            }
            if chat.dictation.phase == .Idle { chat.help = .Closed; }
            redraw = true;
        }
        let lookup = chat.help == .Closed && !chat.session_info && chat.request_id.len == 0 &&
            chat.search.kind == .Off && !chat.search.browsing && chat.queue_mode == .Composer && draft.recall < 0;
        if lookup && (redraw || files.scanning) && update_files(chat.files, files, walker, draft, directory) { redraw = true; }
        let animate = chat.overlay == .Fps || chat.help == .Burst || (welcome && draft.text.len == 0 && chat.help == .Closed && chat.search.kind == .Off) || (fullscreen && client.active);
        let tick = (now - start) * 12 / 1000000000;
        let animation = (now - start) * 30 / 1000000000;
        if redraw || (animate && tick != rendered) {
            if chat.mode == .Minimal && chat.expand {
                if !commit_history(screen, chat.collapsed) { return false; }
                chat.expand = false;
            }
            if chat.mode == .Minimal && !client.active && chat.committed < chat.history.len {
                let minimal_text = minimal_block(chat.history[chat.committed..], chat.collapsed);
                if !commit_history(screen, minimal_text) { return false; }
                chat.committed = chat.history.len;
            }
            let next_title = if fullscreen && client.active {
                str(spinner(animation / 8), " - ", activity_label(chat.transcript.phase, chat.stopping), " - aster")
            } else { str("aster") };
            if title[..] != next_title[..] {
                if !term::write(str("\x1b]0;", next_title[..], "\x07")) { return false; }
                title = next_title[..];
            }
            chat.transcript.stop_y = -1;
            if chat.mode == .Fullscreen && !term::write("\x1b[?2026h") { return false; }
            let finding = chat.search.kind == .Find || chat.search.browsing;
            chat.transcript.match_start = -1;
            if finding {
                if chat.search.scanned != chat.history.len { search_entries(chat.search, chat.entries, chat.history); }
                if chat.search.hits.len > 0 {
                    let hit = chat.search.hits[chat.search.selected];
                    chat.transcript.jump_to = hit.entry;
                    chat.transcript.match_start = hit.start;
                    chat.transcript.match_end = hit.end;
                }
            }
            let caption = model_caption(client);
            let drawn = screen.draw() { frame =>
                if chat.mode != .Minimal { frame.buffer.set_style(frame.area(), ktui::style().bg(base_color())); }
                if !finding && chat.search.kind != .Off && chat.request_id.len == 0 {
                    let browse = chat.search.kind == .Resume || chat.search.kind == .Dashboard;
                    render_search(frame, chat.search, if browse { chat.session_labels[..] } else { chat.history[..] });
                } else if chat.help == .Feedback && chat.request_id.len == 0 {
                    render_report(frame, chat.report, draft, chat.note);
                } else if chat.help == .Burst && chat.request_id.len == 0 {
                    render_burst(frame, tick);
                } else if chat.help != .Closed && chat.request_id.len == 0 {
                    render_help(frame, chat, client.available_commands, version);
                } else if chat.session_info && chat.request_id.len == 0 {
                    let info = str("Session Info\n\n", session_details(client, directory, version)[..], "\n\nEsc close");
                    frame.render_widget(ktui::paragraph(info).with_wrap(), frame.area());
                } else if welcome && frame.area().height >= 12 && frame.area().width >= 12 {
                    render_welcome(frame, location, version, caption, draft, tick,
                        chat.transcript.compact, chat.transcript.multiline);
                    if chat.announcements && draft.text.len == 0 && frame.area().width >= 36 {
                        frame.buffer.set_stringn(1, frame.area().y, "What's new in K   /release-notes", 34, gray(200));
                    }
                } else if fullscreen && frame.area().height >= 12 && frame.area().width >= 16 {
                    let suggestion = if predicted(client, draft) { client.suggestion[draft.cursor..] } else { "" };
                    let note = queue_hint(chat);
                    let rows = min(queue_count(chat), 3);
                    let y = render_turn(frame, chat.transcript, chat.entries, chat.history, chat.scroll, location,
                        caption, draft, suggestion, client.active, chat.stopping, note, animation, rows);
                    render_queue(frame, chat, y, rows);
                } else { render_chat(frame, chat, client, draft); }
                if (finding || chat.search.kind == .Off) && chat.help == .Closed && !chat.session_info && chat.request_id.len == 0 {
                    if finding { render_find(frame, chat.search); }
                    else if lookup && chat.files.open { render_files(frame, chat.files, files); }
                    else if !chat.picker.dismissed && chat.queue_mode == .Composer && !client.active && picker_input(draft.text) {
                        var menu = PickerMenu { .. };
                        picker_choices(menu, client, draft.text, chat.picker.tab);
                        if !menu.commands || menu.rows.len > 0 { render_picker(frame, menu, chat.picker); }
                    } else if chat.banner.len > 0 {
                        let area = frame.area();
                        let y = (area.y as i64) + max(0, (area.height as i64) - 8);
                        let right = max(1, (area.width as i64) - 2);
                        let left = max(1, right - ktui::string_width(chat.banner));
                        frame.buffer.set_stringn(left, y, chat.banner, right - left, gray(235).bold());
                    }
                }
                if chat.overlay != .Off && chat.search.kind == .Off && chat.help == .Closed && !chat.session_info && chat.request_id.len == 0 {
                    render_hud(frame, chat.hud, chat.overlay, now, chat.scroll, chat.entries.len);
                }
                apply_palette(frame.buffer, chat.theme);
            };
            if chat.mode == .Fullscreen && !term::write("\x1b[?2026l") { return false; }
            if !drawn { return false; }
            rendered = tick;
            redraw = false;
        }
        var window = InputWindow { .. };
        var keys: ktui::KeyEvent[>..] = [];
        var wait: i64 = if lookup && files.scanning { 1 }
            else if chat.help == .Voice && chat.dictation.phase != .Notice { 16 }
            else if client.active { 16 } else if animate { 84 } else { 100 };
        var height: u16 = 0;
        while !chat.done && chat.external == .Closed && chat.mode == mode && window.used < 5000 {
            let event, status = ktui::poll_event_checked(wait);
            if status == ktui::ReadStatus.InputError { return false; }
            if status == ktui::ReadStatus.Timeout {
                if wait != 0 { break; }
                wait = wait_for_input(window, clock_ns());
                if wait == 0 { break; }
                continue;
            }
            window.used++;
            if chat.overlay == .Log {
                match event {
                    Key k => { hud_event(chat.hud, "key"); },
                    Resize changed => { hud_event(chat.hud, "resize"); },
                    Paste p => { hud_event(chat.hud, "paste"); },
                    Mouse m => { hud_event(chat.hud, "mouse"); },
                    _ => {},
                }
            }
            wait = 0;
            match event {
                Key k => {
                    if pasteable(k.key) || (keys.len == 0 && chat.request_id.len == 0 && alt_text(k.key)) {
                        typing_event(window, clock_ns());
                        keys.push(k.key);
                        redraw = true;
                        continue;
                    }
                    if paste_lf(keys, k.key) { keys.push(k.key); continue; }
                },
                _ => {},
            }
            if !flush_keys(chat, client, draft, keys) { return false; }
            if chat.done { break; }
            match event {
                Key k => {
                    if k.key.kind == ktui::KeyEventKind.Release { continue; }
                    if !handle_key(chat, client, draft, k.key) { return false; }
                },
                Resize changed => {
                    if !redraw || window.resize > 0 { window.resize = clock_ns() + 16000000; }
                    height = changed.height;
                    redraw = true;
                    continue;
                },
                Paste p => {
                    window.framed = true;
                    handle_paste(chat, draft, p.text);
                },
                Mouse m => {
                    if !chat.mouse_reporting { continue; }
                    if chat.search.kind != .Off {
                        if m.kind == ktui::MouseEventKind.ScrollUp { chat.search.selected = max(0, chat.search.selected - 1); }
                        else if m.kind == ktui::MouseEventKind.ScrollDown {
                            chat.search.selected = min(max(0, chat.search.hits.len - 1), chat.search.selected + 1);
                        }
                    } else if chat.help != .Closed {
                        if m.kind == ktui::MouseEventKind.ScrollUp { chat.help_scroll = max(0, chat.help_scroll - 3); }
                        else if m.kind == ktui::MouseEventKind.ScrollDown { chat.help_scroll += 3; }
                    } else if m.kind == ktui::MouseEventKind.ScrollUp { chat.scroll += 3; }
                    else if m.kind == ktui::MouseEventKind.ScrollDown { chat.scroll = max(0, chat.scroll - 3); }
                    else if m.kind == ktui::MouseEventKind.Down && m.button == ktui::MouseButton.Left &&
                        client.active && !chat.stopping && m.y == chat.transcript.stop_y &&
                        m.x >= chat.transcript.stop_x && m.x < chat.transcript.stop_x + 6 {
                        if !acpclient::cancel(client) { return false; }
                        chat.stopping = true;
                    }
                    else { continue; }
                },
                _ => { continue; },
            }
            window.resize = 0;
            redraw = true;
        }
        if !flush_keys(chat, client, draft, keys) { return false; }
        if mode == .Inline && height > 0 && !screen.set_viewport_height(height) { return false; }
    }
    return true;
}

fn flush_keys(chat: Chat&, client: acpclient::Client&, draft: Editor&, keys: ktui::KeyEvent[>..]&) -> bool {
    if keys.len == 0 { return true; }
    // An unframed text burst in a permission prompt is not a digit shortcut.
    if chat.help == .Confirm && keys.len > 1 { keys.clear(); return true; }
    if chat.request_id.len > 0 && keys.len > 1 {
        for key in keys {
            if permission_number(key, client.options.len) >= 0 {
                keys.clear();
                return true;
            }
        }
    }
    // A raw Esc immediately followed by text is decoded as Alt on the first
    // scalar. Keep isolated Alt shortcuts intact and recover a contiguous burst.
    if keys.len >= 2 && alt_text(keys[0]) && plain_text(keys[1]) {
        keys[0].modifiers &= ktui::SHIFT;
        if !handle_key(chat, client, draft, ktui::KeyEvent { code: ktui::KeyCode.Esc, .. }) { return false; }
    }
    if multiline_keys(keys) {
        var text: u8[>..] = [];
        if paste_text(keys, text) { handle_paste(chat, draft, text); }
        else { chat.note = "Paste rejected"; }
    } else {
        for key in keys {
            var event = key;
            if altgr_input(event) { event.modifiers = 0; }
            if !handle_key(chat, client, draft, event) { return false; }
            if chat.done { break; }
        }
    }
    keys.clear();
    return true;
}

fn commit_history(screen: ktui::Terminal&, history: const u8[:]) -> bool {
    let size, ok = ktui::terminal_size();
    if !ok { return false; }
    let text = ktui::paragraph(history).with_wrap();
    let count = text.line_count(size.width);
    var at = 0;
    while at < count {
        let viewport = text.with_scroll(0, at);
        let rows = min(size.height as i64, count - at);
        let wrote = screen.insert_before(rows) { buffer =>
            ktui::render_paragraph(buffer, buffer.area, viewport);
        };
        if !wrote { return false; }
        at += rows;
        if at > 65535 && at < count { return false; }
    }
    return true;
}

fn session_details(client: const acpclient::Client&, directory: const u8[:], version: const u8[:]) -> u8[>..] {
    return str("  Shell version: ", version, "\n  Session ID: ", client.session[..],
               "\n  Working directory: ", directory, "\n  Model: ", acpclient::display_model(client));
}

fn model_caption(client: const acpclient::Client&) -> u8[>..] {
    let name = acpclient::display_model(client);
    if client.mode[..] == "default" { return str(name); }
    return str(name, "  ", posture::label(client.mode));
}

fn mode_switch(chat: Chat&, client: acpclient::Client&, mode: const u8[:], plan: const u8[:] = "") -> bool {
    if client.change_id != 0 { chat.note = "Setting change in progress"; return true; }
    if !posture::allowed(posture::resolve(), mode) {
        chat.note = "Permission mode disabled by policy";
        return true;
    }
    if !acpclient::change_mode(client, mode) { return false; }
    chat.pending_plan = str(plan);
    return true;
}

fn model_switch(chat: Chat&, client: acpclient::Client&, name: const u8[:], args: const u8[:]) -> bool {
    if client.session.len == 0 { chat.note = "No active session"; return true; }
    if client.change_id != 0 { chat.note = "Setting change in progress"; return true; }
    let route, tail, _ = split_once(args, ' ');
    let model = str(if name == "effort" { client.current_model[..] } else { route });
    let level = if name == "effort" { args } else { trim(tail) };
    if args.len == 0 || model.len == 0 {
        chat.note = if name == "effort" { "Usage: /effort <level>" } else { "Usage: /model <name> [effort]" };
        return true;
    }
    if level.len > 0 && level != "default" && config::effort_budget(level) == 0 {
        chat.note = "Unsupported reasoning effort";
        return true;
    }
    if !acpclient::display_id(model) { chat.note = "Invalid model"; return true; }
    return acpclient::change_model(client, model, level);
}

fn exit_command(input: const u8[:]) -> bool {
    return input == "/exit" || input == "/quit";
}

fn apply_theme(chat: Chat&, index: i64) {
    chat.theme = if index == 1 { Theme.Light } else if index == 2 { Theme.Contrast } else { Theme.Dark };
    chat.note = if index == 1 { "Theme Light" } else if index == 2 { "Theme High contrast" } else { "Theme Dark" };
}

fn display_command(chat: Chat&, input: const u8[:]) -> bool {
    if input == "/prefs" || input == "/settings" || input == "/preferences" {
        chat.help = .Settings;
        chat.settings_index = 0;
    } else if input == "/login" || input == "/logout" {
        login_open(chat.login, input == "/logout");
        chat.help = .Login;
    } else if input == "/privacy" {
        chat.retention = privacy::fetch();
        chat.help = .Privacy;
    } else if input == "/theme" || input == "/t" {
        chat.help = .Theme;
        chat.settings_index = theme_index(chat.theme);
    } else if input == "/gboom" {
        chat.help = .Burst;
    } else if input == "/announcements" {
        chat.help = .Announcements;
        chat.help_scroll = 0;
    } else if input == "/announcements show" || input == "/announcements hide" {
        chat.announcements = input == "/announcements show";
        chat.note = if chat.announcements { "Announcements shown" } else { "Announcements hidden" };
    } else if input == "/vim-mode" {
        chat.vim = !chat.vim;
        chat.normal = chat.vim;
        chat.vim_index = -1;
        chat.note = if chat.vim { "Vim mode on   i insert   j/k scroll" } else { "Vim mode off" };
    } else if input == "/timestamps" {
        chat.transcript.timestamps = !chat.transcript.timestamps;
        chat.note = if chat.transcript.timestamps { "Timestamps on" } else { "Timestamps off" };
    } else if input == "/compact-mode" {
        chat.transcript.compact = !chat.transcript.compact;
        chat.note = if chat.transcript.compact { "Compact mode on" } else { "Compact mode off" };
    } else if input == "/multiline" || input == "/ml" {
        chat.transcript.multiline = !chat.transcript.multiline;
        chat.note = if chat.transcript.multiline { "Multiline on   Shift+Enter send" } else { "Multiline off   Enter send" };
    } else if input == "/timeline" {
        chat.transcript.timeline = !chat.transcript.timeline;
        chat.note = if chat.transcript.timeline { "Timeline on" } else { "Timeline off" };
    } else if input == "/toggle-mouse-reporting" {
        chat.mouse_reporting = !chat.mouse_reporting;
        chat.note = if chat.mouse_reporting { "Mouse reporting on" } else { "Mouse reporting off" };
    } else if input == "/scroll-debug" || input == "/debug" || input == "/debug scroll" ||
            input == "/debug fps" || input == "/debug log" {
        let overlay = if input == "/debug fps" { Overlay.Fps } else if input == "/debug log" { Overlay.Log }
            else { Overlay.Scroll };
        chat.overlay = if chat.overlay == overlay { Overlay.Off } else { overlay };
        chat.hud = Hud { .. };
        chat.note = if chat.overlay == .Off { "Debug overlay off" } else { "Debug overlay on" };
    } else { return false; }
    return true;
}

// TUI actions shadow same-named ACP commands. In particular, ACP /clear
// overwrites the current history, while the TUI alias starts a fresh session.
fn begin_operation(chat: Chat&, client: acpclient::Client&, kind: acpclient::Operation, arg: const u8[:] = "") -> bool {
    if !acpclient::operate(client, kind, arg) {
        chat.help = .Closed;
        chat.note = "Command unavailable. Check the session, pending work and input length.";
        return client.error.len == 0;
    }
    chat.operation = kind;
    chat.help = .Operation;
    chat.help_scroll = 0;
    chat.operation_text = str(if acpclient::side(kind) { "Waiting for a response…   Esc cancel" } else { "Waiting for the agent…" });
    return true;
}

fn submit(chat: Chat&, client: acpclient::Client&, text: const u8[:]) -> bool {
    let input = trim(text);
    var request: u8[>..] = [];
    var action = acpclient::SessionAction.None;
    // ACP splits on ASCII whitespace. A slash after Unicode whitespace
    // must not slip into the ordinary prompt route.
    var first = 0;
    while first < input.len && input[first] >= 128 {
        let _, count = ktui::utf8_decode(input, first);
        let letter = input[first..first + count];
        if !ktui::is_breakable_whitespace(letter) && letter != "\xc2\xa0" { break; }
        first += count;
        while first < input.len && is_space(input[first]) { first++; }
    }
    chat.home = false;
    if first < input.len && input[first] == '/' {
        if display_command(chat, input) { return true; }
        if exit_command(input) { chat.done = true; return true; }
        if input == "/workflow runs" && chat.mode == .Fullscreen && client.paired && client.aster &&
           client.interactive && advertised(client.available_commands, "workflow") {
            chat.help = .WorkflowRuns;
            chat.help_scroll = 0;
            workflow_panel(chat, client);
            return true;
        }
        if input == "/expand" {
            if chat.mode != .Minimal { chat.note = "Use /expand in minimal mode"; }
            else if chat.collapsed.len == 0 { chat.note = "No collapsed output"; }
            else { chat.expand = true; }
            return true;
        }
        if input == "/new" || input == "/clear" {
            chat.new_session = true;
            chat.done = true;
            return true;
        }
        if input == "/edit-prompt" {
            chat.external = .Editor;
            return true;
        }
        if input == "/transcript" || input == "/log" {
            if program_name(.Pager).len > 0 { chat.external = .Pager; }
            else {
                chat.help = .Transcript;
                chat.help_scroll = 0;
            }
            return true;
        }
        if input == "/home" || input == "/welcome" {
            chat.home = true;
            if chat.mode == .Minimal { chat.mode = .Fullscreen; }
            return true;
        }
        if input == "/tutorial" || input == "/tour" || input == "/onboarding" {
            chat.help = .Tutorial;
            chat.help_scroll = 0;
            return true;
        }
        if input == "/release-notes" || input == "/changelog" {
            chat.help = .Release;
            chat.help_scroll = 0;
            return true;
        }
        if input == "/view-plan" || input == "/plan-view" || input == "/show-plan" {
            chat.help = .Plan;
            chat.help_scroll = 0;
            return true;
        }
        if input == "/voice" {
            if client.active || client.operation.id != 0 || client.change_id != 0 || chat.queued.len != 0 {
                chat.note = "Finish the current turn before starting dictation";
                return true;
            }
            chat.dictation = voice::State { phase: voice::Phase.Start, .. };
            chat.help = .Voice;
            return true;
        }
        if input == "/share" {
            if client.active || client.operation.id != 0 || client.change_id != 0 || chat.queued.len != 0 ||
               !client.paired || !client.aster || !client.interactive || client.session.len == 0 {
                chat.note = "Sharing requires an idle paired session";
                return true;
            }
            chat.operation_text = localcmd::preview(client.session, chat.workspace, chat.share_revision);
            chat.help_scroll = 0;
            chat.help = .Share;
            return true;
        }
        if input == "/init" {
            if client.active || client.operation.id != 0 || client.change_id != 0 || chat.queued.len != 0 ||
               !client.paired || !client.aster || !client.interactive || client.session.len == 0 {
                chat.note = "Project setup requires an idle paired session";
                return true;
            }
            if stat_kind(config::join_path(chat.workspace, "AGENTS.md"), false) != 0 {
                chat.note = "AGENTS.md already exists. File unchanged.";
                return true;
            }
            chat.operation_text = project_overview(chat.workspace);
            if chat.operation_text.len == 0 { chat.note = "Cannot inspect this project"; return true; }
            chat.help_scroll = 0;
            chat.help = .Init;
            return true;
        }
        if input == "/config" || input == "/import-claude" {
            if client.active || client.operation.id != 0 || client.change_id != 0 || chat.queued.len != 0 ||
               !client.paired || !client.aster || !client.interactive || client.session.len == 0 {
                chat.note = "Configuration requires an idle paired session";
                return true;
            }
            chat.help_scroll = 0;
            if input == "/config" {
                chat.help = .Providers;
                chat.operation_text = configuration_text(client.current_model, client.catalog);
            } else {
                chat.help = .ImportClaude;
                chat.operation_text = import_preview(chat.workspace, chat.config_revision, chat.config_addition);
            }
            return true;
        }
        if input == "/skills" { return begin_operation(chat, client, .Skills); }
        if input == "/workflows" { return begin_operation(chat, client, .Workflows); }
        if input == "/plugins" || input == "/plugin" { return begin_operation(chat, client, .Plugins); }
        if input == "/marketplace" { return begin_operation(chat, client, .Marketplace); }
        if input == "/hooks" { return begin_operation(chat, client, .Hooks); }
        if input == "/context" {
            if !acpclient::request_context(client) {
                if client.error.len > 0 { return false; }
                chat.note = "Context usage needs a paired interactive session";
                return true;
            }
            chat.context_report = str("Loading context usage…");
            chat.help = .Context;
            chat.help_scroll = 0;
            return true;
        }
        if input == "/help" { chat.help = .Commands; chat.help_scroll = 0; return true; }
        if input == "/queue" { chat.help = .Queue; chat.help_scroll = 0; return true; }
        if input == "/doctor" || input == "/terminal-setup" || input == "/terminal-check" || input == "/terminal-info" {
            chat.doctor_report = diagnostics::interactive_report();
            chat.help = .Doctor;
            chat.help_scroll = 0;
            return true;
        }
        if input == "/minimal" { chat.mode = .Minimal; return true; }
        if input == "/session-info" { chat.session_info = true; return true; }
        if input == "/fullscreen" || input == "/full" { chat.mode = .Fullscreen; return true; }
        var end = first + 1;
        while end < input.len && !is_space(input[end]) {
            let _, count = ktui::utf8_decode(input, end);
            let letter = input[end..end + count];
            if ktui::is_breakable_whitespace(letter) || letter == "\xc2\xa0" { break; }
            end += count;
        }
        let name = input[first + 1..end];
        // A second slash in the first token denotes an absolute path.
        let aligned = first == 0 && (end == input.len || is_space(input[end]));
        if aligned && name == "feedback" {
            chat.report = Report { .. };
            let message = trim(input[end..]);
            if !client.paired || !client.aster || client.session.len == 0 {
                chat.note = "Feedback requires a paired session";
            } else if message.len == 0 || !report_send(chat.report, chat.workspace, client.session, message, chat.note) {
                chat.help = .Feedback;
                chat.next_draft = str(message);
            }
            return true;
        }
        if aligned && (name == "config-agents" || name == "agents" || name == "personas") {
            if client.active || client.operation.id != 0 || client.change_id != 0 || chat.queued.len != 0 ||
               !client.paired || !client.aster || !client.interactive || client.session.len == 0 {
                chat.note = "Agent management requires an idle paired session";
                return true;
            }
            let persona = name == "personas";
            chat.definition = DefinitionChoice { persona: persona, .. };
            chat.help_scroll = 0;
            let args = trim(input[end..]);
            if args.len == 0 {
                chat.help = .Roles;
                chat.operation_text = role_list(chat.workspace, chat.active_agent, persona);
            } else {
                let preview = choose_definition(args, persona, chat.workspace, chat.definition);
                if preview.len == 0 { chat.note = "Invalid or unavailable definition. See /agents or /personas."; }
                else if chat.definition.action == .Create || chat.definition.action == .Edit { chat.external = .Definition; }
                else { chat.operation_text = str(preview[..]); chat.help = .RoleConfirm; }
            }
            return true;
        }
        if aligned && (name == "model" || name == "m" || name == "effort") {
            return model_switch(chat, client, name, trim(input[end..]));
        }
        if aligned && name == "find" && chat.mode != .Fullscreen {
            chat.note = "Use the terminal's search outside fullscreen mode";
            return true;
        }
        if aligned && name == "plan" { return mode_switch(chat, client, "plan", trim(input[end..])); }
        if input == "/yolo" || input == "/auto" {
            return mode_switch(chat, client, if client.mode[..] == name { "default" } else { name });
        }
        if input == "/recover" || input == "/rewind" || input == "/undo" || (aligned && name == "fork") {
            if client.active || client.operation.id > 0 || client.change_id > 0 || chat.queued.len > 0 ||
               !client.paired || !client.aster || !client.interactive || client.session.len == 0 {
                chat.note = "This command requires an idle paired session";
                return true;
            }
            if name == "recover" {
                chat.next_draft = review_draft(client.session, chat.entries, chat.history);
                chat.next_workspace.clear();
                chat.new_session = true;
                chat.done = true;
                return true;
            }
            chat.rewinding = name != "fork";
            chat.branch_draft.clear();
            if name == "fork" {
                let arg = trim(input[end..]);
                let flag, tail, _ = split_once(arg, ' ');
                if starts_with(flag, "--") && flag != "--no-worktree" {
                    chat.note = "Use /fork [--no-worktree] [directive] in the current workspace";
                    return true;
                }
                let directive = if flag == "--no-worktree" { trim(tail) } else { arg };
                if directive.len > 32768 { chat.note = "Directive exceeds 32 KiB"; return true; }
                chat.branch_draft = str(directive);
            }
            client.lineage = branch::History { .. };
            let work = str(chat.workspace[..]);
            return begin_operation(chat, client, .Page, work);
        }
        if input == "/delete" || input == "/reconcile" {
            if client.active || client.operation.id > 0 || chat.queued.len > 0 ||
               !client.paired || !client.aster || !client.interactive || client.session.len == 0 {
                chat.note = "This command requires an idle paired session";
                return true;
            }
            chat.operation = if name == "delete" { acpclient::Operation.Delete } else { acpclient::Operation.Reconcile };
            chat.operation_text = str("Session ", client.session[..], "\n\n", if name == "delete" {
                "Permanently delete this session and its local history. Other sessions will be kept."
            } else { "Review your workspace changes first. This records the current workspace state and clears unresolved effects." });
            chat.help = .Confirm;
            chat.help_scroll = 0;
            return true;
        }
        if aligned && name == "compact" {
            let focus = trim(input[end..]);
            if !advertised(client.available_commands, "compact") { chat.note = "Compaction unavailable"; return true; }
            if focus == "--snapshot" { return begin_operation(chat, client, .Snapshot); }
            return begin_operation(chat, client, .Compact, focus);
        }
        if aligned && name == "btw" {
            let question = trim(input[end..]);
            if question.len == 0 { chat.note = "Usage: /btw <question>"; return true; }
            return begin_operation(chat, client, .Question, question);
        }
        if input == "/recap" || input == "/summarize" {
            let question = recap_question(chat.entries, chat.history);
            if question.len == 0 { chat.note = "No conversation to summarize"; return true; }
            return begin_operation(chat, client, .Recap, question);
        }
        if aligned && (name == "cd" || name == "dashboard" || name == "agents-dashboard" || name == "sessions" ||
                       name == "resume" || name == "rename" || name == "title") {
            let arg = trim(input[end..]);
            if !client.aster || !client.paired || !client.interactive || client.session.len == 0 {
                chat.note = "This command requires a paired interactive session";
            } else if name == "cd" {
                if arg.len == 0 {
                    chat.match_text = str("Current directory\n", chat.workspace[..], "\n\nDirectory for new sessions\n",
                        if chat.next_workspace.len > 0 { chat.next_workspace[..] } else { chat.workspace[..] });
                    chat.help = .Match;
                    chat.help_scroll = 0;
                } else if set_directory(chat.workspace, arg, chat.next_workspace) {
                    chat.note = "Directory set for /new. Current session unchanged.";
                } else { chat.note = "Cannot open that directory"; }
            } else if name == "title" || name == "rename" {
                let automatic = arg == "--auto";
                let title = if automatic { automatic_title(chat.entries, chat.history, client.current_model) } else { str(arg) };
                if !valid_title(title) { chat.note = "Use /rename with a single-line title up to 256 bytes or --auto"; }
                else if projection::rename(client, chat.workspace, title, automatic) { chat.note = "Session renamed"; }
                else { chat.note = "Could not update the session title"; }
            } else if name != "resume" && arg.len > 0 {
                chat.note = "Use /dashboard and type to filter sessions";
            } else if !open_dashboard(chat.search, chat.session_rows, chat.session_labels, chat.workspace, client.session, name == "resume", arg) {
                chat.note = "Could not read the session list for this workspace";
            } else if arg.len > 0 && chat.search.hits.len == 1 {
                let hit = chat.search.hits[0];
                let id = chat.session_rows[hit.entry].id[..];
                if arg == id {
                    chat.resume_id = str(id);
                    chat.new_session = true;
                    chat.done = true;
                }
            }
            return true;
        }
        if aligned && (name == "copy" || name == "export") {
            let arg = trim(input[end..]);
            if name == "copy" {
                let number, file = copy_arguments(arg);
                let text = reply_text(chat.entries, chat.history, number);
                if number < 1 { chat.note = "Usage: /copy [N] [file]"; }
                else if text.len == 0 { chat.note = "No matching assistant response"; }
                else { chat.note = save_text(text, file, chat.workspace); }
            } else {
                let text = conversation(chat.entries, chat.history);
                if text.len == 0 { chat.note = "No conversation to export"; }
                else { chat.note = save_text(text, arg, chat.workspace); }
            }
            return true;
        }
        if aligned && (name == "theme" || name == "t") {
            let arg = trim(input[end..]);
            if arg == "dark" { apply_theme(chat, 0); }
            else if arg == "light" { apply_theme(chat, 1); }
            else if arg == "contrast" || arg == "high-contrast" { apply_theme(chat, 2); }
            else { chat.note = "Unknown theme. Choose dark, light or high-contrast."; }
            return true;
        }
        if (input == "/history" && !agent_command(client.available_commands, "history")) ||
           input == "/jump" || (aligned && name == "find") {
            let kind = if name == "history" { SearchKind.History } else if name == "jump" { SearchKind.Jump }
                else { SearchKind.Find };
            chat.search = Search { kind: kind, saved_scroll: chat.scroll, .. };
            if !search_insert(chat.search, trim(input[end..])) {
                chat.search.kind = .Off;
                chat.note = "Search needs one line up to 4096 bytes";
                return true;
            }
            filter_rows(chat);
            return true;
        }
        if aligned && (name == "docs" || name == "howto" || name == "guides") {
            chat.guide_topic = str(trim(input[end..]));
            chat.help = .Guides;
            chat.help_scroll = 0;
            return true;
        }
        if !contains(name, '/') {
            if aligned {
                let arg = trim(input[end..]);
                request = agent_request(client.available_commands, name, arg);
                if request.len == 0 {
                    if name == "remember" && arg.len == 0 { chat.note = "Use /remember followed by the note to save."; return true; }
                    request = session_request(client, name, arg, action);
                }
            }
            if request.len == 0 {
                chat.note = "Unsupported command in this TUI. Nothing was sent.";
                return true;
            }
        }
    }
    if !acpclient::prompt(client, if request.len > 0 { request[..] } else { text }) { return false; }
    if request[..] == "/memory" || request[..] == "/memory list" || starts_with(request, "/memory list ") {
        client.memory_list_request = client.request;
    } else if action != .None {
        client.action_request = client.request;
        client.action = action;
    }
    start_turn(chat.transcript);
    if action == .Remember { append_prompt(chat, "/remember", false); }
    else { append_prompt(chat, text, true); }
    chat.scroll = 0;
    chat.stopping = false;
    return true;
}

// Session operations require the paired Aster agent as well as an active
// catalog entry. A third-party command with the same name is insufficient.
fn session_request(client: const acpclient::Client&, name: const u8[:], arg: const u8[:],
                   action: acpclient::SessionAction&) -> u8[>..] {
    action = .None;
    if !client.paired || !client.aster || !client.interactive || client.session.len == 0 { return str(""); }
    let catalog = client.available_commands[..];
    if (name == "loop" || name == "workflow" || name == "imagine" || name == "imagine-video") &&
       advertised(catalog, name) {
        if arg.len > 4096 { return str(""); }
        for c in arg { if c < 32 || c == 127 { return str(""); } }
        return if arg.len == 0 { str("/", name) } else { str("/", name, " ", arg) };
    }
    if name == "dream" || name == "flush" {
        if arg.len == 0 && advertised(catalog, name) { return str("/", name); }
        return str("");
    }
    if arg.len == 0 || arg.len > 4096 { return str(""); }
    for c in arg { if c < 32 || c == 127 { return str(""); } }
    let verb, rest, _ = split_once(arg, ' ');
    let tail = trim(rest);
    if name == "tasks" && verb == "stop" && tail.len > 0 && agent_command(catalog, name) {
        action = .Stop;
        return str("/tasks stop ", tail);
    }
    if !agent_command(catalog, "memory") { return str(""); }
    if name == "remember" {
        action = .Remember;
        return str("/memory remember ", arg);
    }
    if (name != "mem" && name != "memory") || tail.len == 0 { return str(""); }
    if verb == "read" && tail.len <= 256 { action = .Read; }
    if verb == "delete" {
        let i = rfind(tail, " ");
        if i > 0 && trim(tail[..i]).len <= 256 && memory::valid_token(tail[i + 1..]) { action = .Delete; }
    }
    if verb == "next" {
        let end = find(tail, "}");
        if tail[0] == '{' && end > 0 && end < 512 && trim(tail[end + 1..]).len <= 1024 { action = .Next; }
    }
    if action == .None { return str(""); }
    return str("/memory ", verb, " ", tail);
}

fn on_off(enabled: bool) -> const u8[:] {
    return if enabled { "On" } else { "Off" };
}

fn render_settings(frame: ktui::Frame&, chat: const Chat&) {
    if chat.help == .Theme {
        let themes: const u8[:][3] = ["Dark", "Light", "High contrast"];
        render_options(frame, "Color theme", themes, chat.settings_index);
        return;
    }
    let theme = str("Color theme       ", theme_name(theme_index(chat.theme)));
    let multiline = str("Multiline         ", on_off(chat.transcript.multiline));
    let compact = str("Compact mode      ", on_off(chat.transcript.compact));
    let stamp = str("Timestamps        ", on_off(chat.transcript.timestamps));
    let timeline = str("Timeline          ", on_off(chat.transcript.timeline));
    let mouse = str("Mouse reporting   ", on_off(chat.mouse_reporting));
    let vim = str("Vim mode          ", on_off(chat.vim));
    let news = str("Announcements     ", on_off(chat.announcements));
    let rows: const u8[:][9] = [theme[..], multiline[..], compact[..], stamp[..], timeline[..], mouse[..],
        vim[..], news[..], PRIVACY_TITLE];
    render_options(frame, "Session settings", rows, chat.settings_index);
}

fn settings_key(chat: Chat&, key: ktui::KeyEvent) {
    let code = key.code;
    let theme = chat.help == .Theme;
    let last: i64 = if theme { 2 } else { 8 };
    if code == ktui::KeyCode.Esc || (key.modifiers == ktui::CONTROL && code.is_char('c')) {
        chat.help = .Closed;
    } else if code == ktui::KeyCode.Up { chat.settings_index = max(0, chat.settings_index - 1); }
    else if code == ktui::KeyCode.Down { chat.settings_index = min(last, chat.settings_index + 1); }
    else if code == ktui::KeyCode.Home { chat.settings_index = 0; }
    else if code == ktui::KeyCode.End { chat.settings_index = last; }
    else if key.kind == ktui::KeyEventKind.Press && (code == ktui::KeyCode.Enter || code.is_char(' ')) {
        if theme {
            apply_theme(chat, chat.settings_index);
            chat.help = .Closed;
        } else if chat.settings_index == 0 { apply_theme(chat, (theme_index(chat.theme) + 1) % 3); }
        else if chat.settings_index == 8 { display_command(chat, "/privacy"); }
        else if chat.settings_index == 7 { chat.announcements = !chat.announcements; }
        else {
            let keys: const u8[:][6] = ["/multiline", "/compact-mode", "/timestamps", "/timeline", "/toggle-mouse-reporting", "/vim-mode"];
            display_command(chat, keys[chat.settings_index - 1]);
        }
    }
}

fn render_help(frame: ktui::Frame&, chat: Chat&, catalog: const u8[:], version: const u8[:]) {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    if h < 3 || w < 5 { frame.render_widget("Esc"); return; }
    if chat.help == .Voice { voice_render(frame, chat.dictation); return; }
    if chat.help == .Login { login_render(frame, chat.login); return; }
    if chat.help == .Privacy { render_privacy(frame, chat.retention); return; }
    if chat.help == .Settings || chat.help == .Theme { render_settings(frame, chat); return; }
    let commands = chat.help == .Commands;
    let title = if commands { "Commands" } else if chat.help == .Queue { "Queued prompts" }
        else if chat.help == .Roles || chat.help == .RoleConfirm {
            if chat.definition.persona { "Task personas" } else { "Agent definitions" }
        }
        else if chat.help == .WorkflowRuns { "Workflow Runs" }
        else if chat.help == .Share { "Share conversation" }
        else if chat.help == .Init { "Preview AGENTS.md" }
        else if chat.help == .Providers { "Providers and models" }
        else if chat.help == .ImportClaude { "Import Claude settings" }
        else if chat.help == .Rewind { "Rewind conversation" }
        else if chat.help == .Confirm || chat.help == .Operation { operation_title(chat.operation) }
        else if chat.help == .Transcript { "Conversation transcript" }
        else if chat.help == .Announcements { "Announcements" }
        else if chat.help == .Match { "Selected message" }
        else if chat.help == .Tutorial { "Quick start" }
        else if chat.help == .Guides { "How-to guides" }
        else if chat.help == .Release { "Release notes" }
        else if chat.help == .Plan { "Current plan" }
        else if chat.help == .Context { "Context usage" }
        else if chat.help == .Doctor { "Aster Code Doctor" }
        else { "Keyboard shortcuts" };
    var text: u8[>..] = [];
    if commands {
        var menu = PickerMenu { .. };
        command_choices(menu, catalog, "");
        for action, i in menu.rows {
            if i != 0 { text.push('\n'); }
            let label = menu.data[action.label..action.description];
            text.append(label);
            for _ in max(1, 25 - ktui::string_width(label)) { text.push(' '); }
            text.append(menu.data[action.description..action.end]);
        }
    } else if chat.help == .Operation || chat.help == .Confirm || chat.help == .WorkflowRuns || chat.help == .Rewind ||
              chat.help == .Providers || chat.help == .ImportClaude || chat.help == .Init || chat.help == .Share ||
              chat.help == .Roles || chat.help == .RoleConfirm {
        text.append(chat.operation_text[..]);
    } else if chat.help == .Transcript {
        if chat.history.len > 0 { text.append(chat.history[..]); }
        else { text.append("No messages in this session."); }
    } else if chat.help == .Announcements {
        text.append(if chat.announcements { "Welcome notices shown" } else { "Welcome notices hidden" });
        text.append("\nUse /announcements show or /announcements hide to change this session.\n\n");
        text.append(release_text(version));
    } else if chat.help == .Match { text.append(chat.match_text[..]); }
    else if chat.help == .Tutorial { text = tutorial_text(); }
    else if chat.help == .Guides { text = guide_text(chat.guide_topic); }
    else if chat.help == .Release { text = release_text(version); }
    else if chat.help == .Plan {
        if chat.plan.len == 0 { text.append("No plan for this session."); }
        else { text.append(chat.plan[..]); }
    } else if chat.help == .Context { text.append(chat.context_report[..]); }
    else if chat.help == .Queue {
        text = queue_report(chat);
    } else if chat.help == .Doctor {
        let mode = match chat.mode {
            Fullscreen => "fullscreen",
            Inline => "inline",
            Minimal => "minimal",
        };
        format(text, "Mode: ", mode, "\nViewport: ", w, "x", h, "\n", chat.doctor_report[..]);
    } else {
        text.append("Ctrl+p / Ctrl+x         Commands / shortcuts\n");
        if chat.transcript.multiline { text.append("Shift+Enter             Send a message or queue a follow-up\n"); }
        else { text.append("Enter                   Send a message or queue a follow-up\n"); }
        text.append("Ctrl+Enter              Send now during a reply\n");
        text.append("Ctrl+r                  Search prompt history\n");
        text.append("Shift+Tab               Cycle permission modes\n");
        text.append("Up                      Browse history or queued follow-ups\n");
        text.append("Ctrl+a / Ctrl+e         Start / end of line\n");
        text.append("Ctrl+u / Ctrl+k         Cut to start / end of line\n");
        text.append("Ctrl+y                  Paste the last cut\n");
        text.append("Tab / Esc               Accept / dismiss a suggestion\n");
        text.append("PgUp / PgDn             Scroll the transcript\n");
        text.append("Ctrl+c                  Clear draft, cancel turn or quit");
    }
    let pane = ktui::paragraph(text).with_wrap();
    chat.help_scroll = min(chat.help_scroll, max(0, pane.line_count(w) - (h - 2)));
    let y = area.y as i64;
    frame.buffer.set_stringn(0, y, title, w, gray(245).bold());
    frame.render_widget(pane.with_scroll(0, chat.help_scroll), ktui::rect(0, y + 1, w, h - 2));
    let hint = if chat.help == .Confirm || chat.help == .RoleConfirm { "y confirm   Esc cancel" }
        else if chat.help == .WorkflowRuns {
            if chat.save_run { "↑↓ choose   p pause   r resume   x stop   s save   Esc close" }
            else { "↑↓ choose   p pause   r resume   x stop   Esc close" }
        }
        else if chat.help == .Roles { "Esc close   Tab agents/personas   r reload   ↑↓ scroll" }
        else if chat.help == .Share {
            if chat.share_revision.len > 0 { "Esc close   y upload and share   ↑↓ scroll" } else { "Esc close   ↑↓ scroll" }
        }
        else if chat.help == .Init { "y create AGENTS.md   Esc cancel   ↑↓ scroll" }
        else if chat.help == .Rewind { "↑↓ choose turn   Enter branch   Esc cancel" }
        else if chat.help == .Operation && acpclient::topic(chat.operation).len > 0 {
            "Esc close   Tab next   ←→ tabs   r reload   ↑↓ scroll"
        }
        else if chat.help == .Operation || chat.help == .Providers || chat.help == .ImportClaude { "Esc close   ↑↓ scroll" }
        else if commands { "Esc close   Tab shortcuts   ↑↓ scroll" } else { "Esc close   Tab commands   ↑↓ scroll" };
    frame.buffer.set_stringn(0, y + h - 1, hint, w, gray(200));
}

fn apply_update(chat: Chat&, client: acpclient::Client&, line: const u8[:], status: i32) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let packet, err = json::parse(line, nodes, decoded);
    if err.len > 0 { return false; }
    let params = json::member(packet, "params");
    if status >= acpclient::MODE_CHANGED && status <= acpclient::MODEL_REJECTED {
        chat.banner_until = clock_ns() + 2300000000;
        if status == acpclient::MODE_CHANGED || status == acpclient::MODE_REJECTED {
            chat.banner = if status == acpclient::MODE_CHANGED { str("Switched to mode: ", posture::label(client.mode)) }
                else { str("Couldn't switch mode") };
            let plan = str(chat.pending_plan[..]);
            chat.pending_plan.clear();
            if status == acpclient::MODE_CHANGED && client.mode[..] == "plan" && plan.len > 0 {
                if !acpclient::prompt(client, plan) { return false; }
                start_turn(chat.transcript);
                append_prompt(chat, plan, true);
            }
        } else {
            chat.selection_changed = status == acpclient::MODEL_CHANGED;
            chat.banner = if status == acpclient::MODEL_CHANGED { str("✓ Default model: ", acpclient::display_model(client)) }
                else { str("Couldn't switch model") };
        }
        return true;
    }
    if status == acpclient::OP_RESULT || status == acpclient::OP_ERROR {
        let kind = client.operation.kind;
        client.operation.kind = .None;
        if status == acpclient::OP_RESULT && kind == .Page {
            let work = str(chat.workspace[..]);
            if client.lineage.cursor.len > 0 { return begin_operation(chat, client, .Page, work); }
            let count = client.lineage.turns.len;
            if count == 0 || (chat.rewinding && count < 2) {
                chat.operation_text = str(if chat.rewinding { "No previous completed turn." } else { "No completed turn to fork." });
                return true;
            }
            if chat.rewinding {
                client.lineage.selected = count - 2;
                chat.help = .Rewind;
                chat.operation_text = rewind_choice(client.lineage);
                return true;
            }
            client.lineage.selected = count - 1;
            return begin_operation(chat, client, .Prefix, work);
        }
        if status == acpclient::OP_RESULT && kind == .Prefix {
            chat.resume_id = str(client.lineage.child[..]);
            chat.next_draft = str(chat.branch_draft[..]);
            chat.new_session = true;
            chat.done = true;
            return true;
        }
        if status == acpclient::OP_RESULT && kind == .Delete {
            // Never attempt to load the deleted ID if the next launch fails.
            client.session.clear();
            chat.next_workspace.clear();
            chat.new_session = true;
            chat.done = true;
            return true;
        }
        chat.operation_text = operation_result(kind, json::member(packet, "result"), json::member(packet, "error"));
        if chat.help != .Operation && !acpclient::side(kind) {
            chat.operation = kind;
            chat.help = .Operation;
        }
        chat.help_scroll = 0;
        return true;
    }
    if status == 7 {
        chat.context_report = context_text(packet);
        return true;
    }
    if status == 4 || status == 5 {
        if chat.interjection.len == 0 { return false; }
        if status == 4 {
            let delivered = str(chat.interjection[..]);
            chat.history.append("\n\n");
            append_prompt(chat, delivered, true);
        } else {
            let retry = str(chat.interjection[..]);
            chat.queue_index = min(chat.interjection_index, queue_count(chat));
            queue_splice(chat, chat.queue_index, false, retry);
            chat.queue_paused = true;
            chat.note = "Send failed   ↑ edit follow-up";
        }
        chat.interjection.clear();
    } else if status == 3 {
        chat.request_id = str(client.permission_id[..]);
        chat.choice = -1;
        chat.scroll = 0;
        chat.permission = str("Permission requested: ", client.permission_title[..], "\n\n");
        value::write(chat.permission, json::member(json::member(params, "toolCall"), "rawInput"));
    } else if status == 2 || status == 6 || status == acpclient::PROMPT_FAILED {
        chat.request_id.clear();
        chat.permission.clear();
        chat.stopping = false;
        let detail = value::text(json::member(packet, "error"), "data");
        let reason = if status == 6 && acpclient::memory_list_failure(json::member(packet, "error")) { "Memory list failed. Check the memory store and try again." }
            else if status == 6 { detail }
            else if status == acpclient::PROMPT_FAILED { turn_failure(json::member(packet, "error")) }
            else { value::text(json::member(packet, "result"), "stopReason") };
        if reason != "end_turn" {
            if chat.queued.len > 0 && !chat.queue_paused {
                chat.queue_paused = true;
                if chat.queue_mode != .Editing {
                    chat.queue_mode = .Composer;
                    chat.queue_index = 0;
                }
            }
            let at = chat.history.len;
            format(chat.history, "\n[", reason, "]");
            message_block(chat.transcript, chat.entries, .Outcome, at + 1, chat.history.len);
        }
        let meta = json::member(json::member(packet, "result"), "_meta");
        let usage = json::member(meta, "usage");
        if reason == "end_turn" && chat.transcript.started > 0 && value::number(usage, "modelCalls", 1) > 0 {
            chat.entries.push(TurnBlock { role: .Outcome, start: 0, end: 0,
                elapsed: clock_ns() - chat.transcript.started, .. });
        }
        chat.transcript.started = 0;
        if chat.transcript.phase == .Planning { chat.transcript.phase = .Thinking; }
        if reason == "end_turn" && chat.queued.len == 0 && !acpclient::suggest(client) { return false; }
        chat.history.append("\n\n");
    } else if value::text(packet, "method") == "_aster/goal/setup_activity" {
        if !client.active || client.kind != .Prompt || client.session.len == 0 ||
            value::text(params, "sessionId") != client.session[..] || json::member(packet, "id") { return true; }
        let stage = json::member(params, "stage");
        if stage {
            match stage.val {
                Str s => { if s.s == "planning" { set_phase(chat.transcript, .Planning, clock_ns()); } },
                Null => {
                    if chat.transcript.phase == .Planning { set_phase(chat.transcript, .Thinking, clock_ns()); }
                },
                _ => {},
            }
        }
    } else if value::text(packet, "method") == "_aster/session_notification" {
        let update = json::member(params, "update");
        let topic = value::text(update, "sessionUpdate");
        if topic == "workflow_state" && client.paired && client.aster && client.interactive &&
           value::text(params, "sessionId") == client.session[..] && value::flag(json::member(params, "_meta"), "subagentBackground") {
            if !acpclient::read_runs(json::member(update, "runs"), client.workflow_rows) { return false; }
            if chat.help == .WorkflowRuns { workflow_panel(chat, client); }
        } else if (topic == "loop_result" || topic == "workflow_result") && client.paired && client.aster &&
           value::text(params, "sessionId") == client.session[..] && value::flag(json::member(params, "_meta"), "subagentBackground") {
            let at = chat.history.len;
            format(chat.history, "\n", value::text(update, "id"), " ", value::text(update, "status"),
                "\n", value::text(update, "text"), "\n\n");
            message_block(chat.transcript, chat.entries, .Tool, at, chat.history.len);
        } else if value::text(update, "sessionUpdate") == "model_info" {
            chat.transcript.tokens = max(chat.transcript.tokens, value::number(update, "sessionTotalTokens"));
        }
    } else if value::text(packet, "method") == "_aster/session/transcript/update" {
        let update = json::member(params, "update");
        if value::text(params, "schema") == "aster.acp.session-transcript-update.v1" &&
           value::text(params, "sessionId") == client.session[..] && value::flag(json::member(params, "_meta"), "isReplay") &&
           value::text(update, "sessionUpdate") == "compaction" {
            let summary = value::text(update, "summary");
            if summary.len > 0 {
                let at = chat.history.len;
                format(chat.history, "Compacted context\n", summary, "\n");
                message_block(chat.transcript, chat.entries, .Tool, at, chat.history.len);
            }
        }
    } else if value::text(packet, "method") == "session/update" {
        let update = json::member(params, "update");
        let kind = value::text(update, "sessionUpdate");
        if kind == "plan" {
            chat.plan = plan_text(update);
        } else if kind == "user_message_chunk" {
            let prompt = value::text(json::member(update, "content"), "text");
            chat.history.push('\n');
            append_prompt(chat, prompt, !client.active);
        } else if kind == "agent_message_chunk" {
            let at = chat.history.len;
            chat.history.append(value::text(json::member(update, "content"), "text"));
            message_block(chat.transcript, chat.entries, .Assistant, at, chat.history.len);
        } else if kind == "tool_call" {
            let at = chat.history.len;
            format(chat.history, "\n", value::text(update, "title"), "\n");
            message_block(chat.transcript, chat.entries, .Tool, at + 1, chat.history.len - 1);
        } else if kind == "tool_call_update" && value::text(update, "status").len > 0 {
            let at = chat.history.len;
            format(chat.history, "[", value::text(update, "status"), "]\n");
            message_block(chat.transcript, chat.entries, .Tool, at, chat.history.len - 1);
        } else if kind == "usage_update" {
            let meta = json::member(update, "_meta");
            chat.transcript.tokens = max(chat.transcript.tokens, value::number(meta, "sessionTotalTokens"));
        }
    }
    return true;
}

fn turn_failure(error: json::Node?) -> const u8[:] {
    let detail = json::member(error, "data");
    let kind = value::text(detail, "error_kind");
    if kind == "completion_gate" { return "Turn failed: workspace changes remain unverified."; }
    if kind == "prior_verification_pending" { return "Previous workspace changes await verification."; }
    if kind == "provider_request_rejected" { return "Request failed: the model provider rejected the request."; }
    if kind == "provider_unavailable" { return "Request failed: the model provider is unavailable."; }
    return "Request failed. Check the model configuration and connection, then try again.";
}

fn predicted(client: const acpclient::Client&, draft: const Editor&) -> bool {
    return draft.recall < 0 && !client.active && draft.cursor == draft.text.len && draft.cursor < client.suggestion.len &&
        starts_with(client.suggestion, draft.text);
}

fn prompt_text(chat: const Chat&, index: i64) -> const u8[:] {
    let range = chat.prompts[index];
    return chat.history[range.start..range.end];
}

// The transcript only grows during a session. Retain byte ranges to avoid
// keeping a second copy of up to 200 potentially large submissions.
fn append_prompt(chat: Chat&, text: const u8[:], remember: bool) {
    chat.history.append("› ");
    let start = chat.history.len;
    chat.history.append(text);
    message_block(chat.transcript, chat.entries, .User, start, chat.history.len);
    chat.history.append("\n\n");
    if !remember { return; }
    let key = trim(text);
    let count = chat.prompts.len;
    if key.len == 0 || (count > 0 && trim(prompt_text(chat, count - 1)) == key) { return; }
    if count == 200 { remove_at(chat.prompts, 0); }
    chat.prompts.push(PromptRange { start: start, end: start + text.len });
}

fn recall_prompt(chat: const Chat&, draft: Editor&, index: i64) {
    draft.preferred_col = -1;
    draft.recall = index;
    draft.text.clear();
    if index >= 0 { draft.text.append(prompt_text(chat, index)); }
    draft.cursor = draft.text.len;
}

// Up starts browse only from an empty normal composer. Enter/Tab accept the
// displayed text without sending it. An edit detaches from the stored prompt.
fn browse_prompt(chat: const Chat&, draft: Editor&, key: ktui::KeyEvent) -> bool {
    let code = key.code;
    let plain = key.modifiers == 0;
    let ctrl = key.modifiers == ktui::CONTROL;
    let last = chat.prompts.len - 1;
    if draft.recall < 0 {
        if !plain || code != ktui::KeyCode.Up || draft.text.len > 0 { return false; }
        if last >= 0 { recall_prompt(chat, draft, last); }
    } else if (plain && code == ktui::KeyCode.Esc) || (ctrl && code.is_char('c')) {
        recall_prompt(chat, draft, -1);
    } else if plain && (code == ktui::KeyCode.Enter || code == ktui::KeyCode.Tab) {
        draft.recall = -1;
    } else if (plain && code == ktui::KeyCode.Up) || (ctrl && (code.is_char('p') || code.is_char('k'))) {
        recall_prompt(chat, draft, max(0, draft.recall - 1));
    } else if (plain && code == ktui::KeyCode.Down) || (ctrl && (code.is_char('n') || code.is_char('j'))) {
        recall_prompt(chat, draft, if draft.recall == last { -1 } else { draft.recall + 1 });
    } else if (plain && code == ktui::KeyCode.PageUp) || (ctrl && code.is_char('u')) {
        recall_prompt(chat, draft, max(0, draft.recall - 8));
    } else if (plain && code == ktui::KeyCode.PageDown) || (ctrl && code.is_char('d')) {
        recall_prompt(chat, draft, min(last, draft.recall + 8));
    } else {
        draft.recall = -1;
        return false;
    }
    return true;
}

// Store byte boundaries between messages, never a delimiter that could also be pasted.
fn queue_count(chat: const Chat&) -> i64 {
    return if chat.queued.len == 0 { 0 } else { chat.queue_breaks.len + 1 };
}

fn queue_report(chat: const Chat&) -> u8[>..] {
    let count = queue_count(chat);
    if count == 0 { return str("No queued prompts."); }
    var text: u8[>..] = [];
    for i in count {
        if i > 0 { text.push('\n'); }
        format(text, i + 1, ". ", queue_text(chat, i));
    }
    return text;
}

fn queue_text(chat: const Chat&, index: i64) -> const u8[:] {
    let start = if index == 0 { 0 } else { chat.queue_breaks[index - 1] };
    let end = if index == chat.queue_breaks.len { chat.queued.len } else { chat.queue_breaks[index] };
    return chat.queued[start..end];
}

fn queue_splice(chat: Chat&, index: i64, replace: bool, text: const u8[:]) {
    let count = queue_count(chat);
    if index == count {
        if count > 0 { chat.queue_breaks.push(chat.queued.len); }
        chat.queued.append(text);
        return;
    }
    let start = if index == 0 { 0 } else { chat.queue_breaks[index - 1] };
    let end = if replace { start + queue_text(chat, index).len } else { start };
    let suffix = str(chat.queued[end..]);
    while chat.queued.len > start { chat.queued.pop(); }
    chat.queued.append(text);
    chat.queued.append(suffix[..]);
    let delta = text.len - (end - start);
    if text.len == 0 && count > 1 {
        remove_at(chat.queue_breaks, min(index, count - 2));
    } else if !replace {
        chat.queue_breaks.push(0);
        var pos = count - 1;
        while pos > index {
            chat.queue_breaks[pos] = chat.queue_breaks[pos - 1];
            pos--;
        }
        chat.queue_breaks[index] = start;
    }
    for i in chat.queue_breaks.len {
        if i >= index { chat.queue_breaks[i] += delta; }
    }
}

fn queue_remove(chat: Chat&, index: i64) {
    queue_splice(chat, index, true, "");
    if chat.queued.len == 0 {
        chat.queue_paused = false;
        chat.queue_mode = .Composer;
        chat.queue_index = 0;
    } else if chat.queue_index > index || chat.queue_index == queue_count(chat) {
        chat.queue_index--;
    }
}

fn queue_hint(chat: const Chat&) -> u8[>..] {
    if chat.note.len > 0 { return str(chat.note[..]); }
    if chat.interjection.len > 0 { return str("Sending now"); }
    if chat.queue_mode == .Editing {
        return str("Editing queued #", chat.queue_index + 1, "   Enter:save   Esc:cancel");
    }
    if chat.queue_mode == .Selected { return str("e:edit   x:delete   J/K:move   Ctrl+Enter:send now   Esc:back"); }
    if chat.queue_paused { return str("Queue paused   ↑ edit follow-up"); }
    if chat.queued.len > 0 { return str(queue_count(chat), " queued   ↑ select follow-up"); }
    return str("");
}

fn render_queue(frame: ktui::Frame&, chat: const Chat&, y: i64, rows: i64) {
    let w = frame.area().width as i64;
    let start = if chat.queue_mode == .Composer { 0 } else { max(0, chat.queue_index + 1 - rows) };
    for row in rows {
        let index = start + row;
        let selected = chat.queue_mode != .Composer && chat.queue_index == index;
        let text = queue_text(chat, index);
        let style = if selected { gray(245).bold() } else { gray(200) };
        let prefix = str(if selected { "› #" } else { "  #" }, index + 1, " ");
        let x = frame.buffer.set_stringn(1, y + row, prefix, w - 2, style);
        frame.buffer.set_stringn(x, y + row, text[..line_end(text, 0)], w - x - 1, style);
    }
}

fn ready_followup(chat: const Chat&) -> bool {
    return !chat.queue_paused && chat.queue_mode != .Editing && chat.queued.len > 0 && chat.interjection.len == 0;
}

fn filter_rows(chat: Chat&) {
    if chat.search.kind == .Dashboard || chat.search.kind == .Resume {
        refresh_sessions(chat.search, chat.session_rows, chat.session_labels);
    } else { refresh_search(chat.search, chat.prompts, chat.entries, chat.history); }
}

fn handle_paste(chat: Chat&, draft: Editor&, text: const u8[:]) {
    chat.picker = PickerState { .. };
    chat.banner.clear();
    chat.note.clear();
    if chat.request_id.len == 0 && chat.help == .Feedback && !chat.report.browsing {
        if text.len > feedback::MAX_TEXT - draft.text.len || !edit_insert(draft, text) { chat.note = "Paste rejected"; }
        return;
    }
    if chat.request_id.len > 0 || chat.session_info || chat.help != .Closed { return; }
    if chat.search.kind != .Off || chat.search.browsing {
        if search_insert(chat.search, text) { filter_rows(chat); }
        return;
    }
    if chat.queue_mode == .Selected { chat.queue_mode = .Composer; }
    if !edit_insert(draft, text) { chat.note = "Paste rejected"; }
}

fn queue_key(chat: Chat&, draft: Editor&, key: ktui::KeyEvent) -> bool {
    let code = key.code;
    let plain = key.modifiers == 0;
    if chat.queue_mode == .Editing {
        if (plain && code == ktui::KeyCode.Esc) ||
            (draft.text.len == 0 && key.modifiers == ktui::CONTROL && code.is_char('c')) {
            draft.text.clear();
            draft.cursor = 0;
            chat.queue_mode = .Composer;
            return true;
        }
        return false;
    }
    if chat.interjection.len > 0 { return false; }
    if chat.queue_mode == .Composer && draft.text.len == 0 && chat.queued.len > 0 && plain && code == ktui::KeyCode.Up {
        if chat.queue_paused {
            // Failed delivery can only be retried by an explicit user submission.
            draft.text.append(queue_text(chat, chat.queue_index));
            draft.cursor = draft.text.len;
            draft.recall = -1;
            draft.preferred_col = -1;
            queue_remove(chat, chat.queue_index);
        } else {
            chat.queue_index = queue_count(chat) - 1;
            chat.queue_mode = .Selected;
        }
        return true;
    }
    if chat.queue_mode != .Selected { return false; }
    if key.modifiers == ktui::CONTROL && code == ktui::KeyCode.Enter { return false; }
    if (plain || key.modifiers == ktui::SHIFT) && (code.is_char('J') || code.is_char('K')) {
        let next = if code.is_char('J') { chat.queue_index + 1 } else { chat.queue_index - 1 };
        if next >= 0 && next < queue_count(chat) {
            let item = str(queue_text(chat, chat.queue_index));
            queue_remove(chat, chat.queue_index);
            queue_splice(chat, next, false, item);
            chat.queue_index = next;
        }
        return true;
    }
    if plain && (code == ktui::KeyCode.Up || code.is_char('k')) {
        chat.queue_index = max(0, chat.queue_index - 1);
        return true;
    }
    if plain && (code == ktui::KeyCode.Down || code.is_char('j')) {
        if chat.queue_index + 1 < queue_count(chat) { chat.queue_index++; }
        else { chat.queue_mode = .Composer; }
        return true;
    }
    if plain && (code == ktui::KeyCode.Delete || code == ktui::KeyCode.Backspace || code.is_char('x')) {
        queue_remove(chat, chat.queue_index);
        return true;
    }
    chat.queue_mode = .Composer;
    if !plain { return false; }
    if code.is_char('e') || code == ktui::KeyCode.Enter {
        // Keep the original until Enter commits the edit, so Esc can discard it.
        draft.text.append(queue_text(chat, chat.queue_index));
        draft.cursor = draft.text.len;
        draft.preferred_col = -1;
        draft.recall = -1;
        chat.queue_mode = .Editing;
        return true;
    }
    return code == ktui::KeyCode.Esc;
}

fn vim_key(chat: Chat&, draft: Editor&, key: ktui::KeyEvent) -> bool {
    let code = key.code;
    if !chat.vim || chat.queue_mode != .Composer || draft.recall >= 0 { return false; }
    if code == ktui::KeyCode.Esc {
        chat.normal = true;
        chat.note = "Vim normal   i insert   j/k scroll   h/l block   y yank";
        return true;
    }
    if !chat.normal || (key.modifiers != 0 && key.modifiers != ktui::SHIFT) { return false; }
    if code.is_char('/') && draft.text.len == 0 { chat.normal = false; return false; }
    if code.is_char('i') || code.is_char('a') {
        chat.normal = false;
        if code.is_char('a') { edit_right(draft); }
        chat.note = "Vim insert   Esc normal";
    } else if code.is_char('j') { chat.scroll = max(0, chat.scroll - 1); }
    else if code.is_char('k') { chat.scroll++; }
    else if code.is_char('g') { chat.scroll = 1000000000; }
    else if code.is_char('G') { chat.scroll = 0; }
    else if code.is_char('h') || code.is_char('l') {
        let step: i64 = if code.is_char('h') { -1 } else { 1 };
        var at = if chat.vim_index < 0 { chat.entries.len - 1 } else { chat.vim_index + step };
        while at >= 0 && at < chat.entries.len && chat.entries[at].elapsed >= 0 { at += step; }
        if at >= 0 && at < chat.entries.len {
            chat.vim_index = at;
            chat.transcript.jump_to = at;
            chat.transcript.jump_offset = 0;
            chat.scroll = 0;
            chat.note = "Vim normal   y yank selected block";
        }
    } else if code.is_char('y') || code.is_char('Y') {
        var at = if chat.vim_index < 0 { chat.entries.len - 1 } else { chat.vim_index };
        while at >= 0 && chat.entries[at].elapsed >= 0 { at--; }
        if at < 0 { chat.note = "Nothing to yank"; return true; }
        let selected = chat.entries[at];
        let text = if code.is_char('Y') { chat.history[..] } else { chat.history[selected.start..selected.end] };
        if text.len > 4194304 { chat.note = "Selection exceeds the paste limit"; return true; }
        draft.killed.clear();
        draft.killed.append(text);
        chat.note = "Yanked   i then Ctrl+y to paste";
    } else if code == ktui::KeyCode.PageUp || code == ktui::KeyCode.PageDown { return false; }
    else { chat.note = "Vim normal   i insert   Esc normal   / commands"; }
    return true;
}

fn handle_key(chat: Chat&, client: acpclient::Client&, draft: Editor&, key: ktui::KeyEvent) -> bool {
    let code = key.code;
    let ctrl = (key.modifiers & ktui::CONTROL) != 0;
    let pressed = key.kind == ktui::KeyEventKind.Press;
    chat.note.clear();
    chat.banner.clear();
    if chat.request_id.len == 0 {
        if chat.search.kind != .Off || chat.search.browsing {
            if pressed && (code == ktui::KeyCode.Esc || (ctrl && code.is_char('c')) ||
                    (chat.search.kind == .Find && code == ktui::KeyCode.Enter && chat.search.query.len == 0)) {
                if chat.search.kind == .Find { chat.scroll = chat.search.saved_scroll; }
                chat.search = Search { .. };
            } else if chat.search.browsing && code.is_char('i') {
                chat.search = Search { .. };
            } else if pressed && code == ktui::KeyCode.Enter && chat.search.kind == .Find {
                if chat.search.hits.len == 0 { return true; }
                let hit = chat.search.hits[chat.search.selected];
                chat.transcript.jump_to = hit.entry;
                chat.transcript.jump_offset = hit.offset;
                chat.search.kind = .Off;
                chat.search.browsing = true;
            } else if pressed && code == ktui::KeyCode.Enter && !chat.search.browsing {
                if chat.search.hits.len == 0 { return true; }
                let hit = chat.search.hits[chat.search.selected];
                if chat.search.kind == .Dashboard || chat.search.kind == .Resume {
                    let id = chat.session_rows[hit.entry].id[..];
                    if id == client.session[..] { chat.note = "Already in this session"; }
                    else if client.active || chat.queued.len > 0 { chat.note = "Finish queued work before switching sessions"; }
                    else {
                        chat.resume_id = str(id);
                        chat.new_session = true;
                        chat.done = true;
                    }
                } else if chat.search.kind == .History {
                    recall_prompt(chat, draft, hit.entry);
                    draft.recall = -1;
                } else if chat.mode == .Fullscreen {
                    chat.transcript.jump_to = hit.entry;
                    chat.transcript.jump_offset = hit.offset;
                    chat.scroll = 0;
                    chat.note = "Selected message   PgDn for newer messages";
                } else {
                    chat.match_text = str(chat.history[hit.start..hit.end]);
                    chat.help = .Match;
                    chat.help_scroll = 0;
                }
                chat.search = Search { .. };
            } else if search_edit(chat.search, key) {
                filter_rows(chat);
            }
            return true;
        }
        if pressed && key.modifiers == ktui::CONTROL && code.is_char('r') &&
           chat.help == .Closed && !chat.session_info && chat.queue_mode == .Composer {
            chat.search = Search { kind: SearchKind.History, .. };
            refresh_search(chat.search, chat.prompts, chat.entries, chat.history);
            return true;
        }
        if chat.session_info {
            if code == ktui::KeyCode.Esc || (ctrl && code.is_char('c')) { chat.session_info = false; }
            return true;
        }
        if chat.help == .Feedback {
            if report_key(chat.report, draft, chat.workspace, client.session, chat.note, key) {
                chat.help = .Closed;
                chat.report = Report { .. };
                reset_report_editor(draft);
            }
            return true;
        }
        if chat.help == .WorkflowRuns && pressed && key.modifiers == 0 {
            let count = client.workflow_rows.len;
            if code == ktui::KeyCode.Tab { return true; }
            if count > 0 && (code == ktui::KeyCode.Up || code == ktui::KeyCode.Down) {
                chat.selected_run = (chat.selected_run + count + (if code == ktui::KeyCode.Down { 1 } else { -1 })) % count;
                chat.help_scroll = 0;
                workflow_panel(chat, client);
                return true;
            }
            let action = if code.is_char('p') { "pause" } else if code.is_char('r') { "resume" }
                else if code.is_char('x') { "stop" } else if code.is_char('s') && chat.save_run { "save" } else { "" };
            if action.len > 0 && count > 0 && !client.active && client.operation.id == 0 {
                let request = str("/workflow ", action, " ", client.workflow_rows[chat.selected_run].handle[..]);
                chat.help = .Closed;
                return submit(chat, client, request);
            }
        }
        if chat.help == .Rewind {
            if !pressed { return true; }
            if code == ktui::KeyCode.Esc || (ctrl && code.is_char('c')) {
                chat.help = .Closed;
                chat.note = "Rewind cancelled";
                return true;
            }
            if code == ktui::KeyCode.Up { client.lineage.selected = max(0, client.lineage.selected - 1); }
            else if code == ktui::KeyCode.Down {
                client.lineage.selected = min(client.lineage.turns.len - 2, client.lineage.selected + 1);
            } else if key.modifiers == 0 && code == ktui::KeyCode.Enter {
                let work = str(chat.workspace[..]);
                return begin_operation(chat, client, .Prefix, work);
            }
            chat.operation_text = rewind_choice(client.lineage);
            return true;
        }
        if chat.help == .Roles && pressed && (code == ktui::KeyCode.Tab || code == ktui::KeyCode.BackTab || code.is_char('r')) {
            if !code.is_char('r') { chat.definition.persona = !chat.definition.persona; }
            chat.operation_text = role_list(chat.workspace, chat.active_agent, chat.definition.persona);
            chat.help_scroll = 0;
            return true;
        }
        if chat.help == .RoleConfirm && pressed {
            if key.modifiers == 0 && code.is_char('y') {
                chat.help = .Closed;
                if chat.definition.action == .Use {
                    if !definition_current(chat.workspace, chat.definition) { chat.note = "Definition changed. Nothing saved."; return true; }
                    chat.switch_agent = true;
                    chat.new_session = true;
                    chat.resume_id = str(client.session[..]);
                    chat.done = true;
                } else { chat.note = persist_definition(chat.workspace, chat.definition); }
                return true;
            }
            if code == ktui::KeyCode.Tab { return true; }
            if code.is_char('n') { chat.help = .Closed; return true; }
        }
        if chat.help == .Share && pressed {
            if key.modifiers == 0 && code.is_char('y') && chat.share_revision.len > 0 {
                var link: u8[>..] = [];
                let error = localcmd::publish(client.session, chat.workspace, chat.share_revision, link);
                chat.share_revision.clear();
                chat.operation_text = if error.len > 0 { str(error) } else { str("Share link\n", link[..]) };
                chat.help_scroll = 0;
                return true;
            }
            if code == ktui::KeyCode.Tab { return true; }
            if code.is_char('n') { chat.help = .Closed; return true; }
        }
        if chat.help == .Init && pressed {
            if key.modifiers == 0 && code.is_char('y') {
                chat.note = publish_overview(chat.workspace, chat.operation_text);
                chat.help = .Closed;
                return true;
            }
            if code == ktui::KeyCode.Tab { return true; }
            if code.is_char('n') { chat.help = .Closed; return true; }
        }
        if (chat.help == .Providers || chat.help == .ImportClaude) && pressed {
            if code == ktui::KeyCode.Tab { return true; }
            if chat.help == .Providers && key.modifiers == 0 && code.is_char('e') {
                chat.help = .Closed;
                chat.external = .Configuration;
                return true;
            }
            if chat.help == .ImportClaude && key.modifiers == 0 && code.is_char('y') && chat.config_addition.len > 0 {
                chat.note = confirm_import(chat.workspace, chat.config_revision, chat.config_addition);
                chat.config_addition.clear();
                chat.config_revision.clear();
                chat.help = .Closed;
                return true;
            }
        }
        if chat.help == .Confirm && pressed {
            if key.modifiers == 0 && code.is_char('y') { return begin_operation(chat, client, chat.operation); }
            if code == ktui::KeyCode.Esc || code.is_char('n') || (ctrl && code.is_char('c')) {
                chat.help = .Closed;
                chat.operation = .None;
                chat.note = "Operation cancelled";
            }
            if code != ktui::KeyCode.PageDown && code != ktui::KeyCode.PageUp &&
               code != ktui::KeyCode.Up && code != ktui::KeyCode.Down { return true; }
        }
        if chat.help == .Operation && pressed {
            if acpclient::topic(chat.operation).len > 0 && client.operation.id == 0 {
                let backward = code == ktui::KeyCode.Left || code == ktui::KeyCode.BackTab ||
                    (code == ktui::KeyCode.Tab && key.modifiers == ktui::SHIFT);
                if backward || code == ktui::KeyCode.Tab || code == ktui::KeyCode.Right {
                    let tab = catalog_tab(chat.operation, backward);
                    return begin_operation(chat, client, tab);
                }
                if key.modifiers == 0 && code.is_char('r') {
                    let tab = chat.operation;
                    return begin_operation(chat, client, tab);
                }
            }
            if code == ktui::KeyCode.Tab { return true; }
            if code == ktui::KeyCode.Esc || (ctrl && code.is_char('c')) {
                if client.operation.id != 0 && !acpclient::side(client.operation.kind) {
                    if ctrl { chat.done = true; }
                    return true;
                }
                chat.help = .Closed;
                return acpclient::cancel_question(client);
            }
        }
        if chat.help == .Voice { voice_key(chat.dictation, key); return true; }
        if chat.help == .Closed && !chat.session_info && voice_shortcut(key) {
            return submit(chat, client, "/voice");
        }
        if chat.help == .Login {
            let signed_in = chat.login.flow.status == .SignedIn;
            if login_key(chat.login, key) {
                if chat.require_login && !signed_in { chat.done = true; }
                chat.require_login = false;
                chat.help = .Closed;
            }
            return true;
        }
        if chat.help == .Privacy {
            if privacy_key(chat.retention, key) { chat.help = .Closed; }
            return true;
        }
        if chat.help == .Settings || chat.help == .Theme { settings_key(chat, key); return true; }
        if chat.help != .Closed {
            if pressed && (code == ktui::KeyCode.Esc || (ctrl && code.is_char('c'))) { chat.help = .Closed; }
            else if pressed && code == ktui::KeyCode.Tab {
                chat.help = if chat.help == .Commands { HelpPage.Shortcuts } else { HelpPage.Commands };
                chat.help_scroll = 0;
            } else if code == ktui::KeyCode.Up { chat.help_scroll = max(0, chat.help_scroll - 1); }
            else if code == ktui::KeyCode.Down { chat.help_scroll++; }
            else if code == ktui::KeyCode.PageUp { chat.help_scroll = max(0, chat.help_scroll - 5); }
            else if code == ktui::KeyCode.PageDown { chat.help_scroll += 5; }
            return true;
        }
        if pressed && key.modifiers == ktui::CONTROL && !client.active &&
            draft.recall < 0 && chat.queue_mode == .Composer && (code.is_char('p') || code.is_char('x')) {
            chat.help = if code.is_char('p') { HelpPage.Commands } else { HelpPage.Shortcuts };
            chat.help_scroll = 0;
            return true;
        }
        if chat.queue_mode == .Composer && pressed && (code == ktui::KeyCode.BackTab ||
                (code == ktui::KeyCode.Tab && key.modifiers == ktui::SHIFT)) {
            return mode_switch(chat, client, posture::cycle(posture::resolve(), client.mode));
        }
        if chat.queue_mode == .Composer && file_key(chat.files, draft, key) { return true; }
        if !client.active && chat.queue_mode == .Composer && picker_key(chat.picker, client, draft, key) { return true; }
        if chat.home && pressed && code == ktui::KeyCode.Esc { chat.home = false; return true; }
        if vim_key(chat, draft, key) { return true; }
        if queue_key(chat, draft, key) { return true; }
        if chat.queue_mode == .Composer && browse_prompt(chat, draft, key) { return true; }
    }
    if code != ktui::KeyCode.Up && code != ktui::KeyCode.Down { draft.preferred_col = -1; }
    if ctrl && (code.is_char('c') || code.is_char('d') || (!client.active && code.is_char('q'))) {
        if !pressed { return true; }
        if code.is_char('c') && draft.text.len > 0 {
            draft.text.clear();
            draft.cursor = 0;
            return true;
        }
        if client.active {
            if chat.stopping { return true; }
            chat.request_id.clear();
            chat.permission.clear();
            chat.stopping = true;
            return acpclient::cancel(client);
        }
        chat.done = true;
    } else if code == ktui::KeyCode.PageUp { chat.scroll += 10; }
    else if code == ktui::KeyCode.PageDown { chat.scroll = max(0, chat.scroll - 10); }
    else if chat.request_id.len > 0 {
        let number = permission_number(key, client.options.len);
        let index = if number >= 0 { number } else { chat.choice };
        if code == ktui::KeyCode.Up || (key.modifiers == 0 && code.is_char('k')) {
            chat.choice = max(0, chat.choice - 1);
        } else if code == ktui::KeyCode.Down || (key.modifiers == 0 && code.is_char('j')) {
            chat.choice = min(client.options.len - 1, chat.choice + 1);
        } else if code == ktui::KeyCode.Tab && client.options.len > 0 {
            chat.choice = (chat.choice + 1) % client.options.len;
        } else if pressed && (number >= 0 || code == ktui::KeyCode.Esc || (code == ktui::KeyCode.Enter && index >= 0)) {
            let sent = if code == ktui::KeyCode.Esc { acpclient::dismiss(client, chat.request_id) }
                else { acpclient::select_option(client, chat.request_id, index) };
            if !sent { return false; }
            chat.request_id.clear();
            chat.permission.clear();
            chat.scroll = 0;
        }
    } else if pressed && code == ktui::KeyCode.Esc && client.active && !chat.stopping {
        chat.note = "Press Ctrl+c to cancel the turn";
    } else if pressed && key.modifiers == 0 && predicted(client, draft) &&
        (code == ktui::KeyCode.Right || code == ktui::KeyCode.Tab || code == ktui::KeyCode.Esc) {
        if code != ktui::KeyCode.Esc && !edit_insert(draft, client.suggestion[draft.cursor..]) { chat.note = "Input rejected"; }
        client.suggestion.clear();
    } else if code == ktui::KeyCode.Enter && pressed {
        let shifted = (key.modifiers & ktui::SHIFT) != 0;
        let multiline = chat.transcript.multiline;
        let command = starts_with(trim(draft.text[..]), "/");
        if (key.modifiers & ktui::ALT) != 0 || (shifted && !multiline) ||
            (multiline && !shifted && !ctrl && !command) {
            if !edit_insert(draft, "\n") { chat.note = "Input limit reached"; }
        } else if chat.queue_mode == .Editing && (!ctrl || !client.active) {
            if trim(draft.text[..]).len == 0 || starts_with(trim(draft.text[..]), "/") {
                chat.note = "Enter a message to save this follow-up";
            } else {
                queue_splice(chat, chat.queue_index, true, draft.text[..]);
                chat.queue_mode = .Composer;
                draft.text.clear();
                draft.cursor = 0;
            }
        } else if client.active && !ctrl && chat.queue_mode == .Composer &&
            (trim(draft.text[..]) == "/queue" || trim(draft.text[..]) == "/context" ||
             starts_with(trim(draft.text[..]), "/btw ")) {
            if !submit(chat, client, draft.text) { return false; }
            draft.text.clear();
            draft.cursor = 0;
        } else if client.active && !ctrl && chat.queue_mode == .Composer && exit_command(trim(draft.text[..])) {
            // The last text can reach the screen before ACP finishes the turn.
            chat.done = true;
        } else if client.active {
            let editing = chat.queue_mode == .Editing;
            let force = !editing && trim(draft.text[..]).len == 0 && ready_followup(chat);
            let index = if chat.queue_mode == .Composer { 0 } else { chat.queue_index };
            let message = if force { queue_text(chat, index) } else { draft.text[..] };
            if chat.stopping || chat.mode != .Fullscreen || starts_with(trim(message), "/") {
                chat.note = "Wait for the current turn or press Ctrl+c to cancel";
            } else if chat.interjection.len > 0 { chat.note = "Waiting for delivery"; }
            else if trim(message).len > 0 {
                if ctrl || force {
                    let sent = if editing { acpclient::interject(client, message) }
                        else { acpclient::send_now(client, message) };
                    if !sent {
                        if client.error.len > 0 { return false; }
                        chat.note = "Cannot send now";
                        return true;
                    }
                    chat.interjection.append(message);
                    chat.interjection_index = index;
                    if force || editing { queue_remove(chat, index); }
                    chat.queue_mode = .Composer;
                } else { queue_splice(chat, queue_count(chat), false, draft.text[..]); }
                draft.text.clear();
                draft.cursor = 0;
            }
        }
        else if !ctrl && trim(draft.text[..]).len > 0 {
            if client.change_id != 0 && !exit_command(trim(draft.text[..])) {
                chat.note = "Setting change in progress";
                return true;
            }
            chat.picker = PickerState { .. };
            if client.paired && client.aster && starts_with(trim(draft.text[..]), "/loop ") &&
               advertised(client.available_commands, "loop") {
                let arg = str(trim(trim(draft.text[..])[6..]));
                let verb, _, _ = split_once(arg, ' ');
                let seconds, _ = recurring::parse(arg);
                if seconds == 0 && arg[..] != "list" && arg[..] != "status" && verb != "cancel" && verb != "stop" {
                    chat.note = "How often? Add an interval, e.g. 5m or 1 hour.";
                    draft.text = str("/loop ", arg[..], " every ");
                    draft.cursor = draft.text.len;
                    return true;
                }
            }
            if !submit(chat, client, draft.text) { return false; }
            if chat.help == .Feedback {
                reset_report_editor(draft);
                edit_insert(draft, chat.next_draft);
                chat.next_draft.clear();
                return true;
            }
            if client.active { chat.queue_paused = false; }
            draft.text.clear();
            draft.cursor = 0;
        }
    } else { editor_key(draft, key, chat.note); }
    return true;
}

fn render_chat(frame: ktui::Frame&, chat: Chat&, client: const acpclient::Client&, draft: const Editor&) {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    let top = area.y as i64;
    let bottom = top + h;
    if w < 5 || h < 4 { frame.render_widget("Aster"); return; }
    let title = str("Aster  ", model_caption(client)[..]);
    frame.render_widget(ktui::styled_line(title, ktui::style().bold()), ktui::rect(0, top, w, 1));
    let pending = chat.request_id.len > 0;
    var options: u8[>..] = [];
    if pending {
        for option, i in client.options {
            format(options, if chat.choice == i { "› " } else { "  " }, i + 1, ". ", option.name[..], "\n");
        }
    }
    let first_byte = if chat.mode == .Minimal { chat.committed } else { 0 };
    let pane = ktui::paragraph(if pending { chat.permission[..] } else { chat.history[first_byte..] }).with_wrap();
    let browsing = !pending && draft.recall >= 0;
    let lines = min(h - 3, if pending { client.options.len } else if browsing { 1 + min(8, chat.prompts.len) } else { 1 });
    let space = h - lines - 2;
    let last = max(0, pane.line_count(w) - space);
    chat.scroll = min(chat.scroll, last);
    frame.render_widget(pane.with_scroll(0, min(65535, last - chat.scroll)), ktui::rect(0, top + 1, w, space));
    if pending {
        let first = max(0, chat.choice + 1 - lines);
        frame.render_widget(ktui::paragraph(options).with_scroll(0, first), ktui::rect(0, bottom - lines - 1, w, lines));
        let hint = str("1/", min(9, client.options.len), ":select   ",
            if client.options.len > 1 { "Tab:next option   " } else { "" }, "↑↓ choose   Enter confirm   Esc dismiss");
        frame.render_widget(hint[..], ktui::rect(0, bottom - 1, w, 1));
        return;
    }
    if browsing {
        let start = min(draft.recall, chat.prompts.len - (lines - 1));
        for i in (lines - 1) {
            let selected = start + i == draft.recall;
            let y = bottom - lines - 1 + i;
            let prompt = prompt_text(chat, start + i);
            let style = if selected { gray(245).bold() } else { gray(127) };
            if selected { frame.buffer.set_string(0, y, "› ", style); }
            frame.buffer.set_stringn(2, y, prompt[..line_end(prompt, 0)], w - 2, style);
        }
    }
    let hint = if browsing { "↑↓ history   Enter/Tab accept   Esc cancel" }
        else if chat.note.len > 0 { chat.note[..] } else if chat.stopping { "Cancelling…" }
        else if client.active { "Working…   Ctrl+c cancel" } else if chat.transcript.multiline { "Shift+Enter send   Ctrl+C exit" }
        else { "Enter send   Ctrl+C exit" };
    frame.render_widget(ktui::styled_line(hint, ktui::styled(ktui::Color.DarkGray)), ktui::rect(0, bottom - 1, w, 1));
    var start = line_start(draft.text, draft.cursor);
    var cells = ktui::string_width(draft.text[start..draft.cursor]);
    while cells >= w - 2 && start < draft.cursor {
        let next, width = ktui::next_grapheme(draft.text, start);
        cells -= width;
        start = next;
    }
    frame.render_widget("› ", ktui::rect(0, bottom - 2, 2, 1));
    frame.render_widget(ktui::paragraph(draft.text[start..]), ktui::rect(2, bottom - 2, w - 2, 1));
    if predicted(client, draft) {
        frame.buffer.set_stringn(2 + cells, bottom - 2, client.suggestion[draft.cursor..], w - 2 - cells, gray(108));
    }
    frame.set_cursor_position(ktui::Position { x: (cells + 2) as u16, y: (bottom - 2) as u16 });
}

fn workflow_panel(chat: Chat&, client: const acpclient::Client&) {
    let rows = client.workflow_rows[..];
    chat.save_run = false;
    chat.operation_text.clear();
    if rows.len == 0 {
        chat.operation_text.append("No workflow runs in this session.\nLaunch a saved workflow with /workflow <name>.");
        return;
    }
    let at = min(chat.selected_run, rows.len - 1);
    chat.selected_run = at;
    chat.save_run = rows[at].can_save;
    format(chat.operation_text, at + 1, " of ", rows.len, "   ", rows[at].handle[..], "\n",
        rows[at].summary[..], "\n\nSession runs\n");
    for row, i in rows {
        let status, _, _ = split_once(row.summary[..], ' ');
        format(chat.operation_text, if i == at { "> " } else { "  " }, row.handle[..], "  ", status, "\n");
    }
}
