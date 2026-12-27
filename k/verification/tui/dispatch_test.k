import std;
import ktui;
import aster_tui;
import aster_acp_client;
import aster_cli.mcp_config;
import aster_cli.feedback;
import aster_cli.privacy;
import aster_cli.options;
import aster_cli.preferences;
import aster_cli.permission_mode;
import aster_core.definitions;
import aster_core.recurring;
import aster_core.workflow;
import aster_core.media_tools;
import aster_core.capability;
import json;

fn test_draft_precedes_interrupt_and_escape_is_only_a_reminder() {
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    var client = acpclient::Client { active: true, .. };
    let cancel = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'c' }, modifiers: ktui::CONTROL, .. };
    let escape = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::edit_insert(draft, "hello 界"));
    assert(tui::handle_key(chat, client, draft, cancel));
    assert(draft.text.len == 0 && draft.cursor == 0 && client.active && !chat.stopping && !chat.done);
    assert(tui::handle_key(chat, client, draft, escape));
    assert(chat.note[..] == "Press Ctrl+c to cancel the turn" && client.active && !chat.stopping);
    client.active = false;
    assert(tui::edit_insert(draft, "again"));
    assert(tui::handle_key(chat, client, draft, cancel));
    assert(!chat.done && draft.text.len == 0);
}

fn test_slash_dispatch_respects_local_ownership_and_session_advertisements() {
    let catalog = """[{"name":"clear"},{"name":"model"},{"name":"tools"},{"name":"goal"},{"name":"mcp"}]""";
    for command in ["tools", "goal", "mcp"] {
        assert(tui::agent_command(catalog, command));
        assert(!tui::agent_command("[]", command));
        assert(!tui::agent_command("invalid", command));
    }
    for text in [" /model private/project", "/clear extra", "/goalx", "/m private", "/LOGIN", "　/login", "/model　x/y", "/new\nhello", "/"] {
        var chat = tui::Chat { .. };
        var client = acpclient::Client { .. };
        client.available_commands = str(catalog);
        assert(tui::submit(chat, client, text));
        assert(chat.note.len > 0 && !chat.done && !client.active && chat.history.len == 0);
    }
    for text in ["/clear", " /new "] {
        var chat = tui::Chat { .. };
        var client = acpclient::Client { .. };
        client.available_commands = str(catalog);
        assert(tui::submit(chat, client, text));
        assert(chat.done && chat.new_session && !client.active && chat.history.len == 0);
    }
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    assert(tui::submit(chat, client, "/minimal") && chat.mode == .Minimal);
    assert(tui::submit(chat, client, "/full") && chat.mode == .Fullscreen);
    assert(tui::submit(chat, client, "/quit") && chat.done && !chat.new_session);
}

fn test_mcps_requires_the_advertised_mcp_command_and_no_arguments() {
    let catalog = """[{"name":"mcp"}]""";
    assert(tui::agent_request(catalog, "mcps", "")[..] == "/mcp");
    assert(tui::agent_request(catalog, "mcp", "")[..] == "/mcp");
    assert(tui::agent_request("""[{"name":"mcps"}]""", "mcps", "").len == 0);
    assert(tui::agent_request("[]", "mcps", "").len == 0);
    for text in ["/mcps add server", "/mcps delete server", "/queue clear"] {
        var client = acpclient::Client { .. };
        client.available_commands = str(catalog);
        var chat = tui::Chat { .. };
        assert(tui::submit(chat, client, text) && chat.help == .Closed && chat.note.len > 0);
        assert(!client.active && chat.history.len == 0);
    }
}

fn test_queue_panel_preserves_running_prompt_and_all_waiting_messages() {
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    var client = acpclient::Client { request: 9, .. };
    var chat = tui::Chat { help_scroll: 10, .. };
    var draft = tui::Editor { .. };
    assert(tui::submit(chat, client, "/queue") && chat.help == .Queue && chat.help_scroll == 0);
    assert(tui::queue_report(chat)[..] == "No queued prompts.");
    assert(tui::handle_key(chat, client, draft, esc) && chat.help == .Closed);
    client.active = true;
    for i in 5 {
        let text = if i == 0 { "first" } else if i == 1 { "排队\nsecond" } else if i == 2 { "third" }
            else if i == 3 { "fourth" } else { " /queue " };
        tui::handle_paste(chat, draft, text);
        assert(tui::handle_key(chat, client, draft, enter));
        assert(draft.text.len == 0 && draft.cursor == 0);
    }
    assert(chat.help == .Queue && client.active && client.request == 9 && chat.history.len == 0);
    let expected = "1. first\n2. 排队\nsecond\n3. third\n4. fourth";
    assert(tui::queue_report(chat)[..] == expected && tui::queue_count(chat) == 4);
    tui::handle_paste(chat, draft, "do not queue");
    assert(tui::handle_key(chat, client, draft, enter) && draft.text.len == 0);
    assert(tui::handle_key(chat, client, draft, esc) && chat.help == .Closed);
    assert(client.active && client.request == 9 && !chat.done && !chat.stopping && tui::ready_followup(chat));
    assert(tui::queue_report(chat)[..] == expected && chat.queue_mode == .Composer);
}

fn test_session_queries_route_only_read_only_forms_to_advertised_commands() {
    let catalog = """[{"name":"cost"},{"name":"tasks"},{"name":"memory"},{"name":"flush"},{"name":"dream"}]""";
    for command in ["cost", "usage"] {
        assert(tui::agent_request(catalog, command, "")[..] == "/cost");
        assert(tui::agent_request(catalog, command, "show")[..] == "/cost");
        assert(tui::agent_request("[]", command, "show").len == 0);
    }
    for command in ["memory", "mem"] {
        assert(tui::agent_request(catalog, command, "")[..] == "/memory");
        assert(tui::agent_request(catalog, command, "list")[..] == "/memory list");
        assert(tui::agent_request(catalog, command, "list 项目 A")[..] == "/memory list 项目 A");
        assert(tui::agent_request("invalid", command, "list").len == 0);
    }
    assert(tui::agent_request(catalog, "tasks", "")[..] == "/tasks");
    let aliases = """[{"name":"usage"},{"name":"mem"}]""";
    assert(tui::agent_request(aliases, "usage", "").len == 0);
    assert(tui::agent_request(aliases, "mem", "").len == 0);
    var query = str("list ");
    for i in 1024 { query.push('x'); }
    assert(tui::agent_request(catalog, "memory", query).len > 0);
    query.push('x');
    assert(tui::agent_request(catalog, "memory", query).len == 0);
    for text in ["/usage manage", "/cost show now", "/tasks stop unconfirmed", "/tasks　stop",
                 "/memory delete id rev", "/mem read id", "/memory next cursor", "/mem list\ndelete id rev",
                 "/flush", "/dream", "　/usage"] {
        var chat = tui::Chat { .. };
        var client = acpclient::Client { .. };
        client.available_commands = str(catalog);
        assert(tui::submit(chat, client, text));
        assert(chat.note.len > 0 && !chat.done && !client.active && chat.history.len == 0);
    }
}

fn test_paired_memory_listing_storage_failure_keeps_session_and_rejects_unrelated_errors() {
    let failure = """{"jsonrpc":"2.0","id":7,"error":{"code":-32602,"message":"Invalid params","data":"failed: Cannot read the durable memory collection safely."}}""";
    var client = acpclient::Client { kind: .Prompt, interactive: true, paired: true, aster: true, session: "same",
        request: 7, memory_list_request: 7, active: true, .. };
    var chat = tui::Chat { .. };
    let status = acpclient::dispatch(client, failure);
    assert(status == 6 && !client.active && client.error.len == 0 && client.memory_list_request == 0);
    assert(tui::apply_update(chat, client, failure, status));
    assert(!chat.done && find(chat.history, "Memory list failed.") >= 0 && client.session[..] == "same");
    client.active = true;
    client.request = 8;
    let done = """{"jsonrpc":"2.0","id":8,"result":{"stopReason":"end_turn"}}""";
    assert(acpclient::dispatch(client, done) == 2 && client.session[..] == "same" && !client.active);
    for reply in [
        """{"jsonrpc":"2.0","id":8,"error":{"code":-32602,"message":"Invalid params","data":"busy: Memory owner is unavailable."}}""",
        """{"jsonrpc":"2.0","id":7,"error":{"code":-32602,"message":"Invalid params","data":"invalid: Invalid memory operation or arguments."}}""",
        """{"jsonrpc":"2.0","id":7,"error":{"code":-32603,"message":"Invalid params","data":"busy: Memory owner is unavailable."}}""",
        """{"jsonrpc":"2.0","id":7,"result":{},"error":{"code":-32602,"message":"Invalid params","data":"busy: Memory owner is unavailable."}}""",
    ] {
        var next = acpclient::Client { kind: .Prompt, interactive: true, paired: true, aster: true,
            request: 7, memory_list_request: 7, active: true, .. };
        assert(acpclient::dispatch(next, reply) == -1);
    }
    for external in [true, false] {
        var next = acpclient::Client { kind: .Prompt, interactive: true, paired: !external, aster: true,
            request: 7, memory_list_request: if external { 7 } else { 0 }, active: true, .. };
        assert(acpclient::dispatch(next, failure) == -1);
    }
}

fn test_suggestion_only_applies_to_the_original_idle_turn() {
    var client = acpclient::Client { request: 2, suggestion_request: 2, .. };
    let reply = """{"jsonrpc":"2.0","id":2,"result":{"generation":2,"suggestion":"Next step?"}}""";
    assert(acpclient::dispatch(client, reply) == 1);
    var draft = tui::Editor { .. };
    var chat = tui::Chat { .. };
    assert(tui::edit_insert(draft, "Ne") && tui::predicted(client, draft));
    let accept = ktui::KeyEvent { code: ktui::KeyCode.Tab, .. };
    assert(tui::handle_key(chat, client, draft, accept));
    assert(draft.text[..] == "Next step?" && !tui::predicted(client, draft));
    client.suggestion_request = 2;
    client.request = 3;
    client.active = true;
    assert(acpclient::dispatch(client, reply) == 1);
    assert(client.suggestion.len == 0 && client.request == 3 && client.active);
}

