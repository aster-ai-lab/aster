import std;
import aster_tui.editor;

fn test_tui_editor_moves_by_extended_grapheme() {
    for symbol in ["中", "é", "👩🏽‍💻", "👨‍👩‍👧‍👦", "🇨🇳", "क्क", "\r\n"] {
        var draft = tui::Editor { .. };
        assert(tui::edit_insert(draft, str("a", symbol, "b")));
        tui::edit_left(draft);
        assert(draft.cursor == 1 + symbol.len);
        tui::edit_left(draft);
        assert(draft.cursor == 1);
        tui::edit_right(draft);
        assert(draft.cursor == 1 + symbol.len);
        tui::edit_backspace(draft);
        assert(draft.text[..] == "ab" && draft.cursor == 1);
    }
}

fn test_tui_editor_insert_merges_neighbors_and_keeps_suffix() {
    var draft = tui::Editor { .. };
    assert(tui::edit_insert(draft, "👩💻!"));
    tui::edit_left(draft);
    tui::edit_left(draft);
    assert(tui::edit_insert(draft, "\xe2\x80\x8d"));
    assert(draft.text[..] == "👩‍💻!" && draft.cursor == draft.text.len - 1);
    tui::edit_backspace(draft);
    assert(draft.cursor == 0 && draft.text[..] == "!");
    tui::edit_left(draft);
    tui::edit_backspace(draft);
    assert(draft.cursor == 0 && draft.text[..] == "!");
    tui::edit_right(draft);
    tui::edit_right(draft);
    assert(draft.cursor == 1);
    tui::edit_backspace(draft);
    assert(draft.text.len == 0 && draft.cursor == 0);
}

fn test_tui_editor_resegments_after_deletion() {
    var draft = tui::Editor { .. };
    assert(tui::edit_insert(draft, "🇨x🇳"));
    tui::edit_left(draft);
    tui::edit_backspace(draft);
    assert(draft.text[..] == "🇨🇳" && draft.cursor == draft.text.len);
    tui::edit_backspace(draft);
    assert(draft.text.len == 0 && draft.cursor == 0);
}

fn test_tui_editor_rejects_malformed_and_control_input_atomically() {
    for invalid in ["x\0", "x\x1b[2J", "x\xe4\xb8", "x\xc0\x80", "x\xc2\x9b"] {
        var draft = tui::Editor { .. };
        assert(tui::edit_insert(draft, "a\tb\nc"));
        tui::edit_left(draft);
        assert(!tui::edit_insert(draft, invalid));
        assert(draft.text[..] == "a\tb\nc" && draft.cursor == 4);
    }
}

fn test_tui_editor_delete_moves_over_a_whole_cluster() {
    for symbol in ["中", "é", "👩🏽‍💻", "👨‍👩‍👧‍👦", "🇨🇳", "क्क", "\r\n"] {
        var draft = tui::Editor { .. };
        assert(tui::edit_insert(draft, str("a", symbol, "b")));
        tui::edit_delete(draft);
        assert(draft.cursor == draft.text.len);
        tui::edit_left(draft);
        tui::edit_left(draft);
        tui::edit_delete(draft);
        assert(draft.text[..] == "ab" && draft.cursor == 1);
    }
    var draft = tui::Editor { .. };
    assert(tui::edit_insert(draft, "🇨x🇳"));
    tui::edit_left(draft);
    tui::edit_left(draft);
    tui::edit_delete(draft);
    assert(draft.text[..] == "🇨🇳" && draft.cursor == draft.text.len);
}

fn test_tui_editor_vertical_keeps_display_column_without_splitting_crlf() {
    var draft = tui::Editor { .. };
    assert(tui::edit_insert(draft, "a界b\r\nx\n1234"));
    tui::edit_vertical(draft, true);
    assert(draft.cursor == "a界b\r\nx".len);
    tui::edit_vertical(draft, true);
    assert(draft.cursor == "a界b".len);
    tui::edit_left(draft);
    tui::edit_vertical(draft, false);
    tui::edit_vertical(draft, false);
    assert(draft.cursor == draft.text.len - 1);
    tui::edit_vertical(draft, false);
    assert(draft.cursor == draft.text.len);
    tui::edit_vertical(draft, true);
    tui::edit_vertical(draft, true);
    tui::edit_vertical(draft, true);
    assert(draft.cursor == 0);
}
