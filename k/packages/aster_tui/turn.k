namespace tui;
import std;
import os;
import time;
import ktui;
import .editor;
import .welcome;

enum BlockRole { User, Assistant, Tool, Outcome }
enum Phase { Thinking, Planning, Responding, Tool }

struct TurnBlock {
    role: BlockRole,
    start: i64,
    end: i64,
    stamp: u8[..12] = "",
    elapsed: i64 = -1,
}

struct Transcript {
    compact: bool = false,
    timestamps: bool = true,
    multiline: bool = false,
    timeline: bool = false,
    jump_to: i64 = -1,
    jump_offset: i64 = 0,
    started: i64 = 0,
    phase: Phase = .Thinking,
    phase_start: i64 = 0,
    stream_start: i64 = 0,
    stream_bytes: i64 = 0,
    tokens: i64 = 0,
    stop_x: i64 = -1,
    stop_y: i64 = -1,
    tip_until: i64 = 0,
    match_start: i64 = -1,
    match_end: i64 = -1,
}

fn start_turn(view: Transcript&) {
    view.started = clock_ns();
    view.phase_start = view.started;
    view.phase = .Thinking;
    view.stream_start = 0;
    view.stream_bytes = 0;
}

fn set_phase(view: Transcript&, phase: Phase, now: i64) {
    if phase != view.phase {
        view.phase = phase;
        view.phase_start = now;
    }
}

fn message_block(view: Transcript&, entries: TurnBlock[>..]&, role: BlockRole, start: i64, end: i64) {
    if end <= start { return; }
    let now = clock_ns();
    if role == .Assistant || role == .Tool {
        let phase = if role == .Tool { Phase.Tool } else { Phase.Responding };
        set_phase(view, phase, now);
        if role == .Tool {
            view.stream_start = 0;
            view.stream_bytes = 0;
        } else if view.started != 0 {
            if view.stream_start == 0 { view.stream_start = now; }
            view.stream_bytes += end - start;
        }
    }
    // Stream notifications extend the existing reply, preserving its first timestamp.
    let last = entries.len - 1;
    if role == .Assistant && last >= 0 && entries[last].role == role && entries[last].end == start {
        entries[last].end = end;
        return;
    }
    var item = TurnBlock { role: role, start: start, end: end, .. };
    if role == .User || role == .Assistant {
        let date, ok = time::local_datetime();
        if ok {
            let hour = ((date.hour as i64) + 11) % 12 + 1;
            format(item.stamp, "  ", hour, ":", if date.minute < 10 { "0" } else { "" },
                   date.minute as i64, if date.hour < 12 { " AM" } else { " PM" });
        }
    }
    entries.push(item);
}

fn turn_time(ns: i64) -> u8[>..] {
    let seconds = ns / 1000000000;
    if seconds < 10 {
        let tenths = (ns + 50000000) / 100000000;
        return str(tenths / 10, ".", tenths % 10, "s");
    }
    if seconds < 60 { return str(seconds, "s"); }
    if seconds < 3600 { return str(seconds / 60, "m", seconds % 60, "s"); }
    return str(seconds / 3600, "h", seconds / 60 % 60, "m");
}

fn usage_caption(view: const Transcript&, now: i64, active: bool) -> u8[>..] {
    let tokens = view.tokens;
    var caption = str("Σ ");
    if tokens < 1000 { format(caption, tokens); }
    else {
        let divisor = if tokens < 1000000 { 100 } else { 100000 };
        let tenths = tokens / divisor + (if tokens % divisor >= divisor / 2 { 1 } else { 0 });
        format(caption, tenths / 10);
        if tenths % 10 > 0 { format(caption, ".", tenths % 10); }
        caption.push(if tokens < 1000000 { 'k' } else { 'M' });
    }
    caption.append(" tokens");
    if active && view.stream_start > 0 && now - view.stream_start >= 250000000 {
        // Same live estimate as the pager: four UTF-8 bytes per visible token.
        let span = now - view.stream_start;
        let rate = (view.stream_bytes * 2500000000 + span / 2) / span;
        format(caption, " · ≈", rate / 10, ".", rate % 10, " tok/s");
    }
    return caption;
}

fn activity_label(phase: Phase, stopping: bool) -> const u8[:] {
    if stopping { return "Cancelling"; }
    return match phase {
        Thinking => "Thinking",
        Planning => "Preparing the goal plan",
        Responding => "Responding",
        Tool => "Running tool",
    };
}