fn test_history_recall_preserves_edits_permissions_and_suggestions() {
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    var client = acpclient::Client { .. };
    let up = ktui::KeyEvent { code: ktui::KeyCode.Up, .. };
    let down = ktui::KeyEvent { code: ktui::KeyCode.Down, .. };
    let accept = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    let del = ktui::KeyEvent { code: ktui::KeyCode.Delete, .. };
    let replay = """{"method":"session/update","params":{"update":{"sessionUpdate":"user_message_chunk","content":{"text":"old"}}}}""";
    assert(tui::apply_update(chat, client, replay, 1));
    tui::append_prompt(chat, "new\n界", true);
    tui::append_prompt(chat, " new\n界 ", true);
    assert(chat.prompts.len == 2);
    client.suggestion.append("new\n界 predicted");
    assert(tui::handle_key(chat, client, draft, up));
    assert(draft.text[..] == "new\n界" && draft.cursor == draft.text.len && !tui::predicted(client, draft));
    assert(tui::handle_key(chat, client, draft, up) && draft.text[..] == "old");
    assert(tui::handle_key(chat, client, draft, up) && draft.text[..] == "old");
    assert(tui::handle_key(chat, client, draft, down) && draft.text[..] == "new\n界");
    assert(tui::handle_key(chat, client, draft, down) && draft.text.len == 0 && tui::predicted(client, draft));
    assert(tui::handle_key(chat, client, draft, up));
    assert(tui::handle_key(chat, client, draft, esc) && draft.text.len == 0 && client.suggestion.len > 0);
    assert(tui::handle_key(chat, client, draft, up));
    assert(tui::handle_key(chat, client, draft, accept) && draft.recall < 0 && !client.active);
    assert(tui::handle_key(chat, client, draft, up) && draft.cursor == 2 && draft.text[..] == "new\n界");
    assert(tui::handle_key(chat, client, draft, del) && draft.text[..] == "ne\n界");
    assert(tui::prompt_text(chat, 1) == "new\n界");
    chat.request_id.append("ticket");
    client.options.push(acpclient::Option { .. });
    assert(tui::handle_key(chat, client, draft, down) && chat.choice == 0 && draft.cursor == 2);
    assert(tui::handle_key(chat, client, draft, del) && draft.text[..] == "ne\n界");
    for i in 201 { tui::append_prompt(chat, str(i), true); }
    assert(chat.prompts.len == 200 && tui::prompt_text(chat, 0) == "1" && tui::prompt_text(chat, 199) == "200");
}

fn test_model_listing_requires_ordered_displayable_ids_and_no_server_error() {
    var client = acpclient::Client { request: 2, kind: .Models, active: true, .. };
    let reply = """{"jsonrpc":"2.0","id":2,"result":{"error":null,"result":{"currentModelId":"second","availableModels":[{"modelId":"first"},{"modelId":"second"}]}}}""";
    assert(acpclient::dispatch(client, reply) == 2);
    assert(client.current_model[..] == "second" && client.model_ids[..] == "first\nsecond");
    for bad in [
        """{"error":"offline","result":{"currentModelId":"m","availableModels":[]}}""",
        """{"result":{"currentModelId":"m","availableModels":[{"modelId":"a\nb"}]}}""",
        """{"result":{"currentModelId":"m","availableModels":{}}}""",
    ] {
        var next = acpclient::Client { request: 2, kind: .Models, active: true, .. };
        assert(acpclient::dispatch(next, str("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":", bad, "}")) == -1);
        assert(next.model_ids.len == 0);
    }
}

fn test_interjection_acknowledges_once_without_finishing_the_prompt() {
    var client = acpclient::Client { active: true, kind: .Prompt, request: 8, interject_request: 9, .. };
    var chat = tui::Chat { .. };
    chat.interjection.append("edit 界");
    let ack = """{"jsonrpc":"2.0","id":9,"result":{"ok":true}}""";
    let delivered = acpclient::dispatch(client, ack);
    assert(delivered == 4 && client.active && client.request == 8 && client.interject_request == 0);
    assert(tui::apply_update(chat, client, ack, delivered));
    assert(chat.interjection.len == 0 && chat.prompts.len == 1 && tui::prompt_text(chat, 0) == "edit 界");
    assert(acpclient::dispatch(client, """{"jsonrpc":"2.0","id":8,"result":{"stopReason":"end_turn"}}""") == 2);
    assert(!client.active && acpclient::dispatch(client, ack) == -1);
}

fn test_rejected_interjection_can_only_be_resubmitted_by_the_user() {
    var client = acpclient::Client { active: true, kind: .Prompt, request: 8, interject_request: 9, .. };
    var chat = tui::Chat { .. };
    chat.interjection.append("retry");
    let nack = """{"jsonrpc":"2.0","id":9,"error":{"code":-32602,"message":"not active"}}""";
    let rejected = acpclient::dispatch(client, nack);
    assert(rejected == 5 && client.active && client.request == 8);
    assert(tui::apply_update(chat, client, nack, rejected));
    assert(chat.interjection.len == 0 && chat.prompts.len == 0 && chat.history.len == 0);
    let end = """{"jsonrpc":"2.0","id":8,"result":{"stopReason":"end_turn"}}""";
    assert(acpclient::dispatch(client, end) == 2 && tui::apply_update(chat, client, end, 2));
    assert(chat.queue_paused && chat.queued[..] == "retry");
    var draft = tui::Editor { .. };
    let up = ktui::KeyEvent { code: ktui::KeyCode.Up, .. };
    assert(tui::handle_key(chat, client, draft, up));
    assert(!chat.queue_paused && chat.queued.len == 0 && draft.text[..] == "retry");
}

fn test_queue_focus_and_edit_preserve_the_saved_copy() {
    var client = acpclient::Client { active: true, .. };
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    let up = ktui::KeyEvent { code: ktui::KeyCode.Up, .. };
    let edit = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'e' }, .. };
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::edit_insert(draft, "draft 界"));
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.queued[..] == "draft 界" && draft.text.len == 0 && tui::ready_followup(chat));
    assert(tui::handle_key(chat, client, draft, up));
    assert(chat.queue_mode == .Selected && draft.text.len == 0);
    assert(tui::handle_key(chat, client, draft, edit));
    assert(chat.queue_mode == .Editing && !tui::ready_followup(chat));
    assert(draft.text[..] == "draft 界" && draft.cursor == draft.text.len);
    tui::handle_paste(chat, draft, "-fix");
    assert(chat.queued[..] == "draft 界" && draft.text[..] == "draft 界-fix");
    assert(tui::handle_key(chat, client, draft, esc));
    assert(draft.text.len == 0 && chat.queue_mode == .Composer && chat.queued[..] == "draft 界");
    assert(tui::handle_key(chat, client, draft, up));
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.queue_mode == .Editing && !tui::ready_followup(chat));
    tui::edit_backspace(draft);
    assert(tui::edit_insert(draft, "edited"));
    client.active = false;
    assert(!tui::ready_followup(chat));
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.queued[..] == "draft edited" && draft.text.len == 0 && tui::ready_followup(chat));
}

fn test_queue_selection_yields_to_permissions_and_rejects_accidental_delivery() {
    var client = acpclient::Client { active: true, .. };
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    let up = ktui::KeyEvent { code: ktui::KeyCode.Up, .. };
    let del = ktui::KeyEvent { code: ktui::KeyCode.Delete, .. };
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    chat.queued.append("saved");
    assert(tui::handle_key(chat, client, draft, up));
    chat.request_id.append("permission");
    assert(tui::handle_key(chat, client, draft, del));
    assert(chat.queued[..] == "saved" && chat.queue_mode == .Selected);
    chat.request_id.clear();
    assert(tui::handle_key(chat, client, draft, enter));
    draft.text.clear();
    draft.cursor = 0;
    assert(tui::edit_insert(draft, "/clear"));
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.queued[..] == "saved" && !tui::ready_followup(chat) && !chat.new_session);
    let cancelled = """{"jsonrpc":"2.0","id":8,"result":{"stopReason":"cancelled"}}""";
    assert(tui::apply_update(chat, client, cancelled, 2));
    assert(chat.queue_paused && !tui::ready_followup(chat));
    assert(tui::handle_key(chat, client, draft, ktui::KeyEvent { code: ktui::KeyCode.Esc, .. }));
    assert(chat.queue_paused && !tui::ready_followup(chat) && chat.queued[..] == "saved");
    assert(tui::handle_key(chat, client, draft, up));
    assert(chat.queued.len == 0 && draft.text[..] == "saved" && !chat.queue_paused);
}

fn test_busy_exit_is_local_and_does_not_submit_a_queued_prompt() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { active: true, .. };
    var draft = tui::Editor { .. };
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    chat.queued.append("saved");
    assert(tui::edit_insert(draft, "/quit later"));
    assert(tui::handle_key(chat, client, draft, enter));
    assert(!chat.done && draft.text[..] == "/quit later");
    draft.text.clear();
    draft.cursor = 0;
    assert(tui::edit_insert(draft, " /quit "));
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.done && !chat.new_session && chat.queued[..] == "saved" && client.active);
}

fn test_send_now_ignores_retired_completion_and_keeps_new_prompt_active() {
    var client = acpclient::Client { request: 11, superseded: 10, last_control: 11,
                                     kind: .Prompt, active: true, interactive: true, aster: true, .. };
    client.session = "session";
    client.prompt_id.append("now");
    client.previous_prompt.append("was");
    assert(!acpclient::send_now(client, "second") && !acpclient::interject(client, "interleaved"));
    let retired = """{"jsonrpc":"2.0","id":10,"result":{"stopReason":"cancelled"}}""";
    assert(acpclient::dispatch(client, retired) == 4);
    assert(client.active && client.request == 11 && client.prompt_id[..] == "now");
    assert(client.superseded == 0 && client.previous_prompt.len == 0);
    assert(acpclient::dispatch(client, """{"jsonrpc":"2.0","id":11,"result":{"stopReason":"end_turn"}}""") == 2);
    assert(!client.active && acpclient::dispatch(client, retired) == -1);
}

fn test_send_now_queue_refusal_restores_old_cancel_target() {
    var client = acpclient::Client { request: 11, superseded: 10, last_control: 11,
                                     kind: .Prompt, active: true, interactive: true, aster: true, .. };
    client.session = "session";
    client.prompt_id.append("now");
    client.previous_prompt.append("was");
    let refusal = """{"jsonrpc":"2.0","id":11,"error":{"code":-32602,"message":"Session prompt queue is full"}}""";
    assert(acpclient::dispatch(client, refusal) == 5);
    assert(client.active && client.request == 10 && client.prompt_id[..] == "was");
    assert(client.last_control == 11 && client.superseded == 0 && client.previous_prompt.len == 0);
    assert(acpclient::dispatch(client, """{"jsonrpc":"2.0","id":10,"result":{"stopReason":"end_turn"}}""") == 2);
}

