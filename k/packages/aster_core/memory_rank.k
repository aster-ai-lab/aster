// The durable collection uses lowercase whitespace terms, including the
// punctuation in each token. Search runs two distinct queries against those
// terms: BM25 (OR), and escaped literal substrings (AND). Each channel is
// truncated before reciprocal rank fusion. No query syntax is executed.
namespace memory;
import std;
import math;
import aster_vec;
import .memory_record;

import .memory_view;
struct Channel { doc: i64, score: f32 }
struct Weight { exact: f64 = 0.0, literal: f64 = 0.0 }
struct Fused { doc: i64, first: i64 = 99999, second: i64 = 99999, score: f32 = 0.0 }

// Only the first 1..12 entries per channel participate in fusion. Maintain
// that prefix in descending f32 order with the same bytewise ID tie-break.
fn precedes(c: const avec::Collection&, a: Channel, b: Channel) -> bool {
    return a.score > b.score || (a.score == b.score && compare(c.docs[a.doc].id, c.docs[b.doc].id) < 0);
}

fn offer(c: const avec::Collection&, rows: Channel[>..]&, item: Channel, limit: i64) {
    if limit <= 0 || (rows.len == limit && !precedes(c, item, rows[limit - 1])) { return; }
    var lo = 0;
    var hi = rows.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if precedes(c, item, rows[mid]) { hi = mid; } else { lo = mid + 1; }
    }
    if rows.len < limit { rows.push(item); }
    var i = rows.len - 1;
    while i > lo { rows[i] = rows[i - 1]; i--; }
    rows[lo] = item;
}

fn fuse(exact: const Channel[:], literal: const Channel[:], limit: i64, indices: i64[>..]&) {
    var both: Fused[>..] = [];
    for i in min(limit, exact.len) {
        both.push(Fused { doc: exact[i].doc, first: i + 1, .. });
    }
    for i in min(limit, literal.len) {
        var found = false;
        for j in both.len {
            if both[j].doc == literal[i].doc { both[j].second = i + 1; found = true; break; }
        }
        if !found { both.push(Fused { doc: literal[i].doc, second: i + 1, .. }); }
    }
    for i in both.len {
        var score = 0.0;
        if both[i].first <= limit { score += 1.0 / (60 + both[i].first); }
        if both[i].second <= limit { score += 1.0 / (60 + both[i].second); }
        both[i].score = score as! f32;
    }
    sort(both[..]) { a,b =>
        a.score > b.score || (a.score == b.score && (a.first < b.first || (a.first == b.first && a.second < b.second)))
    }
    for i in min(limit, both.len) { indices.push(both[i].doc); }
}

// Cache the vocabulary for small collections. For a larger corpus only
// materialize postings whose terms can contribute to this particular query.
fn index_terms(view: View&, c: const avec::Collection&, query: const u8[:]) -> bool {
    let words = split(query, ' ');
    let all = c.data.len <= 262144;
    view.total = 0;
    view.lengths.clear();
    view.terms.clear();
    view.postings.clear();
    for d, doc in c.docs {
        view.lengths.push(0);
        if !d.active { continue; }
        let body = folded(avec::field(c, d.content), true);
        each_split(body[..], ' ') { token =>
            if token.len > 0 {
                view.lengths[doc]++;
                view.total++;
                var included = all;
                if !included {
                    for word in words { if find(token, word) >= 0 { included = true; break; } }
                }
                if included {
                    if view.postings.len >= 2000000 || view.terms.len + token.len > 33554432 { return false; }
                    let pos = view.terms.len;
                    view.terms.append(token);
                    view.postings.push(Posting { start: pos, end: view.terms.len, doc: doc });
                }
            }
        }
    }
    let text = view.terms[..];
    sort(view.postings[..]) { a,b =>
        let order = compare(text[a.start..a.end], text[b.start..b.end]);
        order < 0 || (order == 0 && a.doc < b.doc)
    }
    view.indexed = all && view.root.len > 0;
    if view.indexed { compile_scores(view, avec::active_count(c)); }
    return true;
}

