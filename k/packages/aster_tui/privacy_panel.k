namespace tui;
import std;
import ktui;
import aster_cli.privacy;
import .welcome;
import .appearance;

const PRIVACY_TITLE = "Coding data, retention, and training";

fn render_privacy(frame: ktui::Frame&, pref: const privacy::Preference&) {
    if pref.choosing {
        let options: const u8[:][2] = ["Opt in", "Opt out"];
        render_options(frame, PRIVACY_TITLE, options, if pref.selected { 1 } else { 0 });
        return;
    }
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    let top = area.y as i64;
    if w < 5 || h < 3 { frame.render_widget("Esc close"); return; }
    frame.buffer.set_stringn(0, top, "Settings   Privacy", w, gray(245).bold());
    let status = if pref.access == .Zdr { "ZDR" }
        else if pref.access == .SignIn { "Sign in to manage this setting" }
        else if pref.access == .Unavailable { "Unavailable" }
        else if pref.opt_out { "Opt out" } else { "Opt in" };
    let row = str(if pref.access == .Editable { "› " } else { "  " }, PRIVACY_TITLE, "   ", status,
        if pref.access == .Admin { " · Admin Managed" } else { "" }, "\n", pref.notice[..],
        "\nControls coding data retention and training. Does not change telemetry, trace upload or external OTEL.");
    frame.render_widget(ktui::paragraph(row).with_wrap(), ktui::rect(0, top + 1, w, h - 2));
    let hint = if pref.access == .Editable { "Esc close   Enter choose   r reload" } else { "Esc close   r reload" };
    frame.buffer.set_stringn(0, top + h - 1, hint, w, gray(200));
}

fn privacy_key(pref: privacy::Preference&, key: ktui::KeyEvent) -> bool {
    if key.kind != ktui::KeyEventKind.Press { return false; }
    let code = key.code;
    if code == ktui::KeyCode.Esc || (key.modifiers == ktui::CONTROL && code.is_char('c')) {
        if !pref.choosing { return true; }
        pref.choosing = false;
        return false;
    }
    if key.modifiers != 0 { return false; }
    if !pref.choosing && code.is_char('r') { pref = privacy::fetch(); }
    else if pref.access == .Editable {
        if code == ktui::KeyCode.Enter {
            if pref.choosing { privacy::apply(pref); }
            else { pref.selected = pref.opt_out; pref.choosing = true; pref.notice.clear(); }
        } else if pref.choosing && code == ktui::KeyCode.Up { pref.selected = false; }
        else if pref.choosing && code == ktui::KeyCode.Down { pref.selected = true; }
    }
    return false;
}