fn test_mcp_edit_preserves_other_tables_and_transport_identity() {
    let data = "theme = \"dark\"\n[mcp_servers.a]\ncommand = \"node\"\nargs = [\"one\", \"二\"]\n[mcp_servers.ab]\nurl = \"http://localhost:1/mcp\"\n";
    let change = "[mcp_servers.a]\nurl = \"http://localhost:2/events?k=1\"\ntype = \"sse\"\n[mcp_servers.a.headers]\nX-Test = \"yes\"\n";
    var out: u8[>..] = [];
    assert(mcp_cli::rewrite(data, "a", "add", change, "", out));
    assert(starts_with(out[..], "theme = \"dark\"\n") && find(out[..], "command =") < 0);
    var items: mcp_cli::Server[>..] = [];
    var disabled: u8[>..] = [];
    assert(mcp_cli::decode(out, "config.toml", "project", items, disabled));
    assert(items.len == 2 && mcp_cli::lookup(items, "ab") >= 0 && mcp_cli::lookup(items, "a") >= 0);
    for entry in items {
        assert(!entry.declaration.host);
        if entry.declaration.name == "a" {
            assert(entry.declaration.url == "http://localhost:2/events?k=1");
            assert(entry.declaration.legacy && entry.declaration.headers == "X-Test: yes\r\n");
        } else { assert(entry.declaration.url == "http://localhost:1/mcp" && !entry.declaration.legacy); }
    }
}

fn test_mcp_rejects_injected_headers_and_ambiguous_execution() {
    for config in ["[mcp_servers.a]\nurl = \"http://localhost/\"\n[mcp_servers.a.headers]\nX = \"ok\\r\\nOther: value\"",
                   "[mcp_servers.a]\nurl = \"http://localhost/\"\ncommand = \"node\"",
                   "[mcp_servers.a]\ncommand = \"node\"\nargs = [1]"] {
        var items: mcp_cli::Server[>..] = [];
        var disabled: u8[>..] = [];
        assert(!mcp_cli::decode(config, "config.toml", "user", items, disabled) && items.len == 0);
    }
}

fn test_mcp_toggle_keeps_other_disabled_servers() {
    let config = "disabled_mcp_servers = [\"b\"]\n[mcp_servers.a]\ncommand = \"node\"\nenabled = true\n";
    var out: u8[>..] = [];
    assert(mcp_cli::rewrite(config, "a", "disable", "", "b\n", out));
    var items: mcp_cli::Server[>..] = [];
    var disabled: u8[>..] = [];
    assert(mcp_cli::decode(out, "config.toml", "user", items, disabled));
    assert(mcp_cli::disabled_name(disabled, "a") && mcp_cli::disabled_name(disabled, "b"));
    for entry in items { assert(!entry.declaration.enabled); }
    var restored: u8[>..] = [];
    assert(mcp_cli::rewrite(out, "a", "enable", "", disabled, restored));
    assert(find(restored[..], "disabled_mcp_servers = [\"b\"]") >= 0);
    assert(find(restored[..], "enabled = true") >= 0);
}

fn test_mcp_update_replaces_quoted_subtables_and_multiline_disabled_entry() {
    let raw = str("disabled_mcp_servers = [\n  \"other\", # ]\n  \"demo\",\n]\n",
        "[mcp_servers.demo]\nurl=\"http://localhost:1/old\"\n[mcp_servers . \"demo\" . headers]\nX-Test=\"before\"\n",
        "[mcp_servers.other]\ncommand=\"keep\"\n[mcp_servers.other.env]\nNOTE=\"kept\"\n");
    var original: mcp_cli::Server[>..] = [];
    var disabled: u8[>..] = [];
    assert(mcp_cli::decode(raw, "config.toml", "user", original, disabled));
    var out: u8[>..] = [];
    let update = "[mcp_servers.demo]\nurl=\"http://localhost:2/new\"\nenabled=true\n";
    assert(mcp_cli::rewrite(raw, "demo", "add", update, disabled, out));
    var saved: mcp_cli::Server[>..] = [];
    var names: u8[>..] = [];
    assert(mcp_cli::decode(out, "config.toml", "user", saved, names));
    assert(saved.len == 2 && mcp_cli::disabled_name(names, "other") && !mcp_cli::disabled_name(names, "demo"));
    for entry in saved {
        if entry.declaration.name == "demo" {
            assert(entry.declaration.enabled && entry.declaration.headers.len == 0);
            assert(entry.declaration.url == "http://localhost:2/new");
        } else {
            assert(entry.declaration.command == "keep" && entry.declaration.env_map == "{\"NOTE\":\"kept\"}");
        }
    }
}

fn test_mcp_rejects_duplicate_tables_and_ambiguous_literal_paths() {
    for raw in ["[mcp_servers.demo]\ncommand=\"one\"\n[mcp_servers.\"demo\"]\nenabled=false\n",
                "[settings]\nfirst=true\n[settings]\nsecond=false\n",
                "[\"mcp_servers.demo\"]\ncommand=\"not a server\"\n"] {
        var items: mcp_cli::Server[>..] = [];
        var disabled: u8[>..] = [];
        assert(!mcp_cli::decode(raw, "config.toml", "user", items, disabled));
        assert(items.len == 0);
    }
}

fn test_mcp_enabling_a_project_definition_keeps_the_project_list_unchanged() {
    let raw = "disabled_mcp_servers = [\"other\"]\n[mcp_servers.\"demo\"]\ncommand=\"fixture\"\n\"enabled\"=false\n";
    var out: u8[>..] = [];
    assert(mcp_cli::rewrite(raw, "demo", "unstick", "", "", out));
    var saved: mcp_cli::Server[>..] = [];
    var names: u8[>..] = [];
    assert(mcp_cli::decode(out, "config.toml", "project", saved, names));
    assert(saved.len == 1 && mcp_cli::disabled_name(names, "other"));
    for entry in saved { assert(entry.declaration.enabled && !entry.declaration.host); }
}

fn test_local_help_keeps_the_draft_and_does_not_submit() {
    var client = acpclient::Client { .. };
    var draft = tui::Editor { .. };
    var chat = tui::Chat { .. };
    let shortcuts = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'x' }, modifiers: ktui::CONTROL, .. };
    let commands = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'p' }, modifiers: ktui::CONTROL, .. };
    let tab = ktui::KeyEvent { code: ktui::KeyCode.Tab, .. };
    let escape = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    assert(tui::submit(chat, client, "/help") && chat.help == .Commands && !client.active);
    assert(tui::handle_key(chat, client, draft, tab) && chat.help == .Shortcuts);
    assert(tui::handle_key(chat, client, draft, escape) && chat.help == .Closed);
    assert(tui::edit_insert(draft, "keep 草稿"));
    assert(tui::handle_key(chat, client, draft, shortcuts) && chat.help == .Shortcuts);
    tui::handle_paste(chat, draft, "ignore");
    assert(tui::handle_key(chat, client, draft, enter) && !client.active && chat.help == .Shortcuts);
    assert(tui::handle_key(chat, client, draft, escape));
    assert(tui::handle_key(chat, client, draft, commands) && chat.help == .Commands);
    assert(tui::handle_key(chat, client, draft, escape) && chat.help == .Closed);
    assert(draft.text[..] == "keep 草稿" && draft.cursor == draft.text.len && chat.history.len == 0);
    client.active = true;
    assert(tui::handle_key(chat, client, draft, shortcuts) && chat.help == .Closed);
    chat.request_id = str("approval");
    assert(tui::handle_key(chat, client, draft, commands) && chat.help == .Closed);
    assert(chat.request_id[..] == "approval" && !chat.done && !chat.stopping);
}

fn test_doctor_and_terminal_aliases_are_read_only_local_panels() {
    let escape = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    let down = ktui::KeyEvent { code: ktui::KeyCode.Down, .. };
    let tab = ktui::KeyEvent { code: ktui::KeyCode.Tab, .. };
    for command in ["/doctor", "/terminal-setup", "/terminal-check", "/terminal-info"] {
        var client = acpclient::Client { .. };
        var draft = tui::Editor { .. };
        var chat = tui::Chat { help_scroll: 12, .. };
        assert(tui::submit(chat, client, command) && chat.help == .Doctor && chat.help_scroll == 0);
        assert(starts_with(chat.doctor_report, "Terminal: ") && find(chat.doctor_report, "Clipboard: ") >= 0);
        assert(find(chat.doctor_report, "Findings") >= 0);
        assert(tui::handle_key(chat, client, draft, down) && chat.help_scroll == 1);
        assert(tui::handle_key(chat, client, draft, tab) && chat.help == .Commands && chat.help_scroll == 0);
        assert(tui::handle_key(chat, client, draft, escape) && chat.help == .Closed);
        assert(!chat.done && !client.active && chat.history.len == 0 && chat.entries.len == 0);
    }
    for command in ["/doctor fix", "/terminal-setup now", "/terminal-check --json", "/terminal-info run"] {
        var client = acpclient::Client { .. };
        var chat = tui::Chat { .. };
        assert(tui::submit(chat, client, command) && chat.help == .Closed && chat.note.len > 0);
        assert(!client.active && chat.doctor_report.len == 0 && chat.history.len == 0);
    }
}

fn test_goal_setup_activity_tracks_only_the_current_prompt() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { active: true, kind: .Prompt, request: 8, session: "s", .. };
    let begin = """{"jsonrpc":"2.0","method":"_aster/goal/setup_activity","params":{"sessionId":"s","stage":"planning"}}""";
    let end = """{"jsonrpc":"2.0","method":"_aster/goal/setup_activity","params":{"sessionId":"s","stage":null}}""";
    let progress = """{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"step"}}}}""";
    let done = """{"jsonrpc":"2.0","id":8,"result":{"stopReason":"cancelled"}}""";
    tui::start_turn(chat.transcript);
    let other = """{"jsonrpc":"2.0","method":"_aster/goal/setup_activity","params":{"sessionId":"other","stage":"planning"}}""";
    let missing = """{"jsonrpc":"2.0","method":"_aster/goal/setup_activity","params":{"stage":"planning"}}""";
    assert(tui::apply_update(chat, client, other, 1) && chat.transcript.phase == .Thinking);
    assert(tui::apply_update(chat, client, missing, 1) && chat.transcript.phase == .Thinking);
    assert(acpclient::dispatch(client, begin) == 1 && tui::apply_update(chat, client, begin, 1));
    assert(tui::activity_label(chat.transcript.phase, false) == "Preparing the goal plan");
    assert(tui::activity_label(chat.transcript.phase, true) == "Cancelling");
    let first = chat.transcript.phase_start;
    assert(tui::apply_update(chat, client, begin, 1) && first == chat.transcript.phase_start);
    assert(acpclient::dispatch(client, end) == 1 && tui::apply_update(chat, client, end, 1));
    assert(chat.transcript.phase == .Thinking && chat.history.len == 0 && chat.entries.len == 0);
    assert(tui::apply_update(chat, client, begin, 1));
    assert(tui::apply_update(chat, client, progress, 1) && chat.transcript.phase == .Responding);
    assert(tui::apply_update(chat, client, end, 1) && chat.transcript.phase == .Responding);
    assert(tui::apply_update(chat, client, begin, 1));
    chat.stopping = true;
    assert(acpclient::dispatch(client, done) == 2 && tui::apply_update(chat, client, done, 2));
    assert(!chat.stopping && !client.active);
    assert(tui::apply_update(chat, client, begin, 1) && chat.transcript.phase == .Thinking);
}

