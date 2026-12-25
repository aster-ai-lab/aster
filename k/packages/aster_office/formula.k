// A bounded local numeric evaluator for explicitly tagged formulas.
// Ordinary strings, including strings starting with '=', are always text.
// No external references, macros, shell expressions or network access.
namespace formula;
import std;
import json;
import math;
import fmt;
import .markup;

const COLUMNS = 100;
const ROWS = 1000;
const STRIDE = COLUMNS * ROWS;
const CAP = 10000;
const MISSING = 0;
const NUMBER = 1;
const TEXT = 2;
const BOOLEAN = 3;
const EXPRESSION = 4;

struct Span { start: i64 = 0, size: i64 = 0 }
struct Cell {
    location: i64,
    kind: i64 = MISSING,
    style: i64 = 0,
    span: Span = Span { .. },
    number: f64 = 0.0,
    ready: bool = true,
}

root struct Grid {
    text: u8[>..] = [],
    sheets: Span[>..] = [],
    styles: Span[>..] = [],
    cells: Cell[>..] = [],
    index: i32[>..] = [],
}

fn get(grid: const Grid&, span: Span) -> const u8[:] { return grid.text[span.start..span.start + span.size]; }

fn save(grid: Grid&, s: const u8[:]) -> Span {
    let item = Span { start: grid.text.len, size: s.len };
    grid.text.append(s);
    return item;
}

fn sheet_number(grid: const Grid&, name: const u8[:]) -> i64 {
    for span, i in grid.sheets { if get(grid, span) == name { return i; } }
    return -1;
}

fn insert(grid: Grid&, cell: Cell) -> bool {
    if grid.cells.len >= CAP || cell.location < 0 || cell.location >= grid.index.len || grid.index[cell.location] != 0 { return false; }
    grid.cells.push(cell);
    grid.index[cell.location] = grid.cells.len as i32;
    return true;
}

fn append(grid: Grid&, pos: i64, source: json::Node?) -> bool {
    guard source else { return false; }
    var cell = Cell { location: pos, .. };
    var data: json::Node? = source;
    let formula, is_expr = json::as_string(json::member(source, "formula"));
    if json::member(source, "number_format") || is_expr {
        if json::member(source, "number_format") {
            let format = office::text(source, "number_format");
            if format.len == 0 || office::length(format) < 1 || format.len > 255 { return false; }
            for item, i in grid.styles { if get(grid, item) == format { cell.style = i + 1; break; } }
            if cell.style == 0 {
                if grid.styles.len >= 256 { return false; }
                let span = save(grid, format);
                grid.styles.push(span);
                cell.style = grid.styles.len;
            }
        }
        if is_expr {
            if !office::fields(source, " formula number_format ") || office::length(formula) <= 0 || formula.len > 8192 { return false; }
            let raw = if starts_with(formula, "=") { formula[1..] } else { formula };
            cell.kind = EXPRESSION;
            cell.ready = false;
            cell.span = save(grid, trim(raw));
            return insert(grid, cell);
        }
        if !office::fields(source, " value number_format ") { return false; }
        data .= json::member(source, "value");
    }
    guard data else { return false; }
    match data.val {
        Null => {},
        Int v => { cell.kind = NUMBER; cell.number = v.v; },
        Num v => { cell.kind = NUMBER; cell.number = v.v; },
        Bool v => { cell.kind = BOOLEAN; cell.number = if v.v { 1.0 } else { 0.0 }; },
        Str v => {
            let size = office::length(v.s);
            if size < 0 || size > 32767 { return false; }
            cell.kind = TEXT; cell.span = save(grid, v.s);
        },
        _ => { return false; },
    }
    if !is_finite(cell.number) { return false; }
    return insert(grid, cell);
}

fn load(grid: Grid&, sheets: json::Node?) -> bool {
    guard sheets else { return false; }
    let n = office::count(sheets);
    if n <= 0 || n > 32 { return false; }
    grid.index.resize(n * STRIDE, 0);
    json::each(sheets) { sheet =>
        let name = office::text(sheet, "name");
        let len = office::length(name);
        let rows = json::member(sheet, "rows");
        guard rows else { return false; }
        if !office::fields(sheet, " name rows ") || len < 1 || len > 31 || sheet_number(grid, name) >= 0 ||
            starts_with(name, "'") || ends_with(name, "'") || office::count(rows) < 0 || office::count(rows) > ROWS { return false; }
        for ch in name { if contains("*?[]:/\\", ch) || ch < 32 { return false; } }
        var pos = grid.sheets.len * STRIDE;
        let span = save(grid, name);
        grid.sheets.push(span);
        json::each(rows) { row =>
            let size = office::count(row);
            if size < 0 || size > COLUMNS { return false; }
            var col = 0;
            json::each(row) { cell =>
                if !append(grid, pos + col, cell) { return false; }
                col++;
            }
            pos += COLUMNS;
        }
    }
    return true;
}

