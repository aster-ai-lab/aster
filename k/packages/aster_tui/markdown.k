namespace tui;
import std;
import ktui;
import .welcome;

struct MdSpan {
    start: i64,
    end: i64,
    style: ktui::Style,
}

struct MdLine {
    span_start: i64,
    span_end: i64,
    style: ktui::Style,
}

root struct MarkdownDoc {
    buf: u8[>..] = [],
    raw_spans: MdSpan[>..] = [],
    raw_lines: MdLine[>..] = [],
    spans: ktui::Span[>..] = [],
    lines: ktui::Line[>..] = [],
}

fn md_code_bg() -> ktui::Color {
    return ktui::Color.Rgb { r: 26, g: 26, b: 30 };
}

fn md_inline_code_style() -> ktui::Style {
    return ktui::styled(ktui::Color.Rgb { r: 170, g: 210, b: 255 })
        .bg(ktui::Color.Rgb { r: 34, g: 34, b: 40 });
}

fn md_keyword_style() -> ktui::Style {
    return ktui::styled(ktui::Color.Rgb { r: 125, g: 207, b: 255 }).bg(md_code_bg()).bold();
}

fn md_string_style() -> ktui::Style {
    return ktui::styled(ktui::Color.Rgb { r: 158, g: 206, b: 106 }).bg(md_code_bg());
}

fn md_comment_style() -> ktui::Style {
    return gray(118).bg(md_code_bg()).italic();
}

fn md_push_span(doc: MarkdownDoc&, text: const u8[:], style: ktui::Style) {
    if text.len == 0 { return; }
    let start = doc.buf.len;
    doc.buf.append(text);
    doc.raw_spans.push(MdSpan { start: start, end: doc.buf.len, style: style });
}

fn md_push_repeat(doc: MarkdownDoc&, ch: const u8[:], count: i64, style: ktui::Style) {
    if count <= 0 { return; }
    let start = doc.buf.len;
    for _ in count { doc.buf.append(ch); }
    doc.raw_spans.push(MdSpan { start: start, end: doc.buf.len, style: style });
}

fn md_finish_line(doc: MarkdownDoc&, span_start: i64, line_style: ktui::Style) {
    doc.raw_lines.push(MdLine { span_start: span_start, span_end: doc.raw_spans.len, style: line_style });
}

fn md_find_seq(s: const u8[:], from: i64, seq: const u8[:]) -> i64 {
    if seq.len == 0 || from + seq.len > s.len { return -1; }
    for i in from..(s.len - seq.len + 1) {
        if s[i..i + seq.len] == seq { return i; }
    }
    return -1;
}

fn md_push_inline(doc: MarkdownDoc&, text: const u8[:], base: ktui::Style) {
    var i = 0;
    var plain_start = 0;
    while i < text.len {
        let ch = text[i];
        // Inline code `...`
        if ch == '`' {
            let close = md_find_seq(text, i + 1, "`");
            if close > i + 1 {
                if i > plain_start { md_push_span(doc, text[plain_start..i], base); }
                md_push_span(doc, text[i + 1..close], md_inline_code_style());
                i = close + 1;
                plain_start = i;
                continue;
            }
        }
        // Bold **...**
        if ch == '*' && i + 1 < text.len && text[i + 1] == '*' {
            let close = md_find_seq(text, i + 2, "**");
            if close > i + 2 {
                if i > plain_start { md_push_span(doc, text[plain_start..i], base); }
                md_push_span(doc, text[i + 2..close], gray(245).bold());
                i = close + 2;
                plain_start = i;
                continue;
            }
        }
        // Strikethrough ~~...~~
        if ch == '~' && i + 1 < text.len && text[i + 1] == '~' {
            let close = md_find_seq(text, i + 2, "~~");
            if close > i + 2 {
                if i > plain_start { md_push_span(doc, text[plain_start..i], base); }
                md_push_span(doc, text[i + 2..close], gray(127).add_modifier(ktui::CROSSED_OUT));
                i = close + 2;
                plain_start = i;
                continue;
            }
        }
        // Italic *...* (require non-space after opening and before closing)
        if ch == '*' && i + 1 < text.len && text[i + 1] != '*' && text[i + 1] != ' ' {
            let close = md_find_seq(text, i + 1, "*");
            if close > i + 1 && text[close - 1] != ' ' {
                if i > plain_start { md_push_span(doc, text[plain_start..i], base); }
                md_push_span(doc, text[i + 1..close], base.italic());
                i = close + 1;
                plain_start = i;
                continue;
            }
        }
        i++;
    }
    if plain_start < text.len {
        md_push_span(doc, text[plain_start..], base);
    }
}