fn test_explicit_mode_precedes_plan_and_bypass_and_respects_managed_pins() {
    var options = cli::Options { plan: true, yolo: true, .. };
    assert(cli::requested_mode(options) == "plan");
    options.permission_mode = "default";
    assert(cli::requested_mode(options) == "default");
    options.permission_mode = "bypassPermissions";
    assert(cli::requested_mode(options) == "yolo");
    options.permission_mode.clear();
    options.yolo = false;
    options.continue_last = true;
    assert(cli::requested_mode(options) == "default");

    var policy = posture::Policy { .. };
    assert(posture::cycle(policy, "default") == "auto");
    assert(posture::cycle(policy, "auto") == "yolo");
    assert(posture::cycle(policy, "yolo") == "default");
    assert(posture::read_policy(policy, "[ui]\ndisable_bypass_permissions_mode = true\n", true));
    assert(!posture::allowed(policy, "yolo") && posture::allowed(policy, "auto"));
    assert(posture::cycle(policy, "auto") == "default");
    assert(posture::read_policy(policy, "[ui]\nyolo = true\n[auto_mode]\nenabled = false\n", true));
    assert(!posture::allowed(policy, "auto") && !posture::allowed(policy, "yolo"));
    assert(posture::allowed(policy, "plan") && !posture::allowed(policy, "unknown"));
    assert(posture::cycle(policy, "default") == "default");
    var legacy = posture::Policy { .. };
    assert(posture::read_policy(legacy, "[ui]\nyolo = false\n", true));
    assert(!posture::allowed(legacy, "yolo"));
}

fn test_control_reply_never_consumes_the_active_turn_or_escalates_on_error() {
    var client = acpclient::Client { session: "s", kind: .Prompt, request: 4, active: true,
        last_control: 5, change_id: 5, next_mode: "yolo", .. };
    let rejected = """{"jsonrpc":"2.0","id":5,"error":{"code":-32602,"message":"blocked"}}""";
    assert(acpclient::dispatch(client, rejected) == acpclient::MODE_REJECTED);
    assert(client.mode[..] == "default" && client.active && client.request == 4 && client.change_id == 0);
    client.change_id = 6;
    client.last_control = 6;
    client.next_mode = "plan";
    let accepted = """{"jsonrpc":"2.0","id":6,"result":{}}""";
    assert(acpclient::dispatch(client, accepted) == acpclient::MODE_CHANGED);
    assert(client.mode[..] == "plan" && client.active && client.request == 4);
    assert(acpclient::dispatch(client, """{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}""") == 2);
    assert(!client.active && acpclient::dispatch(client, accepted) == -1);
}

fn test_model_catalog_refresh_and_rejection_keep_live_and_saved_choices_distinct() {
    var client = acpclient::Client { session: "s", kind: .Create, active: true, request: 1, .. };
    let reply = """{"jsonrpc":"2.0","id":1,"result":{"sessionId":"s","models":{"currentModelId":"p/a","availableModels":[{"modelId":"p/a","name":"模型","_meta":{"defaultReasoningEffort":"high","reasoningEfforts":[{"value":"low"},{"value":"high"}]}},{"modelId":"q/b","name":"Other","description":"provider q"}]}}}""";
    assert(acpclient::dispatch(client, reply) == 2);
    assert(acpclient::display_model(client) == "模型 (high)" && client.effort.len == 0);
    var menu = tui::PickerMenu { .. };
    tui::model_choices(menu, client, "/model ", -1);
    assert(menu.provider[..] == "p" && menu.rows.len == 1);
    var filtered = tui::PickerMenu { .. };
    tui::model_choices(filtered, client, "/m Oth", 1);
    assert(filtered.rows.len == 1 && filtered.provider[..] == "q" && !filtered.exact);
    var levels = tui::PickerMenu { .. };
    tui::model_choices(levels, client, "/effort ", -1);
    assert(levels.rows.len == 3 && find(levels.data, "Default (high)") >= 0);
    client.last_control = 2;
    client.change_id = 2;
    client.next_model = str("q/b");
    let failed = """{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"model unavailable"}}""";
    var chat = tui::Chat { .. };
    assert(tui::apply_update(chat, client, failed, acpclient::dispatch(client, failed)));
    assert(!chat.selection_changed && client.current_model[..] == "p/a" && client.next_model.len == 0);
    client.last_control = 3;
    client.change_id = 3;
    client.next_model = str("p/a");
    let changed = """{"jsonrpc":"2.0","id":3,"result":{"_meta":{"reasoningEffort":"low"}}}""";
    assert(tui::apply_update(chat, client, changed, acpclient::dispatch(client, changed)));
    assert(chat.selection_changed && acpclient::display_model(client) == "模型 (low)");
}

fn test_model_preferences_keep_nested_acl_and_reject_invalid_or_oversize_input() {
    let provider_block = "# credential expression\nproviders \"p\" {\n  api_key = env(\"SYNTHETIC_TEST_KEY\")\n  models \"a\" { reasoning_effort = \"low\" }\n}\n";
    let source = str("defaultModel = \"p/a\"\nreasoningEffort = \"low\"\n", provider_block);
    var updated: u8[>..] = [];
    assert(preferences::rewrite(source, "p/中文", "high", updated));
    assert(updated[..] == str("default_model = \"p/中文\"\nreasoning_effort = \"high\"\n", provider_block)[..]);
    var reset: u8[>..] = [];
    assert(preferences::rewrite(updated, "p/a", "", reset));
    assert(find(reset, "reasoning_effort = \"default\"") >= 0 && ends_with(reset, provider_block));
    var rejected: u8[>..] = [];
    assert(!preferences::rewrite("providers {", "p/a", "high", rejected));
    assert(!preferences::rewrite("", "p/a\n", "", rejected));
    assert(!preferences::rewrite("", "p/a", "bogus", rejected));
    var oversized: u8[>..] = [];
    for _ in 1048577 { oversized.push(' '); }
    assert(!preferences::rewrite(oversized, "p/a", "low", rejected));
}

fn test_display_switches_apply_without_a_turn_and_preserve_history() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    tui::append_prompt(chat, "keep me", true);
    let saved = str(chat.history[..]);
    assert(tui::submit(chat, client, "/timestamps") && !chat.transcript.timestamps);
    assert(tui::submit(chat, client, "/timestamps") && chat.transcript.timestamps);
    assert(tui::submit(chat, client, "/compact-mode") && chat.transcript.compact);
    assert(tui::submit(chat, client, "/timeline") && chat.transcript.timeline);
    assert(tui::submit(chat, client, "/toggle-mouse-reporting") && !chat.mouse_reporting);
    assert(tui::submit(chat, client, "/toggle-mouse-reporting") && chat.mouse_reporting);
    assert(tui::submit(chat, client, "/scroll-debug") && chat.overlay == .Scroll);
    assert(tui::submit(chat, client, "/debug fps") && chat.overlay == .Fps);
    assert(tui::submit(chat, client, "/debug log") && chat.overlay == .Log);
    assert(tui::submit(chat, client, "/debug log") && chat.overlay == .Off);
    assert(tui::submit(chat, client, "/debug") && chat.overlay == .Scroll);
    assert(tui::submit(chat, client, "/debug scroll") && chat.overlay == .Off);
    assert(tui::submit(chat, client, "/debug unknown") && chat.overlay == .Off && chat.note.len > 0);
    assert(tui::submit(chat, client, "/timestamps off") && chat.transcript.timestamps);
    assert(!client.active && chat.prompts.len == 1 && chat.history[..] == saved[..] && !chat.done);
}

fn test_multiline_swaps_enter_and_shift_enter_but_not_bracketed_paste() {
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    let shift = ktui::KeyEvent { code: ktui::KeyCode.Enter, modifiers: ktui::SHIFT, .. };
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    var draft = tui::Editor { .. };
    assert(tui::submit(chat, client, "/ml") && chat.transcript.multiline);
    assert(tui::edit_insert(draft, "line one"));
    assert(tui::handle_key(chat, client, draft, enter) && draft.text[..] == "line one\n");
    tui::handle_paste(chat, draft, "界\nthree");
    assert(!client.active && draft.text[..] == "line one\n界\nthree");
    draft.text.clear();
    draft.cursor = 0;
    assert(tui::edit_insert(draft, "/multiline"));
    assert(tui::handle_key(chat, client, draft, shift));
    assert(draft.text.len == 0 && !chat.transcript.multiline && !client.active);
    assert(tui::edit_insert(draft, "again"));
    assert(tui::handle_key(chat, client, draft, shift) && draft.text[..] == "again\n");
}

fn test_context_requires_paired_session_and_reports_measured_usage() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { session: "s", interactive: true, aster: true, .. };
    assert(tui::submit(chat, client, "/context") && chat.note.len > 0 && client.context_request == 0);
    client.paired = true;
    client.context_request = 21;
    let reply = """{"jsonrpc":"2.0","id":21,"result":{"result":{"sessionId":"s","context":{"used":31,"total":100,"freeTokens":69,"turnCount":2,"usageAvailable":true,"usagePct":31}}}}""";
    assert(acpclient::dispatch(client, reply) == 7 && client.context_request == 0);
    assert(tui::apply_update(chat, client, reply, 7));
    assert(find(chat.context_report[..], "31 / 100") >= 0);
    assert(find(chat.context_report[..], "69 free") >= 0);
    assert(!client.active && chat.prompts.len == 0);
    client.context_request = 22;
    let other = """{"jsonrpc":"2.0","id":22,"result":{"result":{"sessionId":"other","context":{"used":31,"total":100,"freeTokens":69,"turnCount":2}}}}""";
    assert(acpclient::dispatch(client, other) == -1);
}

