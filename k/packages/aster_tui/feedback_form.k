namespace tui;
import std;
import json;
import ktui;
import aster_cli.feedback;
import .editor;
import .welcome;
import .turn;

struct Report {
    browsing: bool = false,
    selected: i64 = 0,
    total: i64 = 0,
    category: i64 = 0,
    source: feedback::Reference = feedback::Reference { .. },
    drafts: u8[>..] = [],
}

fn report_send(report: const Report&, workspace: const u8[:], sid: const u8[:], message: const u8[:],
               note: u8[..128]&) -> bool {
    if !feedback::valid(message) {
        note = "Enter a report of at most 64 KiB";
        return false;
    }
    let from_draft = report.source.id.len > 0;
    let sent = feedback::submit(sid, message, report.category, from_draft);
    if sent && !from_draft { note = "Feedback sent"; return true; }
    let dir = feedback::directory(workspace, sid);
    let saved = feedback::save(dir, report.source, report.category, message, sent);
    if sent {
        note = if saved { "Feedback sent" } else { "Feedback sent. Check Drafts for a newer or locked copy." };
        return true;
    }
    note = if saved { "Send unconfirmed. Saved to Feedback Drafts." }
        else { "Send unconfirmed. Cannot save this draft. Copy your report before closing." };
    return saved;
}

fn report_switch(report: Report&, workspace: const u8[:], sid: const u8[:]) {
    report.browsing = !report.browsing;
    if !report.browsing { return; }
    report.selected = 0;
    report.drafts.clear();
    report.total = -1;
    if !feedback::read(feedback::directory(workspace, sid), report.drafts) { return; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(report.drafts, nodes, strings);
    if err.len == 0 { report.total = feedback::count(doc); }
}

fn reset_report_editor(draft: Editor&) {
    draft.text.clear();
    draft.killed.clear();
    draft.cursor = 0;
    draft.preferred_col = -1;
    draft.recall = -1;
}

fn report_key(report: Report&, draft: Editor&, workspace: const u8[:], sid: const u8[:],
              note: u8[..128]&, key: ktui::KeyEvent) -> bool {
    if key.kind == ktui::KeyEventKind.Release { return false; }
    let code = key.code;
    let ctrl = key.modifiers == ktui::CONTROL;
    if code == ktui::KeyCode.Esc || (ctrl && code.is_char('c')) { return true; }
    if (ctrl && (code == ktui::KeyCode.Tab || code.is_char('d'))) || code == ktui::KeyCode.BackTab {
        report_switch(report, workspace, sid);
    } else if report.browsing {
        if code == ktui::KeyCode.Up { report.selected = max(report.selected - 1, 0); }
        else if code == ktui::KeyCode.Down && report.selected + 1 < report.total { report.selected++; }
        else if code == ktui::KeyCode.Enter && report.total > 0 {
            var message: u8[>..] = [];
            if feedback::load(report.drafts, report.selected, report.source, report.category, message) {
                reset_report_editor(draft);
                edit_insert(draft, message);
                report.browsing = false;
            } else { note = "Could not open draft"; }
        }
    } else if code == ktui::KeyCode.Tab { report.category = (report.category + 1) % 3; }
    else if code == ktui::KeyCode.Enter {
        if key.modifiers == 0 { return report_send(report, workspace, sid, trim(draft.text[..]), note); }
        if draft.text.len < feedback::MAX_TEXT { edit_insert(draft, "\n"); }
    } else {
        let inserts = match code { Char => !ctrl || code.is_char('y'), _ => false, };
        if inserts && draft.text.len >= feedback::MAX_TEXT { note = "Report limit is 64 KiB"; }
        else { editor_key(draft, key, note); }
    }
    return false;
}

fn render_report(frame: ktui::Frame&, report: const Report&, draft: const Editor&, note: const u8[:]) {
    let area = frame.area();
    let width = area.width as i64;
    let rows = area.height as i64;
    let top = area.y as i64;
    let end = top + rows - 1;
    if width < 10 || rows < 3 { frame.render_widget("Esc close"); return; }
    let category = if report.category == 1 { "Idea" } else if report.category == 2 { "Missing capability" } else { "Bug" };
    let title = if report.browsing { str("Feedback   Write   [Drafts]") }
        else { str("Feedback   [Write]   Drafts     Type  ", category) };
    frame.buffer.set_stringn(0, top, title, width, gray(245).bold());
    let hint = if note.len > 0 { note } else if report.browsing { "Esc close   Ctrl+Tab Write   ↑↓ select   Enter review" }
        else { "Esc close   Enter send   Tab type   Ctrl+Tab Drafts   Ctrl+d switch tabs" };
    frame.buffer.set_stringn(0, end, hint, width, gray(200));
    if !report.browsing {
        if rows >= 4 {
            frame.buffer.set_stringn(0, top + 1, "Send this report and session ID only. No transcript or files.", width, gray(180));
        }
        render_followup(frame, draft, "", false, width, end, 0, max(1, rows - 3), true, "Describe the issue or idea");
        return;
    }
    if report.total <= 0 {
        frame.buffer.set_stringn(0, top + 1, if report.total < 0 { "Drafts unavailable" } else { "No saved drafts." }, width, gray(190));
        return;
    }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(report.drafts, nodes, strings);
    let items = json::member(doc, "drafts");
    guard items else { return; }
    let first = max(0, min(report.selected - (rows - 2) / 2, report.total - rows + 2));
    var pos = 0;
    json::each(items) { item =>
        if pos >= first && pos < first + rows - 2 {
            let label, _, _ = split_once(trim(feedback::title(item)), '\n');
            let active = report.selected == pos;
            frame.buffer.set_stringn(0, top + 1 + pos - first, str(if active { "› " } else { "  " }, trim(label)),
                width, if active { gray(245).bold() } else { gray(190) });
        }
        pos++;
    }
}
