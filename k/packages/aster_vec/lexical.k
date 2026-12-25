// Code identifiers are searchable both as a whole and at case, number,
// acronym and underscore boundaries. Emit overlapping CJK bigrams as well.
namespace avec;
import std;
import .ucd;

fn class_of(c: i64) -> i64, i64 {
    if c < 128 {
        if c >= 'a' && c <= 'z' { return c, 1; }
        if c >= 'A' && c <= 'Z' { return c + 32, 2; }
        if c >= '0' && c <= '9' { return c, 3; }
        if c == '_' { return c, 5; }
        return c, 0;
    }
    var lo = 0;
    var hi = lex_tables::RULES.len / 4;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let i = mid * 4;
        if c < lex_tables::RULES[i] { hi = mid; }
        else if c > lex_tables::RULES[i + 1] { lo = mid + 1; }
        else { return c + lex_tables::RULES[i + 2], lex_tables::RULES[i + 3]; }
    }
    return c, 0;
}

fn is_cjk(c: i64) -> bool {
    return (c >= 0x3400 && c <= 0x4dbf) || (c >= 0x4e00 && c <= 0x9fff) || (c >= 0xf900 && c <= 0xfaff) ||
        (c >= 0x20000 && c <= 0x2fa1f) || (c >= 0x3040 && c <= 0x30ff) || (c >= 0xac00 && c <= 0xd7af);
}

fn add_term(terms: u8[>..]&, term: const u8[:], start: i64) {
    if term.len == 0 { return; }
    var i = start;
    while i < terms.len {
        if terms[i] == ' ' { i++; continue; }
        let from = i;
        while i < terms.len && terms[i] != ' ' { i++; }
        if terms[from..i] == term { return; }
    }
    if terms.len > 0 { terms.push(' '); }
    terms.append(term);
}

fn flush_segment(terms: u8[>..]&, chars: const u8[:], kinds: const u8[:], start: i64, end: i64, dedup: i64) {
    if start >= end { return; }
    add_term(terms, chars[start..end], dedup);
    var from = start;
    for i in start + 1..end {
        let prev = kinds[i - 1];
        let cur = kinds[i];
        if cur == 0 || (chars[i] & 192) == 128 { continue; }
        let lower_next = i + 1 < end && kinds[i + 1] == 1;
        if (prev == 1 && cur == 2) || (prev == 2 && cur == 2 && lower_next) || ((prev == 3) != (cur == 3)) {
            add_term(terms, chars[from..i], dedup);
            from = i;
        }
    }
    if from != start { add_term(terms, chars[from..end], dedup); }
}

fn flush_word(terms: u8[>..]&, word: u8[>..]&, kinds: u8[>..]&) {
    if word.len == 0 { return; }
    let dedup = terms.len;
    var start = 0;
    for i in 0..word.len + 1 {
        if i == word.len || word[i] == '_' {
            if i > start {
                if dedup == terms.len { add_term(terms, word, dedup); }
                flush_segment(terms, word, kinds, start, i, dedup);
            }
            start = i + 1;
        }
    }
    word.clear();
    kinds.clear();
}

fn tokenize(text: const u8[:]) -> u8[>..] {
    var terms: u8[>..] = [];
    var word: u8[>..] = [];
    var kinds: u8[>..] = [];
    var last = 0;
    each_utf8(text) { c =>
        if is_cjk(c) {
            flush_word(terms, word, kinds);
            if terms.len > 0 { terms.push(' '); }
            push_utf8(terms, c);
            if last != 0 {
                terms.push(' ');
                push_utf8(terms, last);
                push_utf8(terms, c);
            }
            last = c;
        } else {
            last = 0;
            let lower, kind = class_of(c);
            if kind == 0 || word.len >= 4096 { flush_word(terms, word, kinds); }
            if kind != 0 {
                let at = word.len;
                push_utf8(word, lower);
                kinds.push(kind as! u8);
                while kinds.len < word.len { kinds.push(0); }
                if word.len > at + 1 { kinds[kinds.len - 1] = kind as! u8; }
            }
        }
    }
    flush_word(terms, word, kinds);
    return terms;
}