fn test_plan_replay_preserves_extended_status_and_can_clear() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    let event = """{"method":"session/update","params":{"update":{"sessionUpdate":"plan","entries":[{"content":"Build candidate","status":"completed","_meta":{"asterStatus":"failed"}},{"content":"测试","status":"in_progress"}]}}}""";
    assert(tui::apply_update(chat, client, event, 1));
    assert(find(chat.plan[..], "[failed] Build candidate") >= 0);
    assert(find(chat.plan[..], "[in_progress] 测试") >= 0);
    assert(tui::submit(chat, client, "/view-plan") && chat.help == .Plan);
    chat.help = .Closed;
    assert(tui::submit(chat, client, "/show-plan") && chat.help == .Plan);
    chat.help = .Closed;
    assert(tui::submit(chat, client, "/plan-view") && chat.help == .Plan);
    let clear = """{"method":"session/update","params":{"update":{"sessionUpdate":"plan","entries":[]}}}""";
    assert(tui::apply_update(chat, client, clear, 1));
    assert(chat.plan.len == 0 && chat.entries.len == 0 && chat.history.len == 0 && !client.active);
}

fn test_search_matches_history_and_restores_text_without_sending() {
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    var client = acpclient::Client { .. };
    tui::append_prompt(chat, "first\n第二行", true);
    tui::append_prompt(chat, "other", true);
    tui::append_prompt(chat, "other", true);
    assert(tui::submit(chat, client, "/history"));
    assert(chat.search.kind == .History && chat.search.hits.len == 2);
    tui::handle_paste(chat, draft, "第二");
    assert(chat.search.hits.len == 1 && draft.text.len == 0);
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.search.kind == .Off && draft.text[..] == "first\n第二行" && draft.cursor == draft.text.len);
    assert(!client.active && chat.prompts.len == 2);
}

fn test_find_matches_replies_and_jump_selects_only_user_turns() {
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    var client = acpclient::Client { .. };
    let reply = """{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"answer two"}}}}""";
    tui::append_prompt(chat, "turn one", true);
    assert(tui::apply_update(chat, client, reply, 1));
    tui::append_prompt(chat, "turn two", true);
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    let down = ktui::KeyEvent { code: ktui::KeyCode.Down, .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::submit(chat, client, "/find two") && chat.search.hits.len == 2);
    assert(tui::handle_key(chat, client, draft, down));
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.transcript.jump_to == 1 && chat.search.kind == .Off);
    assert(tui::submit(chat, client, "/jump") && chat.search.hits.len == 2);
    assert(tui::handle_key(chat, client, draft, down));
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.transcript.jump_to == 0);
    assert(tui::submit(chat, client, "/find absent") && chat.search.hits.len == 0);
    assert(tui::handle_key(chat, client, draft, enter) && chat.search.kind == .Find);
    assert(tui::handle_key(chat, client, draft, esc) && chat.search.kind == .Off);
    assert(draft.text.len == 0 && !client.active && chat.prompts.len == 2);
}

fn test_settings_picker_changes_rendering_only_and_theme_arguments_are_exact() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    var draft = tui::Editor { .. };
    let down = ktui::KeyEvent { code: ktui::KeyCode.Down, .. };
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::submit(chat, client, "/preferences") && chat.help == .Settings);
    assert(tui::handle_key(chat, client, draft, down));
    assert(tui::handle_key(chat, client, draft, enter) && chat.transcript.multiline);
    assert(tui::handle_key(chat, client, draft, esc) && chat.help == .Closed);
    assert(tui::submit(chat, client, "/theme light") && chat.theme == .Light);
    assert(tui::submit(chat, client, "/t invalid") && chat.theme == .Light && chat.note.len > 0);
    assert(tui::submit(chat, client, "/theme") && chat.help == .Theme);
    assert(tui::handle_key(chat, client, draft, down) && chat.theme == .Light);
    assert(tui::handle_key(chat, client, draft, enter) && chat.theme == .Contrast && chat.help == .Closed);
    assert(tui::submit(chat, client, "/t dark") && chat.theme == .Dark);
    assert(tui::submit(chat, client, "/announcements show") && chat.announcements);
    assert(tui::submit(chat, client, "/announcements hide") && !chat.announcements);
    assert(!client.active && chat.entries.len == 0 && chat.history.len == 0);
}

fn test_vim_navigation_preserves_typing_and_permission_keys() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    var draft = tui::Editor { .. };
    let k = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'k' }, .. };
    let i = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'i' }, .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::submit(chat, client, "/vim-mode") && chat.vim && chat.normal);
    assert(tui::handle_key(chat, client, draft, k) && chat.scroll == 1 && draft.text.len == 0);
    assert(tui::handle_key(chat, client, draft, i) && !chat.normal);
    assert(tui::handle_key(chat, client, draft, k) && draft.text[..] == "k");
    assert(tui::handle_key(chat, client, draft, esc) && chat.normal && draft.text[..] == "k");
    chat.request_id = str("approval");
    chat.choice = 2;
    assert(tui::handle_key(chat, client, draft, k) && chat.choice == 1 && chat.scroll == 1);
    chat.request_id.clear();
    assert(tui::submit(chat, client, "/vim-mode") && !chat.vim && !chat.normal);
    assert(!client.active && draft.text[..] == "k");
}

fn test_copy_response_numbers_and_markdown_ignore_internal_notes() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    let reply = """{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"中文"}}}}""";
    let next = """{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"two"}}}}""";
    let tool = """{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call","title":"internal"}}}""";
    tui::append_prompt(chat, "first", true);
    assert(tui::apply_update(chat, client, reply, 1));
    assert(tui::apply_update(chat, client, tool, 1));
    tui::append_prompt(chat, "second", true);
    assert(tui::apply_update(chat, client, next, 1));
    assert(tui::reply_text(chat.entries, chat.history, 1) == "two");
    assert(tui::reply_text(chat.entries, chat.history, 2) == "中文");
    assert(tui::reply_text(chat.entries, chat.history, 3).len == 0);
    let markdown = tui::conversation(chat.entries, chat.history);
    assert(markdown[..] == "## User\n\nfirst\n\n## Assistant\n\n中文\n\n## User\n\nsecond\n\n## Assistant\n\ntwo\n");
    var code = tui::Chat { .. };
    tui::append_prompt(code, "    let a = 1;  \n    let b = 2;\n", false);
    assert(tui::conversation(code.entries, code.history)[..] == "## User\n\n    let a = 1;  \n    let b = 2;\n");
    assert(tui::submit(chat, client, "/copy 0") && chat.note.len > 0 && !client.active);
    assert(tui::submit(chat, client, "/copy 99") && chat.note.len > 0 && !client.active);
    assert(tui::submit(chat, client, "/edit-prompt") && chat.external == .Editor);
}

fn test_external_command_treats_file_as_one_literal_argument() {
    let args = tui::program_arguments("viewer --mode 'one argument'", "/tmp/one two.md");
    assert(args[..] == "viewer\x00--mode\x00one argument\x00/tmp/one two.md\x00\x00");
    assert(tui::program_arguments("viewer 'unterminated", "/tmp/doc").len == 0);
    assert(tui::program_arguments("", "/tmp/doc").len == 0);
}

fn test_model_discovery_interleaves_with_load_without_entering_replay() {
    var client = acpclient::Client { .. };
    client.aster = true;
    client.active = true;
    client.kind = .Load;
    client.interactive = true;
    client.session = "s";
    client.request = 3;
    let update = """{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"hi"}}}}""";
    let models = """{"jsonrpc":"2.0","method":"_aster/models/update","params":{"availableModels":[]}}""";
    assert(acpclient::dispatch(client, update) == 1);
    assert(acpclient::dispatch(client, models) == 1);
    let unmarked = """{"jsonrpc":"2.0","method":"_aster/session/transcript/update","params":{"sessionId":"s","update":{"sessionUpdate":"compaction"}}}""";
    assert(acpclient::dispatch(client, unmarked) == 1);
    let compact = """{"jsonrpc":"2.0","method":"_aster/session/transcript/update","params":{"schema":"aster.acp.session-transcript-update.v1","sessionId":"s","_meta":{"isReplay":true},"update":{"sessionUpdate":"compaction"}}}""";
    assert(acpclient::dispatch(client, compact) == 1);
    client.active = false;
    var frame: u8[>..] = [];
    assert(acpclient::receive(client, frame, 0) == 1 && frame[..] == update);
    assert(acpclient::receive(client, frame, 0) == 1 && frame[..] == compact);
    assert(client.replay.len == 0);
}

fn test_controlled_interactive_failure_is_correlated_and_does_not_leak_server_text() {
    var client = acpclient::Client { .. };
    client.active = true;
    client.kind = .Prompt;
    client.interactive = true;
    client.session = "s";
    client.aster = true;
    client.paired = true;
    client.request = 3;
    let err = """{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"private-error","data":{"error_kind":"completion_gate","private":"sensitive"}}}""";
    var chat = tui::Chat { .. };
    tui::append_prompt(chat, "request", true);
    let code = acpclient::dispatch(client, err);
    assert(code == acpclient::PROMPT_FAILED && !client.active && client.session[..] == "s");
    assert(tui::apply_update(chat, client, err, code));
    assert(find(chat.history, "remain unverified") >= 0 && find(chat.history, "sensitive") < 0);
    assert(find(chat.history, "private-error") < 0 && !chat.done);
    assert(acpclient::dispatch(client, err) < 0);
}

fn test_search_regex_hits_wrap_and_ignore_idle_model_chrome() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    var draft = tui::Editor { .. };
    tui::append_prompt(chat, "LOG-LINE-001\n中文\nLOG-LINE-071\nLOG-LINE-082", true);
    assert(tui::submit(chat, client, "/find LOG-LINE-0[") && chat.search.invalid);
    tui::handle_paste(chat, draft, "07]1");
    assert(!chat.search.invalid && chat.search.hits.len == 2 && !client.active);
    let down = ktui::KeyEvent { code: ktui::KeyCode.Down, .. };
    let row = chat.search.selected;
    let hit = chat.search.hits[row];
    assert(chat.history[hit.start..hit.end] == "LOG-LINE-071");
    assert(tui::handle_key(chat, client, draft, down) && chat.search.selected != row);
    assert(tui::handle_key(chat, client, draft, down) && chat.search.selected == row);
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::handle_key(chat, client, draft, esc) && chat.search.kind == .Off);
    assert(tui::agent_request("""[{"name":"history"}]""", "history", "")[..] == "/history");
    assert(tui::agent_request("[]", "history", "").len == 0);
    let history = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'r' }, modifiers: ktui::CONTROL, .. };
    assert(tui::handle_key(chat, client, draft, history) && chat.search.kind == .History);
}

