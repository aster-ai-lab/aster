import std;
import ktui;
import aster_tui;
import aster_acp_client;

fn queue_three(chat: tui::Chat&, client: acpclient::Client&, draft: tui::Editor&) {
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    for index in 3 {
        let message = if index == 0 { "one" } else if index == 1 { "two\n界|é" } else { "three" };
        tui::handle_paste(chat, draft, message);
        assert(tui::handle_key(chat, client, draft, enter));
        assert(draft.text.len == 0 && draft.cursor == 0);
    }
    assert(tui::queue_count(chat) == 3 && tui::ready_followup(chat));
    assert(tui::queue_text(chat, 0) == "one");
    assert(tui::queue_text(chat, 1) == "two\n界|é");
    assert(tui::queue_text(chat, 2) == "three");
}

fn test_queue_edit_or_restore_middle_preserves_both_neighbors() {
    var client = acpclient::Client { active: true, .. };
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    queue_three(chat, client, draft);
    let up = ktui::KeyEvent { code: ktui::KeyCode.Up, .. };
    let edit = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'e' }, .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    for cancel in [true, false] {
        assert(tui::handle_key(chat, client, draft, up));
        assert(chat.queue_mode == .Selected && chat.queue_index == 2);
        assert(tui::handle_key(chat, client, draft, up));
        assert(tui::handle_key(chat, client, draft, edit));
        assert(!tui::ready_followup(chat) && draft.text[..] == "two\n界|é");
        tui::handle_paste(chat, draft, "-edited");
        assert(tui::handle_key(chat, client, draft, if cancel { esc } else { enter }));
        assert(chat.queue_mode == .Composer && tui::ready_followup(chat));
        assert(draft.text.len == 0 && draft.cursor == 0);
        assert(tui::queue_text(chat, 1) == (if cancel { "two\n界|é" } else { "two\n界|é-edited" }));
    }
    for index in 3 {
        let message = if index == 0 { "one" } else if index == 1 { "two\n界|é-edited" } else { "three" };
        assert(tui::queue_text(chat, 0) == message);
        tui::queue_remove(chat, 0);
    }
    assert(tui::queue_count(chat) == 0 && !tui::ready_followup(chat));
}

fn test_queue_move_and_delete_keeps_focus_on_a_live_row() {
    var client = acpclient::Client { active: true, .. };
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    queue_three(chat, client, draft);
    let up = ktui::KeyEvent { code: ktui::KeyCode.Up, .. };
    let move_up = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'K' }, modifiers: ktui::SHIFT, .. };
    let move_down = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'J' }, .. };
    let del = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: 'x' }, .. };
    assert(tui::handle_key(chat, client, draft, up));
    for _ in 3 { assert(tui::handle_key(chat, client, draft, move_up)); }
    assert(chat.queue_index == 0 && tui::queue_text(chat, 0) == "three");
    assert(tui::handle_key(chat, client, draft, move_down));
    assert(chat.queue_index == 1 && tui::queue_text(chat, 1) == "three");
    assert(tui::handle_key(chat, client, draft, del));
    assert(chat.queue_index == 1 && tui::queue_text(chat, 1) == "two\n界|é");
    assert(tui::handle_key(chat, client, draft, del));
    assert(chat.queue_index == 0 && tui::queue_text(chat, 0) == "one");
    assert(tui::handle_key(chat, client, draft, del));
    assert(chat.queue_mode == .Composer && !tui::ready_followup(chat));
}