fn spinner(index: i64) -> const u8[:] {
    let frames: const u8[:][8] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧"];
    return frames[index % frames.len];
}

fn render_turn_status(buf: ktui::Buffer&, view: Transcript&, w: i64, y: i64, now: i64,
                      animation: i64, stopping: bool) {
    let phase = w - 2 >= 60;
    let timer = turn_time(now - view.started);
    let right = str(if phase { "turn " } else { "" }, timer[..], " [stop]");
    let stop = max(1, w - 1 - right.len);
    let label = str(spinner(animation / 4), " ", activity_label(view.phase, stopping), "…");
    let x = buf.set_stringn(3, y, label, stop - 4, gray(200));
    if phase {
        let elapsed = turn_time(now - view.phase_start);
        buf.set_stringn(x, y, str(" ", elapsed[..]), stop - x - 1, gray(108));
    }
    buf.set_stringn(stop, y, right, w - 2, gray(108));
    if stop + right.len == w - 1 {
        view.stop_x = w - 7;
        view.stop_y = y;
    }
}

fn followup_hints(buf: ktui::Buffer&, w: i64, y: i64, compact: bool, active: bool) {
    let keys: const u8[:][4] = ["Ctrl+c", "Ctrl+p", "Ctrl+x", "PgUp/PgDn"];
    let actions: const u8[:][4] = [if active { ":cancel" } else { ":exit" }, ":commands", ":shortcuts", ":scroll"];
    buf.set_style(ktui::rect(1, y, w - 2, 1), gray(108));
    var x = 1;
    for key, i in keys {
        if active && (i == 1 || i == 2) { continue; }
        if compact && i == 3 { break; }
        let gap = if i == 0 { 0 } else { 5 };
        if x + gap + key.len + actions[i].len >= w { break; }
        if gap > 0 { x = buf.set_string(x, y, "  │  ", gray(108).dim()); }
        x = buf.set_string(x, y, key, gray(200).bold());
        x = buf.set_string(x, y, actions[i], gray(108));
    }
}

fn render_followup(frame: ktui::Frame&, draft: const Editor&, suggestion: const u8[:],
                   active: bool, w: i64, bottom: i64, padding: i64, max_lines: i64, multiline: bool,
                   placeholder: const u8[:] = "") -> i64 {
    let width = w - 6;
    var start = line_start(draft.text, draft.cursor);
    var y = bottom - padding - 1;
    var first = start;
    var last = line_end(draft.text, draft.cursor);
    var lines = 1;
    while lines < max_lines && last < draft.text.len {
        last = line_end(draft.text, last + (if draft.text[last] == '\r' { 2 } else { 1 }));
        lines++;
        y--;
    }
    while lines < max_lines && first > 0 {
        first = line_start(draft.text, first - 1);
        lines++;
    }
    let top = bottom - padding * 2 - lines;
    frame.buffer.set_style(ktui::rect(1, top, w - 2, bottom - top),
        gray(245).bg(ktui::Color.Rgb { r: 36, g: 36, b: 36 }));
    frame.buffer.set_string(2, top + padding, "→ ", gray(200));
    var cells = ktui::string_width(draft.text[start..draft.cursor]);
    while cells >= width && start < draft.cursor {
        let next, count = ktui::next_grapheme(draft.text, start);
        cells -= count;
        start = next;
    }
    var at = first;
    for i in lines {
        let row = top + padding + i;
        let end = line_end(draft.text, at);
        let visible = if row == y { start } else { at };
        frame.buffer.set_stringn(4, row, draft.text[visible..end], width, gray(245));
        if end == draft.text.len { break; }
        at = end + (if draft.text[end] == '\r' { 2 } else { 1 });
    }
    if suggestion.len > 0 {
        frame.buffer.set_stringn(4 + cells, y, suggestion, width - cells, gray(108));
    } else if draft.text.len == 0 {
        let hint = if placeholder.len > 0 { placeholder } else if active && multiline { "Queue a follow-up (Shift+Enter: queue · Ctrl+Enter: send now)" }
            else if active { "Queue a follow-up (Enter: queue · Ctrl+Enter: send now)" }
            else if multiline { "Add a follow-up (Shift+Enter: send)" }
            else { "Add a follow-up" };
        let cut = ktui::string_width(hint) > width - 1;
        let end = frame.buffer.set_stringn(5, y, hint, width - (if cut { 2 } else { 1 }), gray(108));
        if cut { frame.buffer.set_string(end, y, "…", gray(108)); }
    }
    frame.set_cursor_position(ktui::Position { x: (4 + cells) as u16, y: y as u16 });
    return top;
}