fn md_is_ident(b: u8) -> bool {
    return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_';
}

fn md_is_keyword(word: const u8[:]) -> bool {
    return word == "fn" || word == "def" || word == "let" || word == "var" || word == "const" ||
        word == "return" || word == "if" || word == "else" || word == "for" || word == "while" ||
        word == "pub" || word == "struct" || word == "enum" || word == "impl" || word == "match" ||
        word == "import" || word == "from" || word == "class" || word == "async" || word == "await" ||
        word == "true" || word == "false" || word == "None" || word == "bool" || word == "usize" ||
        word == "i64" || word == "str" || word == "print" || word == "in" || word == "use";
}

fn md_push_code_line(doc: MarkdownDoc&, line: const u8[:], width: i64) {
    let span_start = doc.raw_spans.len;
    let code_base = gray(220).bg(md_code_bg());
    md_push_span(doc, "  ", code_base);
    var i = 0;
    var plain_start = 0;
    while i < line.len {
        let ch = line[i];
        // Line comments: // or #
        if (ch == '/' && i + 1 < line.len && line[i + 1] == '/') ||
           (ch == '#' && (i == 0 || line[i - 1] == ' ' || line[i - 1] == '\t')) {
            if i > plain_start { md_push_span(doc, line[plain_start..i], code_base); }
            md_push_span(doc, line[i..], md_comment_style());
            plain_start = line.len;
            break;
        }
        // Quoted string literal
        if ch == '"' || ch == '\'' {
            var j = i + 1;
            while j < line.len && line[j] != ch {
                if line[j] == '\\' && j + 1 < line.len { j += 2; } else { j++; }
            }
            if j < line.len { j++; }
            if i > plain_start { md_push_span(doc, line[plain_start..i], code_base); }
            md_push_span(doc, line[i..j], md_string_style());
            i = j;
            plain_start = i;
            continue;
        }
        // Identifier / keyword
        if md_is_ident(ch) && (i == 0 || !md_is_ident(line[i - 1])) {
            var j = i + 1;
            while j < line.len && md_is_ident(line[j]) { j++; }
            if md_is_keyword(line[i..j]) {
                if i > plain_start { md_push_span(doc, line[plain_start..i], code_base); }
                md_push_span(doc, line[i..j], md_keyword_style());
                i = j;
                plain_start = i;
                continue;
            }
            i = j;
            continue;
        }
        i++;
    }
    if plain_start < line.len {
        md_push_span(doc, line[plain_start..], code_base);
    }
    let used = 2 + ktui::string_width(line);
    if used < width {
        md_push_repeat(doc, " ", min(width - used, 2), code_base);
    }
    md_finish_line(doc, span_start, code_base);
}

fn md_is_hr(s: const u8[:]) -> bool {
    let t = trim(s);
    if t.len < 3 { return false; }
    let first = t[0];
    if first != '-' && first != '*' && first != '_' { return false; }
    var count = 0;
    for b in t {
        if b == first { count++; }
        else if b != ' ' { return false; }
    }
    return count >= 3;
}

fn md_is_table_sep(s: const u8[:]) -> bool {
    let t = trim(s);
    if t.len < 3 || md_find_seq(t, 0, "-") < 0 { return false; }
    var pipes = 0;
    var dashes = 0;
    for b in t {
        if b == '|' { pipes++; }
        else if b == '-' { dashes++; }
        else if b != ':' && b != ' ' && b != '\t' { return false; }
    }
    return pipes >= 1 && dashes >= 2;
}

