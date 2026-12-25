// Unicode extended grapheme clusters. Keep only the suffix state needed
// by the Indic conjunct, emoji joiner and regional indicator rules.
namespace grapheme;
import std;
import .grapheme_table;

fn traits(cp: i64) -> i64 {
    if cp >= 0xac00 && cp <= 0xd7a3 { return if (cp - 0xac00) % 28 == 0 { 12 } else { 13 }; }
    var lo = 0;
    var hi = cluster_props::RANGES.len / 3;
    while lo < hi {
        let i = (lo + hi) / 2;
        if cp < cluster_props::RANGES[i * 3] { hi = i; }
        else if cp > cluster_props::RANGES[i * 3 + 1] { lo = i + 1; }
        else { return cluster_props::RANGES[i * 3 + 2]; }
    }
    return 0;
}

fn boundary(prev: i64, next: i64, ri: i64, conjunct: i64, emoji: i64, props: i64) -> bool {
    if prev == -1 { return true; }
    if prev == 1 && next == 2 { return false; }
    if (prev >= 1 && prev <= 3) || (next >= 1 && next <= 3) { return true; }
    if prev == 9 && (next == 9 || next == 10 || next == 12 || next == 13) { return false; }
    if (prev == 10 || prev == 12) && (next == 10 || next == 11) { return false; }
    if (prev == 11 || prev == 13) && next == 11 { return false; }
    if next == 4 || next == 5 || next == 8 || prev == 7 { return false; }
    if conjunct == 2 && (props & 48) == 16 { return false; }
    if emoji == 2 && (props & 64) != 0 { return false; }
    if ri % 2 == 1 && next == 6 { return false; }
    return true;
}

fn measure(text: const u8[:]) -> i64, i64, i64 {
    var count = 0;
    var visible = 0;
    var words = 0;
    var space = true;
    var prev = -1;
    var regional = 0;
    var conjunct = 0;
    var emoji = 0;
    var empty = true;
    each_utf8(text) { cp =>
        let props = traits(cp);
        let kind = props & 15;
        if boundary(prev, kind, regional, conjunct, emoji, props) { count++; empty = true; }
        let white = (props & 128) != 0;
        if !white && empty { visible++; empty = false; }
        if !white && space { words++; }
        space = white;
        regional = if kind == 6 { regional + 1 } else { 0 };
        let indic = props & 48;
        if indic == 16 { conjunct = 1; }
        else if indic == 32 && conjunct != 0 { conjunct = 2; }
        else if indic != 48 { conjunct = 0; }
        if (props & 64) != 0 { emoji = 1; }
        else if emoji == 1 && kind == 5 { emoji = 2; }
        else if kind != 4 || emoji != 1 { emoji = 0; }
        prev = kind;
    }
    return count, visible, words;
}