fn test_failed_send_restores_middle_and_pauses_automatic_delivery() {
    var client = acpclient::Client { active: true, kind: .Prompt, request: 8, interject_request: 9, .. };
    var chat = tui::Chat { interjection_index: 1, .. };
    var draft = tui::Editor { .. };
    queue_three(chat, client, draft);
    tui::queue_remove(chat, 1);
    chat.interjection.append("corrected");
    assert(!tui::ready_followup(chat));
    let nack = """{"jsonrpc":"2.0","id":9,"error":{"code":-32602,"message":"not active"}}""";
    assert(acpclient::dispatch(client, nack) == 5);
    assert(tui::apply_update(chat, client, nack, 5));
    assert(chat.queue_paused && !tui::ready_followup(chat) && chat.interjection.len == 0);
    assert(tui::queue_count(chat) == 3 && tui::queue_text(chat, 1) == "corrected");
    let up = ktui::KeyEvent { code: ktui::KeyCode.Up, .. };
    assert(tui::handle_key(chat, client, draft, up));
    assert(draft.text[..] == "corrected" && !tui::ready_followup(chat));
    assert(tui::queue_count(chat) == 2);
    assert(tui::queue_text(chat, 0) == "one" && tui::queue_text(chat, 1) == "three");
}

fn test_session_info_uses_the_connected_session_and_does_not_submit() {
    var client = acpclient::Client { session: "session-xyz", .. };
    client.current_model.append("local/model");
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    tui::handle_paste(chat, draft, "/session-info");
    let enter = ktui::KeyEvent { code: ktui::KeyCode.Enter, .. };
    let esc = ktui::KeyEvent { code: ktui::KeyCode.Esc, .. };
    assert(tui::handle_key(chat, client, draft, enter));
    assert(chat.session_info && !client.active && draft.text.len == 0);
    let info = tui::session_details(client, "/dir 名", "0.1");
    assert(info[..] == "  Shell version: 0.1\n  Session ID: session-xyz\n  Working directory: /dir 名\n  Model: local/model");
    tui::handle_paste(chat, draft, "/quit");
    assert(tui::handle_key(chat, client, draft, enter));
    assert(tui::handle_key(chat, client, draft, esc));
    assert(!chat.session_info && !chat.done && chat.prompts.len == 0 && draft.text.len == 0);
}

fn test_composer_line_edits_and_yank_preserve_graphemes() {
    var chat = tui::Chat { .. };
    var draft = tui::Editor { .. };
    var client = acpclient::Client { .. };
    tui::handle_paste(chat, draft, "start\r\n中é!\nend");
    for ch in "abu" {
        let key = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: ch }, modifiers: ktui::CONTROL, .. };
        assert(tui::handle_key(chat, client, draft, key));
    }
    assert(draft.text[..] == "start\r\n\nend" && draft.killed[..] == "中é!");
    for ch in "yabfek" {
        let key = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: ch }, modifiers: ktui::CONTROL, .. };
        assert(tui::handle_key(chat, client, draft, key));
    }
    assert(draft.text[..] == "start\r\n中é!end" && draft.killed[..] == "\n");
    for ch in "au" {
        let key = ktui::KeyEvent { code: ktui::KeyCode.Char { ch: ch }, modifiers: ktui::CONTROL, .. };
        assert(tui::handle_key(chat, client, draft, key));
    }
    assert(draft.text[..] == "start中é!end" && draft.killed[..] == "\r\n" && draft.cursor == 5);
}

fn test_session_model_uses_advertised_label_without_changing_identity() {
    var client = acpclient::Client { kind: .Create, active: true, request: 1, .. };
    let reply = """{"jsonrpc":"2.0","id":1,"result":{"sessionId":"s","models":{"currentModelId":"local/id","availableModels":[{"modelId":"other","name":"Unrelated"},{"modelId":"local/id","name":"local · 演示"}]}}}""";
    assert(acpclient::dispatch(client, reply) == 2);
    assert(client.current_model[..] == "local/id" && acpclient::display_model(client) == "local · 演示");
    let change = """{"jsonrpc":"2.0","method":"_aster/models/update","params":{"currentModelId":"local/next","availableModels":[{"modelId":"local/next","name":"bad\u001b[2J"}]}}""";
    assert(acpclient::dispatch(client, change) == 1);
    assert(acpclient::display_model(client) == "local/next");
}