fn md_split_cells(line: const u8[:], out: const u8[:][>..]&) {
    var t = trim(line);
    if t.len > 0 && t[0] == '|' { t = t[1..]; }
    if t.len > 0 && t[t.len - 1] == '|' { t = t[..t.len - 1]; }
    var start = 0;
    for i in t.len {
        if t[i] == '|' {
            out.push(trim(t[start..i]));
            start = i + 1;
        }
    }
    out.push(trim(t[start..]));
}

fn md_render_table_border(doc: MarkdownDoc&, widths: const i64[:], left: const u8[:],
                          mid: const u8[:], right: const u8[:], style: ktui::Style) {
    let span_start = doc.raw_spans.len;
    md_push_span(doc, left, style);
    for col, c in widths {
        if c > 0 { md_push_span(doc, mid, style); }
        md_push_repeat(doc, "─", col + 2, style);
    }
    md_push_span(doc, right, style);
    md_finish_line(doc, span_start, ktui::style());
}

fn md_render_table(doc: MarkdownDoc&, rows: const u8[:][:], width: i64, base: ktui::Style) {
    if rows.len < 2 { return; }
    var header: const u8[:][>..] = [];
    md_split_cells(rows[0], header);
    let cols = header.len;
    if cols == 0 { return; }
    var widths: i64[>..] = [];
    for c in cols { widths.push(max(1, ktui::string_width(header[c]))); }
    for r in 2..rows.len {
        var cells: const u8[:][>..] = [];
        md_split_cells(rows[r], cells);
        for c in min(cols, cells.len) {
            widths[c] = max(widths[c], ktui::string_width(cells[c]));
        }
    }
    // Keep table inside available width if needed
    var total_w = 1 + cols * 3;
    for cw in widths { total_w += cw; }
    if width > 8 && total_w > width {
        var excess = total_w - width;
        while excess > 0 {
            var widest = 0;
            for c in 1..cols { if widths[c] > widths[widest] { widest = c; } }
            if widths[widest] <= 3 { break; }
            widths[widest]--;
            excess--;
        }
    }
    let border = gray(108);
    md_render_table_border(doc, widths, "┌", "┬", "┐", border);
    // Header row
    {
        let span_start = doc.raw_spans.len;
        for c in cols {
            md_push_span(doc, "│ ", border);
            let cell = header[c];
            let cw = ktui::string_width(cell);
            md_push_span(doc, cell, gray(245).bold());
            if cw < widths[c] { md_push_repeat(doc, " ", widths[c] - cw, base); }
            md_push_span(doc, " ", border);
        }
        md_push_span(doc, "│", border);
        md_finish_line(doc, span_start, ktui::style());
    }
    md_render_table_border(doc, widths, "├", "┼", "┤", border);
    // Body rows
    for r in 2..rows.len {
        var cells: const u8[:][>..] = [];
        md_split_cells(rows[r], cells);
        let span_start = doc.raw_spans.len;
        for c in cols {
            md_push_span(doc, "│ ", border);
            let cell = if c < cells.len { cells[c] } else { "" };
            let cw = ktui::string_width(cell);
            md_push_inline(doc, cell, base);
            if cw < widths[c] { md_push_repeat(doc, " ", widths[c] - cw, base); }
            md_push_span(doc, " ", border);
        }
        md_push_span(doc, "│", border);
        md_finish_line(doc, span_start, ktui::style());
    }
    md_render_table_border(doc, widths, "└", "┴", "┘", border);
}

fn md_heading_level(line: const u8[:]) -> i64 {
    var level = 0;
    while level < line.len && level < 6 && line[level] == '#' { level++; }
    if level > 0 && level < line.len && line[level] == ' ' { return level; }
    return 0;
}

