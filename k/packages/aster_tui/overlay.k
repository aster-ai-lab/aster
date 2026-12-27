namespace tui;
import std;
import ktui;
import .welcome;

enum Overlay { Off, Scroll, Fps, Log }

// Retain only event kinds, never text, key values, paths or model responses.
struct Hud {
    start: i64 = 0,
    frames: i64 = 0,
    fps: i64 = 0,
    events: u8[>..] = [],
}

fn hud_event(hud: Hud&, event: const u8[:]) {
    if hud.events.len > 56 {
        var cut = 0;
        while cut < hud.events.len && hud.events[cut] != ' ' { cut++; }
        let tail = str(hud.events[min(cut + 1, hud.events.len)..]);
        hud.events.clear();
        hud.events.append(tail);
    }
    if hud.events.len > 0 { hud.events.push(' '); }
    hud.events.append(event);
}

fn render_hud(frame: ktui::Frame&, hud: Hud&, overlay: Overlay, now: i64, scroll: i64, blocks: i64) {
    let area = frame.area();
    let width = area.width as i64;
    if width < 5 || area.height < 4 { return; }
    var line: u8[>..] = [];
    if overlay == .Fps {
        if hud.start == 0 { hud.start = now; }
        if now - hud.start >= 1000000000 {
            hud.fps = hud.frames * 1000000000 / (now - hud.start);
            hud.frames = 0;
            hud.start = now;
        }
        hud.frames++;
        format(line, "FPS ", hud.fps);
    } else if overlay == .Scroll {
        format(line, "Scroll ", scroll, "  blocks ", blocks, "  ", width, "x", area.height as i64);
    } else if overlay == .Log {
        format(line, "Events ", hud.events[max(0, hud.events.len - max(0, width - 7))..]);
    } else { return; }
    let left = max(0, width - line.len);
    frame.buffer.set_stringn(left, area.y, line, width - left, gray(245).bold());
}