fn address(location: i64) -> u8[>..] {
    let col = location % COLUMNS;
    var out: u8[>..] = [];
    if col >= 26 { out.push(('A' + col / 26 - 1) as u8); }
    out.push(('A' + col % 26) as u8);
    format(out, (location % STRIDE) / COLUMNS + 1);
    return out;
}

fn expand(grid: Grid&, i: i64) -> bool {
    var cell = grid.cells[i];
    if cell.kind != EXPRESSION { return true; }
    var args = str(get(grid, cell.span));
    if !starts_with(args[..], "SEQUENCE(") || !ends_with(args[..], ")") { return true; }
    var values: i64[4] = [1, 1, 1, 1];
    let parts = split(args[9..args.len - 1], ',');
    if parts.len < 1 || parts.len > 4 { return false; }
    for part, j in parts {
        let n, ok = parse_int(trim(part));
        if !ok || n < -100000000 || n > 100000000 { return false; }
        values[j] = n;
    }
    if values[0] < 1 || values[1] < 1 || (cell.location % STRIDE) / COLUMNS + values[0] > ROWS ||
        cell.location % COLUMNS + values[1] > COLUMNS || values[0] * values[1] + grid.cells.len - 1 > CAP { return false; }
    cell.ready = true;
    cell.number = values[2];
    grid.cells[i] = cell;
    for r in values[0] {
        for c in values[1] {
            if r == 0 && c == 0 { continue; }
            let number = values[2] + values[3] * (r * values[1] + c);
            if !insert(grid, Cell { location: cell.location + r * COLUMNS + c, kind: NUMBER, number: number, .. }) { return false; }
        }
    }
    return true;
}

struct Parser {
    pos: i64 = 0,
    sheet: i64,
    wait: bool = false,
    valid: bool = true,
    work: i64 = 0,
}

fn space(src: const u8[:], p: Parser&) {
    while p.pos < src.len && (src[p.pos] == ' ' || src[p.pos] == '\t') { p.pos++; }
}

fn consume(src: const u8[:], p: Parser&, ch: u8) -> bool {
    space(src, p);
    if p.pos == src.len || src[p.pos] != ch { return false; }
    p.pos++;
    return true;
}

fn reference(grid: const Grid&, src: const u8[:], p: Parser&, sheet: i64) -> i64 {
    space(src, p);
    var tab = sheet;
    if consume(src, p, 39) {
        let end = find(src[p.pos..], "'");
        if end <= 0 { return -1; }
        tab = sheet_number(grid, src[p.pos..p.pos + end]);
        p.pos += end + 1;
        if tab < 0 || !consume(src, p, '!') { return -1; }
    } else {
        let begin = p.pos;
        while p.pos < src.len && (ascii::is_alnum(src[p.pos]) || src[p.pos] == '_' || src[p.pos] >= 128) { p.pos++; }
        if p.pos < src.len && src[p.pos] == '!' {
            tab = sheet_number(grid, src[begin..p.pos]);
            if tab < 0 { return -1; }
            p.pos++;
        } else { p.pos = begin; }
    }
    consume(src, p, '$');
    var col = 0;
    while p.pos < src.len {
        let c = src[p.pos];
        if c >= 'A' && c <= 'Z' { col = col * 26 + (c - 'A') + 1; }
        else if c >= 'a' && c <= 'z' { col = col * 26 + (c - 'a') + 1; }
        else { break; }
        if col > COLUMNS { return -1; }
        p.pos++;
    }
    if col == 0 { return -1; }
    consume(src, p, '$');
    var row = 0;
    while p.pos < src.len && src[p.pos] >= '0' && src[p.pos] <= '9' {
        row = row * 10 + (src[p.pos] - '0');
        if row > ROWS { return -1; }
        p.pos++;
    }
    if row <= 0 { return -1; }
    return tab * STRIDE + (row - 1) * COLUMNS + col - 1;
}

fn number(grid: const Grid&, p: Parser&, pos: i64, range: bool) -> f64, bool {
    p.work++;
    if pos < 0 || pos >= grid.index.len || p.work > 100000 { p.valid = false; return 0.0, false; }
    let i = grid.index[pos];
    if i == 0 { return 0.0, !range; }
    let cell = grid.cells[i - 1];
    if !cell.ready { p.wait = true; return 0.0, false; }
    if cell.kind == TEXT { if !range { p.valid = false; } return 0.0, false; }
    if range && (cell.kind == MISSING || cell.kind == BOOLEAN) { return 0.0, false; }
    return cell.number, true;
}

struct Acc {
    sum: f64 = 0.0,
    min: f64 = 0.0,
    max: f64 = 0.0,
    n: i64 = 0,
}

