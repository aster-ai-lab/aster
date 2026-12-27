namespace tui;
import std;
import os;
import ktui;
import aster_cli.login_flow;
import aster_cli.auth_cache;
import .welcome;

struct LoginPanel {
    flow: signin::Flow = signin::Flow { .. },
    leaving: bool = false,
    notice: u8[..160] = "",
    offset: i64 = 0,
}

fn login_open(panel: LoginPanel&, leaving: bool) {
    signin::finish(panel.flow, .Ready);
    panel.leaving = leaving;
    panel.notice.clear();
    panel.offset = 0;
}

fn login_progress(panel: LoginPanel&) -> bool {
    if panel.flow.status != .Pending { return false; }
    signin::advance(panel.flow);
    if panel.flow.status == .Pending { return false; }
    panel.offset = 0;
    return true;
}

fn login_render(frame: ktui::Frame&, panel: LoginPanel&) {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    let top = area.y as i64;
    let waiting = panel.flow.status == .Pending;
    let title = if panel.leaving { "Sign out of Aster" } else { "Aster sign-in" };
    frame.buffer.set_stringn(0, top, title, w, gray(245).bold());
    var text: u8[>..] = [];
    if panel.notice.len > 0 { format(text, panel.notice[..], "\n"); }
    if panel.leaving {
        text.append("Remove the cached session for this account?\nOther accounts, API keys and local conversations will be kept.");
    } else if waiting {
        if panel.flow.device { format(text, "Enter code ", panel.flow.user_code[..], "\n"); }
        format(text, "Open ", panel.flow.link[..], "\nWaiting for authorization.");
    } else {
        format(text, signin::message(panel.flow.status), "\n");
        if panel.flow.status != .SignedIn {
            text.append("Enter   Open a browser\nd       Use a device code");
        }
    }
    let pane = ktui::paragraph(text).with_wrap();
    panel.offset = min(panel.offset, max(0, pane.line_count(w) - (h - 2)));
    frame.render_widget(pane.with_scroll(0, panel.offset), ktui::rect(0, top + 1, w, h - 2));
    let hint = if panel.leaving { "Esc close   y sign out" }
        else if waiting { "Esc cancel   ↑↓ scroll" } else { "Esc close   ↑↓ scroll" };
    frame.buffer.set_stringn(0, top + h - 1, hint, w, gray(200));
}

fn login_key(panel: LoginPanel&, key: ktui::KeyEvent) -> bool {
    if key.kind != ktui::KeyEventKind.Press { return false; }
    let code = key.code;
    if code == ktui::KeyCode.Esc || (key.modifiers == ktui::CONTROL && code.is_char('c')) {
        signin::finish(panel.flow, .Cancelled);
        return true;
    }
    if key.modifiers != 0 { return false; }
    if code == ktui::KeyCode.Up { panel.offset = max(0, panel.offset - 1); return false; }
    if code == ktui::KeyCode.Down { panel.offset++; return false; }
    if panel.leaving {
        if !code.is_char('y') { return false; }
        var deployment: u8[>..] = [];
        let active = env("GROK_DEPLOYMENT_KEY", deployment) && deployment.len > 0;
        let result = account::remove_current();
        panel.offset = 0;
        if result == .Failed { panel.notice = "Sign-out failed. Check the account file and lock."; }
        else if result == .Environment { panel.notice = "Unset GROK_AUTH to sign out."; }
        else {
            panel.leaving = false;
            panel.notice = if result == .Removed { "Signed out." } else { "No cached session." };
            if active { panel.notice.append(" A deployment key is still active."); }
        }
        return false;
    }
    if panel.flow.status == .Pending { return false; }
    if panel.flow.status == .SignedIn { return code == ktui::KeyCode.Enter; }
    let device = code.is_char('d');
    if device || code == ktui::KeyCode.Enter {
        panel.notice.clear();
        panel.offset = 0;
        signin::start(panel.flow, device);
    }
    return false;
}