fn group_end(postings: const Posting[:], text: const u8[:], term: const u8[:], i: i64) -> i64, i64 {
    var end = i + 1;
    var df = 1;
    while end < postings.len && text[postings[end].start..postings[end].end] == term {
        if postings[end].doc != postings[end - 1].doc { df++; }
        end++;
    }
    return end, df;
}

fn contribution(postings: const Posting[:], lengths: const i64[:], i: i64&, end: i64, avg: f64, idf: f64) -> i64, f64 {
    let doc = postings[i].doc;
    let start = i;
    while i < end && postings[i].doc == doc { i++; }
    let tf = i - start;
    let size = 1.2 * (0.25 + 0.75 * lengths[doc] / avg);
    return doc, idf * (tf * 2.2 / (tf + size));
}

// Only small, fully indexed collections with verified source bytes reach
// this path. Store one BM25 contribution per (term, document), in the same
// sorted order as the uncached path. Keep f64 until channel construction.
fn compile_scores(view: View&, n: i64) {
    view.groups.clear();
    view.scores.clear();
    if n < 1 { return; }
    let avg: f64 = (view.total as f64) / n;
    let postings = view.postings[..];
    let text = view.terms[..];
    var i = 0;
    while i < postings.len {
        let first = postings[i];
        let term = text[first.start..first.end];
        let end, df = group_end(postings, text, term, i);
        let idf = log(1.0 + (n - df + 0.5) / (df + 0.5));
        while i < end {
            let doc, score = contribution(postings, view.lengths, i, end, avg, idf);
            view.scores.push(TermScore { doc: doc, value: score });
        }
        view.groups.push(TermGroup { start: first.start, end: first.end, through: view.scores.len });
    }
}

fn collect_ranks(view: View&, c: const avec::Collection&, query: const u8[:], limit: i64, indices: i64[>..]&) -> bool {
    let words = split(query, ' ');
    let n = avec::active_count(c);
    if query.len == 0 || words.len == 0 || n == 0 { return true; }
    if words.len > 1000 || limit < 1 || limit > 12 { return false; }
    if !view.indexed && !index_terms(view, c, query) { return false; }
    let postings = view.postings[..];
    if postings.len == 0 { return true; }
    let text = view.terms[..];
    var weights: Weight[>..] = [];
    weights.resize(c.docs.len, Weight { .. });
    var matches: i64[>..] = [];
    var seen: u8[>..] = [];
    seen.resize(c.docs.len * words.len, 0);
    if view.indexed {
        var begin = 0;
        for group in view.groups {
            let term = text[group.start..group.end];
            matches.clear();
            var exact = false;
            for word, j in words {
                if term == word { exact = true; matches.push(j); }
                else if find(term, word) >= 0 { matches.push(j); }
            }
            if matches.len > 0 {
                for item in view.scores[begin..group.through] {
                    if exact { weights[item.doc].exact += item.value; }
                    for j in matches {
                        weights[item.doc].literal += item.value;
                        seen[item.doc * words.len + j] = 1;
                    }
                }
            }
            begin = group.through;
        }
    } else {
        let avg: f64 = (view.total as f64) / n;
        var i = 0;
        while i < postings.len {
            let term = text[postings[i].start..postings[i].end];
            let end, df = group_end(postings, text, term, i);
            matches.clear();
            var exact = false;
            for word, j in words {
                if term == word { exact = true; }
                if find(term, word) >= 0 { matches.push(j); }
            }
            if matches.len == 0 { i = end; continue; }
            let idf = log(1.0 + (n - df + 0.5) / (df + 0.5));
            while i < end {
                let doc, score = contribution(postings, view.lengths, i, end, avg, idf);
                if exact { weights[doc].exact += score; }
                for j in matches {
                    weights[doc].literal += score;
                    seen[doc * words.len + j] = 1;
                }
            }
        }
    }
    var direct: Channel[>..] = [];
    var literal: Channel[>..] = [];
    for w, j in weights {
        if w.exact > 0.0 { offer(c, direct, Channel { doc: j, score: w.exact as! f32 }, limit); }
        if w.literal > 0.0 && !contains(seen[j * words.len..(j + 1) * words.len], 0) {
            offer(c, literal, Channel { doc: j, score: w.literal as! f32 }, limit);
        }
    }
    fuse(direct, literal, limit, indices);
    return true;
}