fn render_timeline(buf: ktui::Buffer&, entries: const TurnBlock[:], history: const u8[:],
                   left: i64, width: i64, top: i64, bottom: i64) {
    if bottom <= top { return; }
    buf.set_stringn(left, top, "Timeline", width, gray(245).bold());
    var count = 0;
    for item in entries { if item.role == .User { count++; } }
    var row = top + 1;
    var number = 0;
    for item in entries {
        if item.role != .User { continue; }
        number++;
        if count - number >= bottom - top - 1 { continue; }
        let text = history[item.start..item.end];
        let at = buf.set_stringn(left, row, str(number, ". "), width, gray(127));
        if at < left + width { buf.set_stringn(at, row, text[..line_end(text, 0)], left + width - at, gray(200)); }
        row++;
    }
}

fn render_transcript(buf: ktui::Buffer&, view: Transcript&, entries: const TurnBlock[:], history: const u8[:],
                     scroll: i64&, w: i64, h: i64, top: i64, end: i64) {
    let compact = view.compact || h <= 20;
    let right = w - (if compact { 3 } else { 4 });
    let stamp = if view.timestamps && right - 4 >= 20 { 10 } else { 0 };
    let height = end - top;
    var offsets: i64[>..] = [];
    var total = 0;
    // Measure from the newest item back, stopping once the viewport is full.
    var first = entries.len;
    var highlight = -1;
    let target = view.jump_to;
    view.jump_to = -1;
    while first > 0 && (total < height + scroll || (target >= 0 && first > target)) {
        first--;
        let item = entries[first];
        let user = item.role == .User;
        let inset = if user && !view.compact && h > 16 { 1 } else { 0 };
        let left = if user && !compact { 6 } else { 4 };
        let gutter = if item.stamp.len > 0 { stamp } else { 0 };
        let rows = if item.elapsed >= 0 { 1 }
            else { max(1, ktui::paragraph(history[item.start..item.end]).with_wrap().line_count(right - left - gutter)) };
        if !view.compact && offsets.len > 0 { total++; }
        total += rows + 2 * inset;
        offsets.push(total);
        if first == target && view.match_start >= 0 {
            let line = line_start(history, view.match_start);
            let before = history[item.start..max(item.start, line)];
            let head = history[max(item.start, line)..view.match_start];
            let width = right - left - gutter;
            let lines_before = if before.len == 0 { 0 }
                else { ktui::paragraph(before[..before.len-1]).with_wrap().line_count(width) };
            highlight = inset + lines_before + max(0, ktui::paragraph(head).with_wrap().line_count(width) - 1);
            scroll = max(0, total - highlight - height / 2 - 1);
        } else if first == target {
            let before = history[item.start..item.start + min(view.jump_offset, item.end - item.start)];
            let skipped = if before.len == 0 { 0 }
                else { max(0, ktui::paragraph(before).with_wrap().line_count(right - left - gutter) - 1) };
            scroll = max(0, total - height - skipped);
        }
    }
    scroll = min(scroll, max(0, total - height));
    let origin = top + min(0, height - total + scroll);
    for i in first..entries.len {
        let item = entries[i];
        let idx = entries.len - 1 - i;
        let y = origin + total - offsets[idx];
        let bottom = if idx == 0 { origin + total } else { origin + total - offsets[idx - 1] - (if view.compact { 0 } else { 1 }) };
        if y >= end { break; }
        if bottom <= top { continue; }
        if item.elapsed >= 0 {
            let elapsed = turn_time(item.elapsed);
            buf.set_stringn(4, y, str("Worked for ", elapsed[..]), right - 4, gray(108));
            continue;
        }
        let user = item.role == .User;
        let inset = if user && !view.compact && h > 16 { 1 } else { 0 };
        let left = if user && !compact { 6 } else { 4 };
        let gutter = if item.stamp.len > 0 { stamp } else { 0 };
        let text_y = y + inset;
        if user {
            let from = max(top, y);
            buf.set_style(ktui::rect(1, from, right + 1, min(end, bottom) - from),
                ktui::style().bg(ktui::Color.Rgb { r: 36, g: 36, b: 36 }));
            if !compact && text_y >= top && text_y < end { buf.set_string(4, text_y, "❯ ", gray(245)); }
        }
        let visible = max(top, text_y);
        let lines = min(end, bottom - inset) - visible;
        if lines < 1 { continue; }
        let color = if user { gray(245) } else if item.role == .Assistant { gray(200) } else { gray(108) };
        let text = ktui::styled_text(ktui::raw_text(history[item.start..item.end]), color);
        let pane = ktui::paragraph_from_text(text).with_wrap().with_scroll(0, min(65535, visible - text_y));
        ktui::render_paragraph(buf, ktui::rect(left, visible, right - left - gutter, lines), pane);
        if i == target && view.match_start >= 0 && y + highlight >= top && y + highlight < end {
            let line = max(item.start, line_start(history, view.match_start));
            let x = left + ktui::string_width(history[line..view.match_start]) % (right - left - gutter);
            let n = min(ktui::string_width(history[view.match_start..view.match_end]), right - gutter - x);
            buf.set_style(ktui::rect(x, y + highlight, n, 1), gray(30).bg(ktui::Color.Yellow));
        }
        if gutter > 0 && text_y >= top {
            buf.set_string(right - item.stamp.len, text_y, item.stamp, gray(108));
        }
    }
}