fn add(acc: Acc&, n: f64) {
    acc.sum += n;
    if acc.n == 0 || n < acc.min { acc.min = n; }
    if acc.n == 0 || n > acc.max { acc.max = n; }
    acc.n++;
}

recursive fn expression(grid: const Grid&, src: const u8[:], p: Parser&, precedence: i64, depth: i64) -> f64 {
    p.work++;
    space(src, p);
    if !p.valid || p.pos >= src.len || depth > 32 || p.work > 100000 { p.valid = false; return 0.0; }
    var lhs = 0.0;
    if consume(src, p, '(') {
        lhs = expression(grid, src, p, 0, depth + 1);
        if !consume(src, p, ')') { p.valid = false; return 0.0; }
    } else if consume(src, p, '-') { lhs = -expression(grid, src, p, 4, depth + 1); }
    else if consume(src, p, '+') { lhs = expression(grid, src, p, 4, depth + 1); }
    else if (src[p.pos] >= '0' && src[p.pos] <= '9') || src[p.pos] == '.' {
        let first = p.pos;
        while p.pos < src.len && ((src[p.pos] >= '0' && src[p.pos] <= '9') || src[p.pos] == '.') { p.pos++; }
        let n, ok = fmt::parse_f64(src[first..p.pos]);
        if !ok { p.valid = false; return 0.0; }
        lhs = n;
    } else {
        let first = p.pos;
        while p.pos < src.len && src[p.pos] >= 'A' && src[p.pos] <= 'Z' { p.pos++; }
        let name = src[first..p.pos];
        if consume(src, p, '(') {
            var acc = Acc { .. };
            loop {
                let old = p.pos;
                let a = reference(grid, src, p, p.sheet);
                if a >= 0 && consume(src, p, ':') {
                    let b = reference(grid, src, p, a / STRIDE);
                    if b < a || a / STRIDE != b / STRIDE || b % COLUMNS < a % COLUMNS { p.valid = false; return 0.0; }
                    for row in a / COLUMNS..b / COLUMNS + 1 {
                        for col in a % COLUMNS..b % COLUMNS + 1 {
                            let n, exists = number(grid, p, row * COLUMNS + col, true);
                            if !p.valid { return 0.0; }
                            if exists { add(acc, n); }
                        }
                    }
                } else {
                    p.pos = old;
                    add(acc, expression(grid, src, p, 0, depth + 1));
                }
                if !p.valid || !consume(src, p, ',') { break; }
            }
            if !consume(src, p, ')') { p.valid = false; return 0.0; }
            if name == "SUM" { lhs = acc.sum; }
            else if name == "COUNT" { lhs = acc.n; }
            else if name == "AVERAGE" && acc.n > 0 { lhs = acc.sum / acc.n; }
            else if name == "MIN" { lhs = acc.min; }
            else if name == "MAX" { lhs = acc.max; }
            else if name == "ABS" && acc.n == 1 { lhs = if acc.sum < 0.0 { -acc.sum } else { acc.sum }; }
            else { if !p.wait { p.valid = false; } return 0.0; }
        } else {
            p.pos = first;
            let pos = reference(grid, src, p, p.sheet);
            let n, _ = number(grid, p, pos, false);
            lhs = n;
        }
    }
    while p.valid {
        space(src, p);
        if p.pos >= src.len { break; }
        let op = src[p.pos];
        if op == '%' { p.pos++; lhs /= 100.0; continue; }
        let power = if op == '^' { 3 } else if op == '*' || op == '/' { 2 } else if op == '+' || op == '-' { 1 } else { 0 };
        if power <= precedence { break; }
        p.pos++;
        let rhs = expression(grid, src, p, power, depth + 1);
        if op == '+' { lhs += rhs; } else if op == '-' { lhs -= rhs; }
        else if op == '*' { lhs *= rhs; } else if op == '^' { lhs = pow(lhs, rhs); }
        else if rhs != 0.0 { lhs /= rhs; }
        else if !p.wait { p.valid = false; }
    }
    if !is_finite(lhs) { p.valid = false; }
    return lhs;
}

fn calculate(grid: Grid&) -> bool {
    let initial = grid.cells.len;
    for i in initial { if !expand(grid, i) { return false; } }
    var budget = 2000000;
    for _ in 256 {
        var idle = true;
        var left = 0;
        for i in initial {
            let cell = grid.cells[i];
            if cell.ready { continue; }
            let src = get(grid, cell.span);
            var parser = Parser { sheet: cell.location / STRIDE, .. };
            let result = expression(grid, src, parser, 0, 0);
            budget -= parser.work;
            if !parser.valid || parser.pos != src.len || budget < 0 { return false; }
            if parser.wait { left++; continue; }
            grid.cells[i].ready = true;
            grid.cells[i].number = result;
            idle = false;
        }
        if left == 0 { return true; }
        if idle { return false; }
    }
    return false;
}