fn test_file_picker_token_and_accept_keep_suffix_and_hidden_directory_marker() {
    assert(tui::file_token("name@example", 9, "").at == -1);
    assert(tui::file_token("see @one two", 9, "").at == -1);
    let token = tui::file_token("see @!dir name/a, next", 16, "dir name/");
    assert(token.hidden && token.at == 4 && token.end == 16);
    var draft = tui::Editor { .. };
    assert(tui::edit_insert(draft, "see @!dir/, next"));
    draft.cursor = 10;
    let tab = ktui::KeyEvent { code: ktui::KeyCode.Tab, .. };
    var menu = tui::FileSelection { open: true, count: 1, query: "!dir/", selected: "dir name",
        directory: true, dirs_only: true, .. };
    assert(tui::file_key(menu, draft, tab));
    assert(draft.text[..] == "see @!dir name/, next" && draft.cursor == 15);
    assert(menu.drill[..] == "dir name/");
    assert(!tui::visible_file("bad\x1b[2J") && tui::visible_file("文 件.rs"));
    assert(tui::file_score("src/One.k", "one") >= 0 && tui::file_score("src/One.k", "two") < 0);
}

fn test_workspace_memory_and_task_operations_need_the_paired_session() {
    var client = acpclient::Client { paired: true, aster: true, interactive: true, .. };
    client.session.append("s");
    client.available_commands = str("""[{"name":"memory"},{"name":"tasks"},{"name":"flush"},{"name":"dream"}]""");
    var action = acpclient::SessionAction.None;
    assert(tui::session_request(client, "remember", "偏好中文", action)[..] == "/memory remember 偏好中文" && action == .Remember);
    assert(tui::session_request(client, "tasks", "stop worker", action)[..] == "/tasks stop worker" && action == .Stop);
    assert(tui::session_request(client, "mem", "read abc", action)[..] == "/memory read abc" && action == .Read);
    assert(tui::session_request(client, "mem", "next {} abc", action)[..] == "/memory next {} abc" && action == .Next);
    let revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let del = str("delete id ", revision);
    assert(tui::session_request(client, "memory", del, action).len > 0 && action == .Delete);
    for arg in ["delete id", "delete id BAD", "next cursor", "read", "remember xyz", "read abc\n/goal"] {
        assert(tui::session_request(client, "mem", arg, action).len == 0 && action == .None);
    }
    assert(tui::session_request(client, "dream", "", action)[..] == "/dream");
    assert(tui::session_request(client, "flush", "", action)[..] == "/flush");
    assert(tui::session_request(client, "dream", "more", action).len == 0);
    client.paired = false;
    assert(tui::session_request(client, "memory", del, action).len == 0);
    client.paired = true;
    client.available_commands.clear();
    assert(tui::session_request(client, "remember", "note", action).len == 0);
    assert(tui::session_request(client, "tasks", "stop worker", action).len == 0);
}

fn test_recoverable_command_error_requires_exact_request_and_action() {
    let missing = """{"jsonrpc":"2.0","id":7,"error":{"code":-32602,"message":"Invalid params","data":"missing: Memory record unavailable."}}""";
    for index in 5 {
        var c = acpclient::Client { kind: .Prompt, interactive: true, paired: true, aster: true,
            request: 7, action_request: 7, action: .Read, active: true, .. };
        if index == 1 { c.paired = false; }
        if index == 2 { c.action_request = 6; }
        if index == 3 { c.action = .Stop; }
        if index == 4 { c.permission_id = str("busy"); }
        let status = acpclient::dispatch(c, missing);
        if index == 0 {
            assert(status == 6 && !c.active && c.error.len == 0 && c.action == .None && c.action_request == 0);
        } else { assert(status == -1); }
    }
}

fn test_session_title_uses_first_message_and_complete_clusters() {
    var chat = tui::Chat { .. };
    tui::append_prompt(chat, "/cost", true);
    assert(tui::automatic_title(chat.entries, chat.history, "default")[..] == "default");
    var long = str("确认");
    for i in 50 { long.append("好"); }
    tui::append_prompt(chat, long, true);
    tui::append_prompt(chat, "second", true);
    let title = tui::automatic_title(chat.entries, chat.history, "default");
    assert(title.len == 120 && tui::valid_title(title) && starts_with(title, "确认"));
    assert(!tui::valid_title(" ") && !tui::valid_title("two\nlines") && !tui::valid_title("bad\x1b"));
}

fn test_dashboard_filters_rows_and_enter_only_loads_the_selected_id() {
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    var client = acpclient::Client { .. };
    client.session.append("current");
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    chat.session_labels = str("onefirst");
    var row = tui::SessionRow { start: 0, end: 3, .. };
    row.id.append("current");
    chat.session_rows.push(row);
    row.id.clear();
    row.id.append("earlier");
    row.start = 3;
    row.end = 8;
    chat.session_rows.push(row);
    chat.search.kind = .Dashboard;
    tui::filter_rows(chat);
    assert(chat.search.hits.len == 2 && tui::handle_key(chat, client, draft, enter));
    assert(!chat.done && chat.resume_id.len == 0 && chat.search.kind == .Off);
    chat.search.kind = .Resume;
    tui::handle_paste(chat, draft, "first");
    assert(chat.search.hits.len == 1 && chat.search.hits[0].entry == 1);
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.done && chat.new_session && chat.resume_id[..] == "earlier" && !client.active);
}

fn test_session_delete_requires_explicit_confirmation_and_correlated_success() {
    var client = acpclient::Client { paired: true, aster: true, interactive: true, request: 3, .. };
    client.session.append("s");
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    assert(tui::submit(chat, client, "/delete") && chat.help == .Confirm);
    tui::handle_paste(chat, draft, "y\n");
    var keys: ktui::KeyEvent[>..] = [];
    for i in 2 { keys.push(ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'y' }, .. }); }
    assert(tui::flush_keys(chat, client, draft, keys) && chat.help == .Confirm && client.operation.id == 0);
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::handle_key(chat, client, draft, esc) && chat.help == .Closed && !chat.done);
    assert(tui::submit(chat, client, "/reconcile") && chat.help == .Confirm);
    assert(tui::handle_key(chat, client, draft, esc) && !chat.done);
    client.operation = acpclient::Control { kind: .Delete, id: 4, .. };
    let packet = """{"jsonrpc":"2.0","id":4,"result":{"success":true}}""";
    let status = acpclient::dispatch(client, packet);
    assert(status == acpclient::OP_RESULT && tui::apply_update(chat, client, packet, status));
    assert(client.session.len == 0 && chat.new_session && chat.done);
}

fn test_foreground_turn_and_side_question_keep_independent_identities() {
    var c = acpclient::Client { paired: true, aster: true, interactive: true, kind: .Prompt,
        request: 7, active: true, last_control: 9, .. };
    c.session.append("s");
    c.operation = acpclient::Control { kind: .Question, id: 8, cancel_id: 9 };
    assert(!acpclient::operate(c, .Delete));
    let reply = """{"jsonrpc":"2.0","id":8,"result":{"result":{"answer":"separate"}}}""";
    let status = acpclient::dispatch(c, reply);
    assert(status == acpclient::OP_RESULT && c.active && c.request == 7 && c.operation.id == 0);
    var chat = tui::Chat { help: .Operation, operation: .Question, .. };
    assert(tui::apply_update(chat, c, reply, status) && chat.operation_text[..] == "separate" && chat.history.len == 0);
    assert(acpclient::dispatch(c, """{"jsonrpc":"2.0","id":9,"error":{"code":-32602,"message":"Invalid params"}}""") == 1);
    assert(c.operation.cancel_id == 0 && c.active && c.request == 7);
    assert(acpclient::dispatch(c, reply) == -1);
}

fn test_malformed_or_cross_session_control_responses_cannot_commit_an_operation() {
    for kind in [acpclient::Operation.Delete, acpclient::Operation.Snapshot, acpclient::Operation.Question,
                 acpclient::Operation.Reconcile] {
        var c = acpclient::Client { paired: true, aster: true, interactive: true, request: 3, .. };
        c.operation = acpclient::Control { kind: kind, id: 4, .. };
        c.session.append("s");
        let bad = """{"jsonrpc":"2.0","id":4,"result":{"schema":"aster.acp.session-reconcile-effects.v1","sessionId":"other","alreadyClear":true,"reconciledObligations":[]}}""";
        assert(acpclient::dispatch(c, bad) == -1 && c.error[..] == "Invalid session operation response");
        assert(!c.paired && c.session.len == 0 && c.operation.id == 0);
    }
}

fn test_page_rejects_mixed_cuts_and_non_monotonic_cursors() {
    let hash = "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef";
    let packet = """{"jsonrpc":"2.0","id":6,"result":{"schema":"aster.acp.session-transcript-page.v1","operationId":"paging","sessionId":"src","page":{"session_id":"src","source_cut":{"seq":7,"digest":"1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef"},"entries":[{"entry_id":"fact:5:sha256:1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef","kind":"turn_complete","fact_seq":5,"source_span":{"first_seq":5,"last_seq":6},"digest":"sha256:1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef","payload":{"kind":"turn_complete"}}],"next_cursor":null}}}""";
    for case in 5 {
        var client = acpclient::Client { session: "src", last_control: 6, interactive: true, paired: true, aster: true, .. };
        client.operation = acpclient::Control { id: 6, kind: .Page, .. };
        client.lineage.operation = "paging";
        if case == 1 { client.lineage.operation = "stale"; }
        if case == 2 { client.lineage.seq = 6; client.lineage.digest = hash; }
        if case == 3 { client.lineage.last = 5; }
        if case == 4 { client.session = "other"; }
        if case > 0 {
            assert(acpclient::dispatch(client, packet) < 0);
            assert(client.lineage.child.len == 0);
        } else {
            assert(acpclient::dispatch(client, packet) == acpclient::OP_RESULT);
            assert(client.lineage.turns.len == 1 && client.lineage.last == 6 && client.lineage.seq == 7);
            assert(client.lineage.cursor.len == 0 && client.lineage.operation.len == 0);
        }
    }
}