fn render_turn(frame: ktui::Frame&, view: Transcript&, entries: const TurnBlock[:], history: const u8[:], scroll: i64&,
               location: const u8[:], model: const u8[:], draft: const Editor&, suggestion: const u8[:],
               active: bool, stopping: bool, note: const u8[:], animation: i64, queue_rows: i64) -> i64 {
    let area = frame.area();
    let w = area.width as i64;
    let h = area.height as i64;
    let top = area.y as i64;
    let bottom = top + h;
    let now = clock_ns();
    let compact = view.compact || h <= 20;
    let padding = if view.compact || h <= 16 { 0 } else { 1 };
    frame.buffer.set_stringn(1, top, location, w - 2, gray(200));
    let status = bottom - 2;
    let composer = render_followup(frame, draft, suggestion, active, w, status, padding, max(1, h / 3), view.multiline);
    frame.buffer.set_style(ktui::rect(1, status, w - 2, 1), gray(245));
    let model_x = max(1, w - ktui::string_width(model) - 2);
    frame.buffer.set_stringn(1, status, usage_caption(view, now, active), model_x - 2, gray(127));
    frame.buffer.set_stringn(model_x, status, model, w - 3, gray(127));
    if note.len > 0 {
        frame.buffer.set_stringn(1, bottom - 1, note, w - 2, gray(200));
    } else if draft.text.len > 0 {
        draft_hints(frame.buffer, w, bottom - 1, compact, active, view.multiline);
    } else { followup_hints(frame.buffer, w, bottom - 1, compact, active); }
    var boundary = composer - (if compact { 0 } else { 1 });
    if queue_rows > 0 { boundary -= queue_rows; }
    else if !active && !compact && h <= 28 && now < view.tip_until {
        let y = composer - 2;
        frame.buffer.set_style(ktui::rect(1, y, w - 2, 1), gray(245));
        frame.buffer.set_string(1, y, " ", ktui::styled(base_color()));
        let next = frame.buffer.set_stringn(2, y, "Tight on space? Try ", w - 3, gray(108));
        frame.buffer.set_stringn(next, y, "/minimal", w - next - 1, gray(200).bold());
        boundary -= 2;
    }
    let queue_y = boundary;
    if active {
        boundary--;
        render_turn_status(frame.buffer, view, w, boundary, now, animation, stopping);
    }
    let first = top + (if compact { 1 } else { 2 });
    let sidebar = if !view.timeline { 0 } else if w >= 60 { min(32, w / 3) } else { min(4, w - 16) };
    render_transcript(frame.buffer, view, entries, history, scroll, w - sidebar, h, first, boundary);
    if sidebar > 0 { render_timeline(frame.buffer, entries, history, w - sidebar, sidebar, first, boundary); }
    return queue_y;
}
