// K's regular expression engine consumes bytes. Build a one-byte alphabet
// for this pattern so a dot and a quantifier operate on Unicode scalars.
// Reserve two unreachable symbols for start and end assertions.
namespace patterns;
import std;
import regex;
import text.unicode;
import .categories;

struct Alphabet {
    values: i64[..125] = [],
    ranges: bool = false,
}

fn category(cp: i64) -> i64 {
    var lo = 0;
    var hi = ucd_categories::RANGES.len;
    while lo + 1 < hi {
        let mid = (lo+hi) / 2;
        if (ucd_categories::RANGES[mid] >> 5) > cp { hi = mid; } else { lo = mid; }
    }
    return ucd_categories::RANGES[lo] & 31;
}

fn group(key: const u8[:]) -> const u8[:] {
    for alias in split("Other:C Letter:L Mark:M Number:N Punctuation:P Symbol:S Separator:Z Uppercase_Letter:Lu Lowercase_Letter:Ll Titlecase_Letter:Lt Modifier_Letter:Lm Other_Letter:Lo Decimal_Number:Nd Letter_Number:Nl Other_Number:No Space_Separator:Zs Control:Cc", ' ') {
        let name, code, _ = split_once(alias, ':');
        if key == name { return code; }
    }
    return key;
}

fn value(a: const Alphabet&, symbol: i64) -> i64 {
    if symbol < 128 { return symbol; }
    return a.values[symbol-128];
}

fn symbol(a: Alphabet&, cp: i64, literal: bool) -> i64 {
    if cp < 128 { return cp; }
    for item, i in a.values { if item == cp { return 128+i; } }
    if !literal && !a.ranges && cp != 0x2028 && cp != 0x2029 {
        let code = -1 - category(cp);
        for item, i in a.values { if item == code { return 128+i; } }
        if a.values.len >= a.values.cap { return -1; }
        a.values.push(code);
        return 127+a.values.len;
    }
    if a.values.len >= a.values.cap { return -1; }
    a.values.push(cp);
    return 127+a.values.len;
}

fn learn(a: Alphabet&, text: const u8[:], literal: bool) -> bool {
    each_utf8(text) { cp =>
        if cp >= 128 && symbol(a, cp, literal) < 0 { return false; }
    }
    return true;
}

fn sort(a: Alphabet&) {
    for i in 1..a.values.len {
        let c = a.values[i];
        var j = i;
        while j > 0 && a.values[j-1] > c {
            a.values[j] = a.values[j-1];
            j--;
        }
        a.values[j] = c;
    }
}

fn add_char(out: u8[>..]&, c: u8) {
    if contains("[]\\^-~&", c) { out.push('\\'); }
    out.push(c);
}

fn property(a: const Alphabet&, out: u8[>..]&, requested: const u8[:], complement: bool) -> bool {
    let key = group(requested);
    if key.len == 0 || key.len > 2 { return false; }
    var exists = false;
    for i in ucd_categories::LABELS.len / 2 {
        if starts_with(ucd_categories::LABELS[i*2..i*2+2], key) { exists = true; }
    }
    if !exists { return false; }
    out.push('[');
    let begin = out.len;
    for byte in 128+a.values.len {
        let cp = value(a, byte);
        let index = if cp < 0 { -cp-1 } else { category(cp) };
        if starts_with(ucd_categories::LABELS[index*2..index*2+2], key) != complement { add_char(out, byte as! u8); }
    }
    if out.len == begin { out.push(253); }
    out.push(']');
    return true;
}