fn test_expand_preserves_the_complete_minimal_block_and_never_calls_acp() {
    var chat = tui::Chat { .. };
    var client = acpclient::Client { .. };
    assert(tui::submit(chat, client, "/expand") && !chat.expand && !client.active);
    chat.mode = .Minimal;
    assert(tui::submit(chat, client, "/expand") && !chat.expand && !client.active);
    var data = str("first\n");
    for i in 19 { format(data, "line ", i, "\n"); }
    let shorter = tui::minimal_block(data, chat.collapsed);
    assert(find(shorter, "/expand") > 0 && find(shorter, "line 18") < 0 && chat.collapsed[..] == data[..]);
    assert(tui::minimal_block("next\n", chat.collapsed)[..] == "next\n" && chat.collapsed[..] == data[..]);
    assert(tui::submit(chat, client, "/expand") && chat.expand && !client.active);
}

fn test_branch_and_review_reject_busy_sessions_and_unsupported_directives() {
    for text in ["/fork", "/undo", "/rewind", "/recover"] {
        var chat = tui::Chat { .. };
        var client = acpclient::Client { session: "s", active: true, interactive: true, paired: true, aster: true, .. };
        assert(tui::submit(chat, client, text));
        assert(!chat.done && client.operation.id == 0 && chat.note.len > 0);
    }
    var chat = tui::Chat { .. };
    var client = acpclient::Client { session: "s", interactive: true, paired: true, aster: true, .. };
    assert(tui::submit(chat, client, "/fork --unexpected run"));
    assert(!chat.done && client.operation.id == 0);
    tui::append_prompt(chat, "first\nsecond", true);
    assert(tui::submit(chat, client, "/recover"));
    assert(chat.new_session && chat.done && chat.resume_id.len == 0 && !client.active);
    assert(find(chat.next_draft, "Review session s") == 0 && find(chat.next_draft, "first second") > 0);
}

fn test_session_resources_match_topic_and_session_and_never_append_transcript() {
    for kind in [acpclient::Operation.Skills, acpclient::Operation.Plugins, acpclient::Operation.Workflows, acpclient::Operation.Hooks] {
        let key = acpclient::topic(kind);
        assert(key.len > 0 && acpclient::operation_params(kind, "s", "other").len == 0);
        let message = str("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"schema\":\"aster.acp.session-resources.v1\",\"sessionId\":\"s\",\"topic\":\"",
            key, "\",\"items\":[{\"name\":\"planner\",\"detail\":\"verified\"}],\"truncated\":true}}");
        var c = acpclient::Client { session: "s", last_control: 4, interactive: true, paired: true, aster: true, .. };
        c.operation = acpclient::Control { kind: kind, id: 4, .. };
        let status = acpclient::dispatch(c, message);
        assert(status == acpclient::OP_RESULT);
        var chat = tui::Chat { help: .Operation, operation: kind, .. };
        assert(tui::apply_update(chat, c, message, status) && chat.history.len == 0 && !c.active);
        assert(chat.operation_text[..] == "planner  verified\nAdditional entries omitted.");
    }
}

fn test_session_resources_reject_foreign_or_malformed_rows_and_parameters() {
    for bad in ["""{"sessionId":"other","topic":"skills","items":[]}""",
                """{"sessionId":"s","topic":"plugins","items":[]}""",
                """{"sessionId":"s","topic":"skills","items":null}""",
                """{"sessionId":"s","topic":"skills","items":[{"name":"line\nbreak","detail":"no"}]}""",
                """{"sessionId":"s","topic":"skills","items":[{"name":"x","detail":"a","extra":"no"}]}"""] {
        var c = acpclient::Client { session: "s", last_control: 4, interactive: true, paired: true, aster: true, .. };
        c.operation = acpclient::Control { kind: .Skills, id: 4, .. };
        let message = str("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"schema\":\"aster.acp.session-resources.v1\",\"truncated\":false,", bad[1..], "}");
        assert(acpclient::dispatch(c, message) == -1 && c.error[..] == "Invalid session operation response");
    }
    for name in ["/plugins", "/hooks", "/workflows", "/skills", "/plugin"] {
        var chat = tui::Chat { .. };
        var c = acpclient::Client { session: "s", interactive: true, aster: true, .. };
        assert(tui::submit(chat, c, name) && !c.active && c.operation.id == 0 && chat.history.len == 0);
        assert(tui::submit(chat, c, str(name, " ../other")) && !c.active && c.operation.id == 0 && chat.history.len == 0);
    }
}

fn test_config_rejects_unknown_defaults_bad_endpoints_and_invalid_models() {
    assert(tui::valid_acl("""default_model="sample/small" providers "sample" { api_key=env("TEST_SYNTHETIC_API_KEY") models "small" {} }"""));
    for bad in ["", "providers", "providers \"p\" {",
        """default_model="p/other" providers "p" { models "small" {} }""",
        """providers "p" { protocol="unsupported" models "m" {} }""",
        """providers "p" { base_url="https://user@sample.invalid" models "m" {} }""",
        """providers "p" { models "m" { max_tokens=0 } }"""] {
        assert(!tui::valid_acl(bad));
    }
}

fn test_import_reads_only_unique_official_model_ids_and_ignores_credentials() {
    let source = """{"model":"claude-test","env":{"ANTHROPIC_API_KEY":"never-export","ANTHROPIC_MODEL":"claude-test","ANTHROPIC_DEFAULT_OPUS_MODEL":"claude-opus-test"},"hooks":{"model":"fake"}}""";
    assert(tui::claude_models(source)[..] == "\nclaude-test\nclaude-opus-test\n");
    for bad in ["[]", "{}", """{"model":"a\nbad"}""", """{"model":"opus"}""", """{"model":"m","env":[]}""",
                """{"env":{"ANTHROPIC_MODEL":"model","ANTHROPIC_BASE_URL":"https://example.invalid"}}"""] {
        assert(tui::claude_models(bad).len == 0);
    }
}

fn test_provider_editor_requires_idle_pair_and_intentional_key() {
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    var client = acpclient::Client { session: "s", interactive: true, aster: true, .. };
    assert(tui::submit(chat, client, "/config") && chat.help == .Closed);
    client.paired = true;
    client.active = true;
    assert(tui::submit(chat, client, "/import-claude") && chat.help == .Closed);
    client.active = false;
    assert(tui::submit(chat, client, "/config") && chat.help == .Providers && chat.external == .Closed);
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::handle_key(chat, client, draft, esc) && chat.help == .Closed && chat.external == .Closed);
    let edit = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'e' }, .. };
    assert(tui::submit(chat, client, "/config") && tui::handle_key(chat, client, draft, edit));
    assert(chat.external == .Configuration && chat.history.len == 0 && !client.active);
}

fn test_project_overview_filters_hidden_escaped_and_untrusted_names() {
    for name in ["src", "lib-web", "items.2", "work_dir"] { assert(tui::overview_label(name)); }
    for hidden in ["", ".env", "dir/name", "a\nb", "a\rb", "a\x1bb", "a\0b", "../folder", "[click](a)"] {
        assert(!tui::overview_label(hidden));
    }
    var chat = tui::Chat { .. };
    var c = acpclient::Client { session: "s", interactive: true, aster: true, .. };
    assert(tui::submit(chat, c, "/init") && chat.help == .Closed && !c.active);
    c.paired = true;
    c.active = true;
    assert(tui::submit(chat, c, "/init") && chat.help == .Closed);
    c.active = false;
    assert(tui::submit(chat, c, "/init ../other") && chat.help == .Closed && !c.active);
    assert(chat.history.len == 0);
}

fn test_extension_catalog_navigation_wraps_and_preserves_request_identity() {
    var kind = acpclient::Operation.Hooks;
    for next in [acpclient::Operation.Plugins, acpclient::Operation.Marketplace, acpclient::Operation.Skills,
                 acpclient::Operation.Workflows, acpclient::Operation.Hooks] {
        assert(tui::catalog_tab(kind, false) == next && tui::catalog_tab(next, true) == kind);
        kind = next;
    }
    assert(tui::catalog_tab(.Delete, true) == .None);
    assert(acpclient::topic(.Marketplace) == "marketplace");
    var c = acpclient::Client { session: "s", last_control: 4, interactive: true, paired: true, aster: true, .. };
    c.operation = acpclient::Control { kind: .Marketplace, id: 4, .. };
    let reply = """{"jsonrpc":"2.0","id":4,"result":{"schema":"aster.acp.session-resources.v1","sessionId":"s","topic":"plugins","items":[],"truncated":false}}""";
    assert(acpclient::dispatch(c, reply) == -1 && c.session.len == 0);
}

fn test_role_definitions_do_not_grant_worker_capabilities() {
    var spec = tui::role_spec();
    assert(definitions::parse("---\nname: guide\ndescription: File guide\n---\nRead this file.", "guide", false, spec));
    assert(spec.name[..] == "guide" && spec.prompt[..] == "Read this file." && spec.permissions.len == 0);
    var persona = tui::role_spec();
    assert(definitions::parse("instructions = \"Summarize changes.\"\n", "editor", true, persona));
    assert(persona.prompt[..] == "Summarize changes." && persona.description[..] == "Summarize changes.");
    for raw in ["---\nname: other\n---\nMismatch", "---\nname: guide\ntools: Shell\n---\nrun", "---\nname: guide\n---\n"] {
        var bad = tui::role_spec();
        assert(!definitions::parse(raw, "guide", false, bad));
    }
    for raw in ["", "instructions=\"\"", "instructions=\"safe\"\nmodel=\"other\""] {
        var bad = tui::role_spec();
        assert(!definitions::parse(raw, "guide", true, bad));
    }
    for name in ["", ".", "../profile", "user/x", "plan", "review", "skill", "general", "a b"] {
        assert(!definitions::name_ok(name));
    }
}

fn test_editor_and_delete_actions_require_an_idle_paired_session() {
    var c = acpclient::Client { session: "s", interactive: true, aster: true, .. };
    var chat = tui::Chat { .. };
    assert(tui::submit(chat, c, "/agents create editor") && chat.external == .Closed);
    c.paired = true;
    c.active = true;
    assert(tui::submit(chat, c, "/personas edit sample") && chat.external == .Closed);
    c.active = false;
    assert(tui::submit(chat, c, "/config-agents delete ../file") && chat.help == .Closed);
    assert(tui::submit(chat, c, "/personas default nope") && chat.help == .Closed);
    assert(tui::submit(chat, c, "/agents use general") && chat.help == .RoleConfirm);
    var draft = tui::Editor { .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::handle_key(chat, c, draft, esc) && chat.help == .Closed && !chat.done);
    assert(chat.history.len == 0 && !c.active);
}