fn build_markdown(doc: MarkdownDoc&, body: const u8[:], width: i64, base: ktui::Style) -> ktui::Text {
    var raw_lines: const u8[:][>..] = [];
    ktui::each_text_line(body) { line => raw_lines.push(line); };
    var idx = 0;
    var in_code = false;
    while idx < raw_lines.len {
        let line = raw_lines[idx];
        let trimmed = trim(line);
        // Fenced code block open/close
        if trimmed.len >= 3 && (trimmed[..3] == "```" || trimmed[..3] == "~~~") {
            if !in_code {
                in_code = true;
                let lang = trim(trimmed[3..]);
                if lang.len > 0 {
                    let s0 = doc.raw_spans.len;
                    md_push_span(doc, "  ", gray(118).bg(md_code_bg()));
                    md_push_span(doc, lang, gray(135).bg(md_code_bg()).italic());
                    md_finish_line(doc, s0, gray(135).bg(md_code_bg()));
                }
            } else {
                in_code = false;
            }
            idx++;
            continue;
        }
        if in_code {
            md_push_code_line(doc, line, width);
            idx++;
            continue;
        }
        // Pipe table detection (header + separator row)
        if idx + 1 < raw_lines.len && md_find_seq(line, 0, "|") >= 0 && md_is_table_sep(raw_lines[idx + 1]) {
            let start_row = idx;
            idx += 2;
            while idx < raw_lines.len && md_find_seq(raw_lines[idx], 0, "|") >= 0 && trim(raw_lines[idx]).len > 0 {
                idx++;
            }
            md_render_table(doc, raw_lines[start_row..idx], width, base);
            continue;
        }
        // Blank line
        if trimmed.len == 0 {
            md_finish_line(doc, doc.raw_spans.len, ktui::style());
            idx++;
            continue;
        }
        // Horizontal rule
        if md_is_hr(line) {
            let s0 = doc.raw_spans.len;
            md_push_repeat(doc, "─", min(max(4, width - 2), 40), gray(96));
            md_finish_line(doc, s0, ktui::style());
            idx++;
            continue;
        }
        // Heading (# .. ######)
        let hlevel = md_heading_level(line);
        if hlevel > 0 {
            let s0 = doc.raw_spans.len;
            let hstyle = if hlevel <= 2 {
                gray(245).bold()
            } else {
                ktui::styled(ktui::Color.Rgb { r: 130, g: 190, b: 255 }).bold()
            };
            md_push_inline(doc, trim(line[hlevel + 1..]), hstyle);
            md_finish_line(doc, s0, ktui::style());
            idx++;
            continue;
        }
        // Blockquote (> ...)
        if trimmed.len >= 2 && trimmed[0] == '>' && trimmed[1] == ' ' {
            let s0 = doc.raw_spans.len;
            md_push_span(doc, "│ ", gray(108));
            md_push_inline(doc, trimmed[2..], gray(175).italic());
            md_finish_line(doc, s0, ktui::style());
            idx++;
            continue;
        }
        // Unordered list (- , * ) and task list (- [x] , - [ ] )
        var indent = 0;
        while indent < line.len && line[indent] == ' ' { indent++; }
        if indent + 2 <= line.len && (line[indent] == '-' || line[indent] == '*') && line[indent + 1] == ' ' {
            let s0 = doc.raw_spans.len;
            if indent > 0 { md_push_span(doc, line[..indent], base); }
            let rest = line[indent + 2..];
            if rest.len >= 4 && (rest[..4] == "[x] " || rest[..4] == "[X] ") {
                md_push_span(doc, "☑ ", ktui::styled(ktui::Color.Rgb { r: 158, g: 206, b: 106 }));
                md_push_inline(doc, rest[4..], base);
            } else if rest.len >= 4 && rest[..4] == "[ ] " {
                md_push_span(doc, "☐ ", gray(127));
                md_push_inline(doc, rest[4..], base);
            } else {
                md_push_span(doc, "• ", ktui::styled(ktui::Color.Rgb { r: 125, g: 207, b: 255 }));
                md_push_inline(doc, rest, base);
            }
            md_finish_line(doc, s0, ktui::style());
            idx++;
            continue;
        }
        // Regular paragraph line with inline formatting
        let s0 = doc.raw_spans.len;
        md_push_inline(doc, line, base);
        md_finish_line(doc, s0, ktui::style());
        idx++;
    }
    // Materialize borrowed spans and lines now that doc.buf and doc.raw_spans are frozen.
    for sp in doc.raw_spans {
        doc.spans.push(ktui::styled_span(doc.buf[sp.start..sp.end], sp.style));
    }
    for ln in doc.raw_lines {
        var line = ktui::spanned_line(doc.spans[ln.span_start..ln.span_end]);
        line.style = ln.style;
        doc.lines.push(line);
    }
    return ktui::text_from_lines(doc.lines);
}