fn compile(a: Alphabet&, source: const u8[:], out: u8[>..]&, line: bool = false) -> bool {
    var i = 0;
    var inside = false;
    var quote = false;
    while i < source.len {
        var raw: u32 = 0;
        var width = 0;
        if !unicode::decode_rune(source, i, raw, width) { return false; }
        i += width;
        let sym = symbol(a, raw, true);
        if sym < 0 { return false; }
        let c = sym as! u8;
        if quote {
            quote = false;
            if line && !inside && (c == 'A' || c == 'z') {
                out.push(if c == 'A' { 254 } else { 255 });
            } else if !inside && (c == 'p' || c == 'P') {
                if i >= source.len || source[i] != '{' { return false; }
                i++;
                let begin = i;
                while i < source.len && source[i] != '}' { i++; }
                if i >= source.len || !property(a, out, source[begin..i], c == 'P') { return false; }
                i++;
            } else if !inside && contains("DSW", c) {
                out.append("[^");
                out.push(254); out.push(255); out.push('\\'); out.push(c+32); out.push(']');
            } else {
                out.push('\\'); out.push(c);
            }
        } else if c == '\\' { quote = true; }
        else if !inside && c == '^' { out.push(254); }
        else if !inside && c == '$' { out.push(255); }
        else if !inside && c == '.' {
            out.append(if line { "[^\n" } else { "[^\n\r" });
            out.push(254); out.push(255);
            for item, j in a.values {
                if !line && (item == 0x2028 || item == 0x2029) { out.push((128+j) as! u8); }
            }
            out.push(']');
        } else if c == '[' && !inside {
            inside = true;
            out.push(c);
            if i < source.len && source[i] == '^' {
                i++;
                out.push('^'); out.push(254); out.push(255);
            }
        } else {
            if c == ']' { inside = false; }
            out.push(c);
        }
    }
    return !quote && !inside;
}

fn check(source: const u8[:], text: const u8[:], syntax: bool, line: bool = false) -> bool {
    if source.len == 0 { return true; }
    if source.len > 4096 || contains(source, 0) { return false; }
    var alphabet = Alphabet { .. };
    if !learn(alphabet, source, true) { return false; }
    alphabet.ranges = alphabet.values.len > 0 && contains(source, '-') && contains(source, '[');
    if !learn(alphabet, text, false) { return false; }
    if alphabet.ranges { sort(alphabet); }
    var expr: u8[>..] = [];
    if !compile(alphabet, source, expr, line) { return false; }
    var error: u8[>..] = [];
    var compiled = regex::compile(expr, error);
    if error.len > 0 { return false; }
    if syntax { return true; }
    return encoded_match(alphabet, compiled, text);
}

fn encoded_match(alphabet: Alphabet&, compiled: regex::Regex&, text: const u8[:]) -> bool {
    var mapped: u8[>..] = [];
    mapped.push(254);
    each_utf8(text) { cp =>
        let b = symbol(alphabet, cp, false);
        if b < 0 { return false; }
        mapped.push(b as! u8);
    }
    mapped.push(255);
    return regex::matches(compiled, mapped);
}

// A file scan can visit millions of lines. Keep the native DFA for regular
// byte expressions and compile the reserved-symbol alphabet once for anchors.
// A non-ASCII range needs the actual line's ordered scalar values.
struct LineRegex {
    program: regex::Regex,
    alphabet: Alphabet,
    source: u8[],
}

fn compile_line(source: const u8[:], issue: u8[>..]&) -> LineRegex {
    var alphabet = Alphabet { .. };
    let translated = contains(source, '^') || contains(source, '$') || find(source, "\\A") >= 0 ||
        find(source, "\\z") >= 0 || find(source, "\\p{") >= 0 || find(source, "\\P{") >= 0;
    if !translated {
        return LineRegex { program: regex::compile(source, issue), alphabet: alphabet, source: "" };
    }
    if source.len > 4096 || contains(source, 0) || !learn(alphabet, source, true) {
        issue.append("Invalid or oversized search expression");
        return LineRegex { program: regex::nothing(), alphabet: alphabet, source: "" };
    }
    alphabet.ranges = alphabet.values.len > 0 && contains(source, '-') && contains(source, '[');
    if alphabet.ranges { sort(alphabet); }
    else if find(source, "\\p{") >= 0 || find(source, "\\P{") >= 0 {
        for i in ucd_categories::LABELS.len / 2 {
            if alphabet.values.len >= alphabet.values.cap {
                issue.append("Search alphabet limit exceeded");
                return LineRegex { program: regex::nothing(), alphabet: alphabet, source: "" };
            }
            alphabet.values.push(-1-i);
        }
    }
    var expr: u8[>..] = [];
    if !compile(alphabet, source, expr, true) {
        issue.append("Invalid search expression");
        return LineRegex { program: regex::nothing(), alphabet: alphabet, source: "" };
    }
    return LineRegex { program: regex::compile(expr, issue), alphabet: alphabet, source: source };
}

fn line_matches(expr: LineRegex&, text: const u8[:]) -> bool {
    if expr.source.len == 0 { return regex::matches(expr.program, text); }
    if expr.alphabet.ranges {
        for ch in text { if ch >= 128 { return check(expr.source, text, false, true); } }
    }
    var alphabet = expr.alphabet;
    return encoded_match(alphabet, expr.program, text);
}