fn test_definition_preview_is_text_and_rejects_terminal_control_sequences() {
    var spec = tui::role_spec();
    let basic = "---\nname: helper\ndescription: Review files\n---\n";
    assert(definitions::parse(str(basic, "Review\n\tsrc/"), "helper", false, spec));
    for text in ["show\x1b[2J", "hide\x07", "move\xc2\x9b2A"] {
        var bad = tui::role_spec();
        assert(!definitions::parse(str(basic, text), "helper", false, bad));
    }
}

fn test_recurring_interval_syntax_and_limits() {
    for pair in ["1s hello","60s hello","every 1 minute hello","hello every minute","hello every 60 seconds"] {
        let time, text = recurring::parse(pair);
        assert(time == 60 && text == "hello");
    }
    let a, msg = recurring::parse("30m check deploy status");
    assert(a == 1800 && msg == "check deploy status");
    let b, body = recurring::parse("1 hour check");
    assert(b == 3600 && body == "check");
    let c, prompt = recurring::parse("check every hour");
    assert(c == 3600 && prompt == "check");
    let d, title = recurring::parse("every 2 days collect status");
    assert(d == 172800 && title == "collect status");
    let none, draft = recurring::parse("check the build");
    assert(none == 0 && draft == "check the build");
    for bad in ["", "999999999999999999h x", "60s", "every 3 weeks x", "5m \n /exit", "0m x", "8d x", "x every 5m trailing"] {
        let invalid, _ = recurring::parse(bad);
        assert(invalid == -1);
    }
}

fn test_recurring_coalesces_and_expires_without_overlap() {
    var job = recurring::Job { owner: 0, number: 1, model: 0, next: 100, period: 60000, expires: 604800100, .. };
    assert(recurring::due(job, 100) && job.next == 60100);
    assert(!recurring::due(job, 60099));
    job.child.append("running");
    assert(!recurring::due(job, 60100) && job.next == 120100);
    job.child.clear();
    assert(recurring::due(job, 210100) && job.next == 240100);
    assert(!recurring::due(job, 604800100));
    var jobs: recurring::Job[>..] = [];
    jobs.push(job);
    job.owner = 2;
    jobs.push(job);
    assert(recurring::count(jobs, 0) == 1 && recurring::count(jobs, 2) == 1);
    recurring::erase(jobs, 0);
    assert(jobs.len == 1 && jobs[0].owner == 2 && recurring::count(jobs, 0) == 0);
}

fn test_loop_requires_a_paired_capability_and_asks_for_the_interval() {
    var client = acpclient::Client { session: "s", interactive: true, aster: true, .. };
    var action = acpclient::SessionAction.None;
    client.available_commands = str("""[{"name":"loop"}]""");
    assert(tui::session_request(client, "loop", "1h read", action).len == 0);
    client.paired = true;
    assert(tui::session_request(client, "loop", "1h read", action)[..] == "/loop 1h read");
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    assert(tui::edit_insert(draft, "/loop check the build"));
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    assert(tui::handle_key(chat, client, draft, enter));
    assert(!client.active && draft.text[..] == "/loop check the build every " && draft.cursor == draft.text.len);
    client.available_commands.clear();
    assert(tui::session_request(client, "loop", "1h read", action).len == 0);
}

fn test_workflow_validates_all_actions_before_first_call_and_binds_results_as_data() {
    var run = workflow::Run { .. };
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let args, err = json::parse("""{"target":"alpha","agent_budget":3}""", nodes, strings);
    assert(err.len == 0 && workflow::options(run, args, "--agent-budget 2", config::Control { .. }));
    let raw = """phase("Inspect"); let result = agent("Check " + args.target); agent("Summarize " + result.output);""";
    assert(workflow::program(run, raw, 0, args));
    assert(run.count == 2 && run.budget == 2 && run.steps[0].kind == .Phase);
    var out: u8[>..] = [];
    assert(workflow::expression(run, out) && out[..] == "Inspect" && workflow::commit(run, out));
    out.clear();
    assert(workflow::expression(run, out) && out[..] == "Check alpha");
    assert(workflow::commit(run, "x; agent(\"unexpected\")"));
    out.clear();
    assert(workflow::expression(run, out) && out[..] == "Summarize x; agent(\"unexpected\")");
    for bad in ["agent(\"x\"); launch();", "agent(args.missing)", "agent(next.output);", "agent(\"a\") agent(\"b\")",
                "agent(\"a\", #{ capability_mode: \"unrestricted\" });", "let a = \"x\"; let a = agent(\"y\");"] {
        var other = workflow::Run { .. };
        assert(!workflow::program(other, bad, 0, args));
    }
    for flag in ["--agent-budget 0", "--agent-budget 257", "--effort bogus", "--effort", "--other", "--agent-budget 1 --agent-budget 2"] {
        var invalid = workflow::Run { .. };
        assert(!workflow::options(invalid, args, flag, config::Control { .. }));
    }
}

fn test_workflow_runs_and_completion_cannot_select_unavailable_actions() {
    var client = acpclient::Client { session: "s", interactive: true, paired: true, aster: true, .. };
    client.available_commands = str("""[{"name":"workflow"}]""");
    let raw = """[{"handle":"review","summary":"running  Plan","canSave":true},{"handle":"review-2","summary":"paused","canSave":false}]""";
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let list, err = json::parse(raw, nodes, text);
    assert(err.len == 0 && acpclient::read_runs(list, client.workflow_rows));
    var chat = tui::Chat { .. };
    assert(tui::submit(chat, client, "/workflow runs") && chat.help == .WorkflowRuns && !client.active);
    assert(chat.save_run && chat.selected_run == 0);
    var draft = tui::Editor { .. };
    assert(tui::handle_key(chat, client, draft, ktui::KeyEvent { code: ktui::KeyCode.Down, .. }));
    assert(!chat.save_run && chat.selected_run == 1);
    var picker = tui::PickerMenu { .. };
    tui::picker_choices(picker, client, "/workflow save ", -1);
    assert(picker.rows.len == 1);
    var menu = tui::PickerMenu { .. };
    tui::picker_choices(menu, client, "/workflow stop ", -1);
    assert(menu.rows.len == 2);
    var flags = tui::PickerMenu { .. };
    tui::picker_choices(flags, client, "/workflow review --e", -1);
    assert(flags.rows.len == 1);
    for invalid in ["", "a b", "../../secret", "a\nb", "a\tb", "_workflow"] {
        assert(!acpclient::workflow_id(invalid));
    }
}

fn test_media_requires_unambiguous_advertised_tools_and_typed_results() {
    let image = """{"name":"mcp__art__image_gen","parameters":{"type":"object","properties":{"prompt":{"type":"string"}},"required":["prompt"]}}""";
    let video = """{"name":"mcp__art__image_to_video","parameters":{"type":"object","properties":{"description":{"type":"string"},"image_url":{"type":"string"}},"required":["description","image_url"]}}""";
    var still = media_tools::Binding { .. };
    var motion = media_tools::Binding { .. };
    assert(media_tools::resolve(image, false, still));
    assert(media_tools::resolve(str(image, ",", video), true, motion));
    assert(media_tools::arguments(motion, "clip", "https://example.invalid/a")[..] ==
           """{"description":"clip","image_url":"https://example.invalid/a"}""");
    var ambiguous = media_tools::Binding { .. };
    assert(!media_tools::resolve(str(image, ",", image), false, ambiguous));
    var missing = media_tools::Binding { .. };
    assert(!media_tools::resolve(image, true, missing));
    let text = """{"content":[{"type":"text","text":"https://example.invalid/fixture"}]}""";
    assert(media_tools::result(text, false)[..] == "https://example.invalid/fixture");
    for invalid in ["http://example.invalid", "file:///foo", "https://user@example.invalid/a", "https://host/\x1b[2J"] {
        assert(!media_tools::web_link(invalid));
    }
    assert(media_tools::result("""{"isError":true,"structuredContent":{"url":"https://example.invalid/"}}""", false).len == 0);
}

fn test_feedback_draft_schema_text_revision_and_selection() {
    let data = """{"schema_version":1,"drafts":[{"id":"alpha","title":"agent","details":"look again","type":"idea","created_at":1,"revision":4},{"id":"beta","text":"old","created_at":1,"revision":1}]}""";
    var item = feedback::Reference { .. };
    var kind = 0;
    var text: u8[>..] = [];
    assert(feedback::load(data, 0, item, kind, text));
    assert(item.id[..] == "alpha" && item.revision == 4 && kind == 1 && text[..] == "look again");
    text.clear();
    assert(feedback::load(data, 1, item, kind, text));
    assert(item.id[..] == "beta" && item.revision == 1 && kind == 0 && text[..] == "old");
    assert(!feedback::load(data, 2, item, kind, text));
    assert(!feedback::load("""{"schema_version":2,"drafts":[]}""", 0, item, kind, text));
    assert(feedback::valid("多行\ntext") && !feedback::valid("  ") && !feedback::valid("bad\x1b"));
}

fn test_privacy_team_policy_zdr_and_retention_defaults() {
    for reason in ["BLOCKED_REASON_NO_LOGS", "BLOCKED_REASON_NO_LOGS_MODERATED"] {
        let pref = privacy::profile(str("{\"userId\":\"u\",\"teamBlockedReasons\":[\"", reason,
                "\"],\"codingDataRetentionOptOut\":false,\"canAdministerTeam\":true}"));
        assert(pref.access == .Zdr && pref.opt_out);
    }
    let locked = privacy::profile("""{"userId":"a","principalType":"Team","teamId":"t","canAdministerTeam":false,"codingDataRetentionOptOut":false}""");
    assert(locked.access == .Admin && !locked.opt_out);
    let person = privacy::profile("""{"userId":"b","teamId":"personal","canAdministerTeam":false}""");
    assert(person.access == .Editable && person.opt_out);
    let unknown = privacy::profile("""{"userId":"a","principalType":"Team","teamId":"t","canAdministerTeam":null}""");
    assert(unknown.access == .Editable && unknown.opt_out);
    for data in ["{}", "null", """{"userId":"a","teamBlockedReasons":3}""",
                 """{"userId":"u","codingDataRetentionOptOut":"false"}"""] {
        let invalid = privacy::profile(data);
        assert(invalid.access == .Unavailable);
    }
}
