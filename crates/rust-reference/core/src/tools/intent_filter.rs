//! Deterministic intent-driven BM25 filtering and 3-tier fallback retrieval
//! for oversized transient tool outputs and retained session artifacts.
//!
//! Raw tool output stays intact in [`crate::tools::ArtifactStore`]. When a
//! caller passes an explicit `intent` or queries retained artifacts via
//! `search(mode="bm25")`, this module chunks text along structural Markdown
//! headings while preserving fenced code blocks, ranks chunks through a
//! deterministic cascade (`bm25` -> `trigram` -> `fuzzy` -> `fallback_head_tail`),
//! and renders bounded Smart Snippets strictly inside the caller's byte budget.

use crate::text::truncate_utf8;
use crate::tools::builtin::search_fallback::find_fuzzy;
use crate::workspace::escape_control_chars_for_display;
use crate::workspace::retrieval::lexical::{build_lexical_index, query_terms, tokenize};
use crate::workspace::WorkspaceLexicalEngine;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

/// Raw tool outputs at or below this size pass through unfiltered unless they
/// also exceed the caller's result byte budget.
pub const INTENT_FILTER_THRESHOLD_BYTES: usize = 4 * 1024;
/// Maximum allowed byte length of an explicit `intent` query.
pub const MAX_INTENT_BYTES: usize = 512;
/// Default maximum ranked chunks returned by intent filtering or artifact BM25.
pub const DEFAULT_INTENT_MAX_RESULTS: usize = 5;
/// Hard ceiling on ranked chunks returned in a single artifact BM25 query.
pub const MAX_INTENT_RESULTS: usize = 20;
/// Default context lines before and after the strongest matching line in a chunk.
pub const DEFAULT_SNIPPET_CONTEXT_LINES: usize = 4;
/// Maximum context lines before and after the strongest matching line in a chunk.
pub const MAX_SNIPPET_CONTEXT_LINES: usize = 12;

const MAX_CHUNK_LINES: usize = 40;
const MAX_CHUNK_BYTES: usize = 4 * 1024;
/// Hard byte cap even inside an unclosed or unusually large fenced code block.
const MAX_FENCE_CHUNK_BYTES: usize = 12 * 1024;
const MAX_CHUNKS_PER_ARTIFACT: usize = 256;
pub(crate) const MAX_SCANNED_ARTIFACT_BYTES: usize = 4 * 1024 * 1024;
const MAX_SNIPPET_LINE_BYTES: usize = 400;
const MAX_INTENT_DISPLAY_BYTES: usize = 128;
const MAX_QUERY_TERMS: usize = 32;
const MAX_FUZZY_CHUNKS: usize = 256;
const MAX_FUZZY_LINES_PER_CHUNK: usize = 64;
const MIN_EFFECTIVE_BUDGET_BYTES: usize = 512;

/// Closed set of match tiers produced by deterministic intent filtering and
/// artifact BM25 retrieval.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum IntentMatchTier {
    PassThrough,
    Bm25,
    Trigram,
    Fuzzy,
    FallbackHeadTail,
}

impl IntentMatchTier {
    pub fn parse(value: &str) -> Result<Self, String> {
        match value {
            "pass_through" => Ok(Self::PassThrough),
            "bm25" => Ok(Self::Bm25),
            "trigram" => Ok(Self::Trigram),
            "fuzzy" => Ok(Self::Fuzzy),
            "fallback_head_tail" => Ok(Self::FallbackHeadTail),
            _ => Err(format!(
                "unknown intent match tier '{value}'; expected one of [pass_through, bm25, trigram, fuzzy, fallback_head_tail]"
            )),
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::PassThrough => "pass_through",
            Self::Bm25 => "bm25",
            Self::Trigram => "trigram",
            Self::Fuzzy => "fuzzy",
            Self::FallbackHeadTail => "fallback_head_tail",
        }
    }
}

/// Validate an optional `intent` parameter at the tool entry boundary.
pub(crate) fn validate_intent(args: &serde_json::Value) -> Result<Option<String>, String> {
    let Some(raw) = args.get("intent") else {
        return Ok(None);
    };
    if raw.is_null() {
        return Ok(None);
    }
    let Some(value) = raw.as_str() else {
        return Err("intent must be a string".to_string());
    };
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err("intent must not be empty".to_string());
    }
    if trimmed.len() > MAX_INTENT_BYTES {
        return Err(format!("intent exceeds the {MAX_INTENT_BYTES}-byte limit"));
    }
    Ok(Some(trimmed.to_string()))
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct TextChunk {
    pub heading: Option<String>,
    /// 1-based inclusive start line in the source document.
    pub start_line: usize,
    /// 1-based inclusive end line in the source document.
    pub end_line: usize,
    pub text: String,
}

#[derive(Clone, Debug)]
pub(crate) struct IndexedChunk {
    pub source_uri: Option<String>,
    pub heading: Option<String>,
    pub start_line: usize,
    pub end_line: usize,
    pub text: String,
}

#[derive(Clone, Debug)]
pub(crate) struct RankedChunkHit {
    pub chunk_index: usize,
    pub score: f64,
}

#[derive(Clone, Debug)]
pub(crate) struct IntentFilterOutcome {
    pub content: String,
    pub tier: IntentMatchTier,
    pub original_bytes: usize,
    pub filtered_bytes: usize,
    pub matched_chunks: usize,
    pub total_chunks: usize,
    pub was_filtered: bool,
}

/// Split text into bounded chunks along Markdown heading boundaries while
/// keeping fenced code blocks intact up to [`MAX_FENCE_CHUNK_BYTES`].
pub(crate) fn chunk_text_preserving_fences(text: &str) -> Vec<TextChunk> {
    if text.is_empty() {
        return Vec::new();
    }

    let mut chunks = Vec::new();
    let mut current_heading: Option<String> = None;
    let mut active_fence: Option<(char, usize)> = None;
    let mut chunk_start_line = 1usize;
    let mut chunk_lines: Vec<&str> = Vec::new();
    let mut chunk_bytes = 0usize;

    let flush = |chunks: &mut Vec<TextChunk>,
                 chunk_lines: &mut Vec<&str>,
                 chunk_bytes: &mut usize,
                 chunk_start_line: usize,
                 heading: &Option<String>| {
        if chunk_lines.is_empty() || chunks.len() >= MAX_CHUNKS_PER_ARTIFACT {
            chunk_lines.clear();
            *chunk_bytes = 0;
            return;
        }
        let end_line = chunk_start_line + chunk_lines.len() - 1;
        chunks.push(TextChunk {
            heading: heading.clone(),
            start_line: chunk_start_line,
            end_line,
            text: chunk_lines.join("\n"),
        });
        chunk_lines.clear();
        *chunk_bytes = 0;
    };

    for (zero_idx, line) in text.lines().enumerate() {
        if chunks.len() >= MAX_CHUNKS_PER_ARTIFACT {
            break;
        }
        let line_no = zero_idx + 1;
        let in_fence = active_fence.is_some();

        if let Some((fence_char, fence_len)) = active_fence {
            if is_closing_fence(line, fence_char, fence_len) {
                chunk_lines.push(line);
                chunk_bytes = chunk_bytes.saturating_add(line.len() + 1);
                active_fence = None;
                if chunk_lines.len() >= MAX_CHUNK_LINES || chunk_bytes >= MAX_CHUNK_BYTES {
                    flush(
                        &mut chunks,
                        &mut chunk_lines,
                        &mut chunk_bytes,
                        chunk_start_line,
                        &current_heading,
                    );
                    chunk_start_line = line_no + 1;
                }
                continue;
            }
            if chunk_bytes.saturating_add(line.len() + 1) > MAX_FENCE_CHUNK_BYTES
                && !chunk_lines.is_empty()
            {
                flush(
                    &mut chunks,
                    &mut chunk_lines,
                    &mut chunk_bytes,
                    chunk_start_line,
                    &current_heading,
                );
                chunk_start_line = line_no;
            }
            chunk_lines.push(line);
            chunk_bytes = chunk_bytes.saturating_add(line.len() + 1);
            continue;
        }

        if let Some(fence) = parse_opening_fence(line) {
            if !chunk_lines.is_empty()
                && (chunk_lines.len() + 4 >= MAX_CHUNK_LINES
                    || chunk_bytes.saturating_add(line.len() + 1) >= MAX_CHUNK_BYTES)
            {
                flush(
                    &mut chunks,
                    &mut chunk_lines,
                    &mut chunk_bytes,
                    chunk_start_line,
                    &current_heading,
                );
                chunk_start_line = line_no;
            }
            if chunk_lines.is_empty() {
                chunk_start_line = line_no;
            }
            active_fence = Some(fence);
            chunk_lines.push(line);
            chunk_bytes = chunk_bytes.saturating_add(line.len() + 1);
            continue;
        }

        if !in_fence {
            if let Some(heading_text) = parse_markdown_heading(line) {
                if !chunk_lines.is_empty() {
                    flush(
                        &mut chunks,
                        &mut chunk_lines,
                        &mut chunk_bytes,
                        chunk_start_line,
                        &current_heading,
                    );
                }
                current_heading = Some(heading_text);
                chunk_start_line = line_no;
                chunk_lines.push(line);
                chunk_bytes = line.len() + 1;
                continue;
            }
        }

        if !chunk_lines.is_empty()
            && (chunk_lines.len() >= MAX_CHUNK_LINES
                || chunk_bytes.saturating_add(line.len() + 1) > MAX_CHUNK_BYTES)
        {
            flush(
                &mut chunks,
                &mut chunk_lines,
                &mut chunk_bytes,
                chunk_start_line,
                &current_heading,
            );
            chunk_start_line = line_no;
        }

        if chunk_lines.is_empty() {
            chunk_start_line = line_no;
        }
        chunk_lines.push(line);
        chunk_bytes = chunk_bytes.saturating_add(line.len() + 1);
    }

    flush(
        &mut chunks,
        &mut chunk_lines,
        &mut chunk_bytes,
        chunk_start_line,
        &current_heading,
    );
    chunks
}

fn parse_markdown_heading(line: &str) -> Option<String> {
    let trimmed = line.trim_start();
    let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
    if !(1..=6).contains(&hashes) {
        return None;
    }
    let rest = trimmed[hashes..].strip_prefix(' ')?;
    let title = rest.trim();
    if title.is_empty() {
        None
    } else {
        Some(truncate_utf8(title, 96).to_string())
    }
}

fn parse_opening_fence(line: &str) -> Option<(char, usize)> {
    let trimmed = line.trim_start();
    let first = trimmed.chars().next()?;
    if first != '`' && first != '~' {
        return None;
    }
    let count = trimmed.chars().take_while(|&ch| ch == first).count();
    if count < 3 {
        return None;
    }
    // Backtick info strings cannot contain backticks in CommonMark.
    if first == '`' && trimmed[count..].contains('`') {
        return None;
    }
    Some((first, count))
}

fn is_closing_fence(line: &str, fence_char: char, open_len: usize) -> bool {
    let trimmed = line.trim_start();
    let count = trimmed.chars().take_while(|&ch| ch == fence_char).count();
    count >= open_len && trimmed[count * fence_char.len_utf8()..].trim().is_empty()
}

/// Rank indexed chunks through the 3-tier deterministic cascade:
/// 1. BM25 lexical scoring (camelCase, snake_case, CJK unigram+bigram).
/// 2. Lowercase trigram / literal substring overlap fallback.
/// 3. Bounded typo-tolerant fuzzy line alignment fallback.
pub(crate) fn rank_indexed_chunks(
    chunks: &[IndexedChunk],
    query: &str,
    limit: usize,
) -> (IntentMatchTier, Vec<RankedChunkHit>) {
    if chunks.is_empty() || limit == 0 {
        return (IntentMatchTier::FallbackHeadTail, Vec::new());
    }
    let limit = limit.min(MAX_INTENT_RESULTS);

    // Tier 1: BM25 lexical scoring via Aster's existing PortableLexicalIndex.
    // Pre-filter zero-token chunks and keep an explicit index map because
    // `PortableLexicalIndex::build` omits zero-token documents from its dense
    // document vector.
    let terms = query_terms(query, MAX_QUERY_TERMS);
    if !terms.is_empty() {
        let mut docs: Vec<(String, String)> = Vec::new();
        let mut doc_to_chunk: Vec<usize> = Vec::new();
        for (idx, chunk) in chunks.iter().enumerate() {
            let text = match &chunk.heading {
                Some(heading) => format!("{heading}\n{}", chunk.text),
                None => chunk.text.clone(),
            };
            if tokenize(&text).is_empty() {
                continue;
            }
            doc_to_chunk.push(idx);
            docs.push((format!("c{idx}"), text));
        }
        if !docs.is_empty() {
            if let Ok(index) = build_lexical_index(docs, WorkspaceLexicalEngine::Portable) {
                if let Ok(hits) = index.search(&terms, limit) {
                    let ranked: Vec<RankedChunkHit> = hits
                        .into_iter()
                        .filter_map(|(doc_index, score)| {
                            doc_to_chunk
                                .get(doc_index)
                                .copied()
                                .map(|chunk_index| RankedChunkHit { chunk_index, score })
                        })
                        .collect();
                    if !ranked.is_empty() {
                        return (IntentMatchTier::Bm25, ranked);
                    }
                }
            }
        }
    }

    // Tier 2: Substring + character trigram overlap fallback.
    let trigram_hits = rank_by_trigram(chunks, query, limit);
    if !trigram_hits.is_empty() {
        return (IntentMatchTier::Trigram, trigram_hits);
    }

    // Tier 3: Bounded typo-tolerant fuzzy alignment fallback.
    let fuzzy_hits = rank_by_fuzzy(chunks, query, limit);
    if !fuzzy_hits.is_empty() {
        return (IntentMatchTier::Fuzzy, fuzzy_hits);
    }

    (IntentMatchTier::FallbackHeadTail, Vec::new())
}

fn char_trigrams(text: &str) -> HashSet<String> {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() < 3 {
        return HashSet::new();
    }
    chars
        .windows(3)
        .filter(|window| !window.iter().all(|ch| ch.is_whitespace()))
        .map(|window| window.iter().collect::<String>())
        .collect()
}

fn rank_by_trigram(chunks: &[IndexedChunk], query: &str, limit: usize) -> Vec<RankedChunkHit> {
    let query_lower = query.trim().to_lowercase();
    if query_lower.is_empty() {
        return Vec::new();
    }
    let query_tokens: Vec<&str> = query_lower
        .split_whitespace()
        .filter(|token| !token.is_empty())
        .collect();
    let query_trigrams = char_trigrams(&query_lower);

    let mut scored: Vec<RankedChunkHit> = Vec::new();
    for (chunk_index, chunk) in chunks.iter().enumerate() {
        let haystack = chunk.text.to_lowercase();
        let exact_phrase = haystack.contains(&query_lower);
        let token_hits = query_tokens
            .iter()
            .filter(|&&token| haystack.contains(token))
            .count();

        let trigram_ratio = if !query_trigrams.is_empty() {
            let chunk_trigrams = char_trigrams(&haystack);
            let overlap = query_trigrams
                .iter()
                .filter(|gram| chunk_trigrams.contains(gram.as_str()))
                .count();
            overlap as f64 / query_trigrams.len() as f64
        } else {
            0.0
        };

        // Require either a literal substring/token hit or meaningful trigram overlap (>= 0.34).
        if !exact_phrase && token_hits == 0 && trigram_ratio < 0.34 {
            continue;
        }
        let token_ratio = if query_tokens.is_empty() {
            0.0
        } else {
            token_hits as f64 / query_tokens.len() as f64
        };
        let score = if exact_phrase { 2.0 } else { 0.0 } + token_ratio + trigram_ratio;
        scored.push(RankedChunkHit { chunk_index, score });
    }

    scored.sort_by(|left, right| {
        right
            .score
            .total_cmp(&left.score)
            .then_with(|| left.chunk_index.cmp(&right.chunk_index))
    });
    scored.truncate(limit);
    scored
}

fn rank_by_fuzzy(chunks: &[IndexedChunk], query: &str, limit: usize) -> Vec<RankedChunkHit> {
    let needles: Vec<&str> = query
        .split_whitespace()
        .filter(|token| token.chars().count() >= 3)
        .take(6)
        .collect();
    if needles.is_empty() {
        return Vec::new();
    }
    let mut scored: Vec<RankedChunkHit> = Vec::new();
    for (chunk_index, chunk) in chunks.iter().take(MAX_FUZZY_CHUNKS).enumerate() {
        let mut best_chunk_score = 0i32;
        for line in chunk.text.lines().take(MAX_FUZZY_LINES_PER_CHUNK) {
            let mut line_score = 0i32;
            for needle in &needles {
                if let Some(hit) = find_fuzzy(needle, line, true) {
                    line_score = line_score.saturating_add(hit.score);
                }
            }
            if line_score > best_chunk_score {
                best_chunk_score = line_score;
            }
        }
        if best_chunk_score > 0 {
            scored.push(RankedChunkHit {
                chunk_index,
                score: f64::from(best_chunk_score),
            });
        }
    }
    scored.sort_by(|left, right| {
        right
            .score
            .total_cmp(&left.score)
            .then_with(|| left.chunk_index.cmp(&right.chunk_index))
    });
    scored.truncate(limit);
    scored
}

/// Render a localized Smart Snippet centered on the strongest matching line in `chunk`.
pub(crate) fn render_smart_snippet(
    chunk: &IndexedChunk,
    query: &str,
    context_lines: usize,
    max_bytes: usize,
) -> String {
    if max_bytes == 0 || chunk.text.is_empty() {
        return String::new();
    }
    let lines: Vec<&str> = chunk.text.lines().collect();
    if lines.is_empty() {
        return String::new();
    }

    let query_lower = query.trim().to_lowercase();
    let terms: HashSet<String> = query_terms(query, MAX_QUERY_TERMS).into_iter().collect();
    let best_idx = lines
        .iter()
        .enumerate()
        .max_by_key(|(idx, line)| {
            let lower = line.to_lowercase();
            let literal = !query_lower.is_empty() && lower.contains(&query_lower);
            let token_hits = tokenize(line)
                .iter()
                .filter(|token| terms.contains(token.as_str()))
                .count();
            let fuzzy_score = if !literal && token_hits == 0 {
                query
                    .split_whitespace()
                    .filter(|token| token.chars().count() >= 3)
                    .take(4)
                    .filter_map(|token| find_fuzzy(token, line, true).map(|hit| hit.score))
                    .sum::<i32>()
            } else {
                0
            };
            (literal, token_hits, fuzzy_score, std::cmp::Reverse(*idx))
        })
        .map_or(0, |(idx, _)| idx);

    let ctx = context_lines.min(MAX_SNIPPET_CONTEXT_LINES);
    let start = best_idx.saturating_sub(ctx);
    let end = (best_idx + ctx + 1).min(lines.len());

    let mut out = String::new();
    if start > 0 && out.len() + 10 <= max_bytes {
        out.push_str("     | ...\n");
    }
    for (rel_idx, line) in lines[start..end].iter().enumerate() {
        let global_line = chunk.start_line.saturating_add(start + rel_idx);
        let safe = escape_control_chars_for_display(line);
        let clipped = truncate_utf8(&safe, MAX_SNIPPET_LINE_BYTES);
        let suffix = if clipped.len() < safe.len() {
            "..."
        } else {
            ""
        };
        let rendered_line = format!("{global_line:>5} | {clipped}{suffix}\n");
        if out.len().saturating_add(rendered_line.len()) > max_bytes {
            let remaining = max_bytes.saturating_sub(out.len());
            if out.is_empty() && remaining > 0 {
                out.push_str(truncate_utf8(&rendered_line, remaining));
            }
            break;
        }
        out.push_str(&rendered_line);
    }
    if end < lines.len() && out.len().saturating_add(11) <= max_bytes {
        out.push_str("     | ...\n");
    }
    out.trim_end_matches('\n').to_string()
}

/// Filter a single tool's output according to `intent` while strictly obeying
/// `budget_bytes` and preserving an explicit pointer to the full artifact URI.
pub(crate) fn filter_output_by_intent(
    content: &str,
    intent: &str,
    budget_bytes: usize,
    artifact_uri: Option<&str>,
) -> IntentFilterOutcome {
    let original_bytes = content.len();
    let effective_budget = budget_bytes.max(MIN_EFFECTIVE_BUDGET_BYTES);

    if original_bytes <= INTENT_FILTER_THRESHOLD_BYTES && original_bytes <= effective_budget {
        return IntentFilterOutcome {
            content: content.to_string(),
            tier: IntentMatchTier::PassThrough,
            original_bytes,
            filtered_bytes: original_bytes,
            matched_chunks: 0,
            total_chunks: 0,
            was_filtered: false,
        };
    }

    let raw_chunks = chunk_text_preserving_fences(content);
    let total_chunks = raw_chunks.len();
    let indexed: Vec<IndexedChunk> = raw_chunks
        .into_iter()
        .map(|chunk| IndexedChunk {
            source_uri: None,
            heading: chunk.heading,
            start_line: chunk.start_line,
            end_line: chunk.end_line,
            text: chunk.text,
        })
        .collect();

    let (tier, hits) = rank_indexed_chunks(&indexed, intent, DEFAULT_INTENT_MAX_RESULTS);
    let escaped_intent = escape_control_chars_for_display(intent);
    let safe_intent = truncate_utf8(&escaped_intent, MAX_INTENT_DISPLAY_BYTES);
    let footer = artifact_uri.map(|uri| {
        format!(
            "\n\n{}{uri} — page it with read (file_path=this URI, offset) or search (mode=grep or bm25, path=this URI)]",
            crate::tools::FULL_OUTPUT_ARTIFACT_MARKER
        )
    });
    let footer_len = footer.as_deref().map_or(0, str::len);
    let body_budget = effective_budget.saturating_sub(footer_len);

    let mut body = String::new();
    let mut shown = 0usize;

    if !hits.is_empty() {
        let header = format!(
            "[intent filter ({}): top {} of {} chunks for \"{}\" (original {} bytes)]\n",
            tier.as_str(),
            hits.len(),
            total_chunks,
            safe_intent,
            original_bytes,
        );
        body.push_str(truncate_utf8(&header, body_budget));

        let per_hit_budget = body_budget
            .saturating_sub(body.len())
            .checked_div(hits.len())
            .unwrap_or(0)
            .max(256);

        for (rank, hit) in hits.iter().enumerate() {
            let Some(chunk) = indexed.get(hit.chunk_index) else {
                continue;
            };
            let remaining = body_budget.saturating_sub(body.len());
            if remaining < 64 {
                break;
            }
            let heading_suffix = chunk
                .heading
                .as_deref()
                .map(|heading| format!(" | {heading}"))
                .unwrap_or_default();
            let entry_header = format!(
                "\n[#{rank_no} L{}-L{} score={:.2}{heading_suffix}]\n",
                chunk.start_line,
                chunk.end_line,
                hit.score,
                rank_no = rank + 1,
            );
            if entry_header.len() + 32 > remaining {
                break;
            }
            let snippet_budget = remaining
                .min(per_hit_budget)
                .saturating_sub(entry_header.len());
            let snippet =
                render_smart_snippet(chunk, intent, DEFAULT_SNIPPET_CONTEXT_LINES, snippet_budget);
            if snippet.is_empty() {
                continue;
            }
            body.push_str(&entry_header);
            body.push_str(&snippet);
            shown += 1;
        }
    }

    let final_tier = if shown > 0 {
        tier
    } else {
        body.clear();
        let header = format!(
            "[intent filter (fallback_head_tail): 0 matches for \"{}\" in {} bytes; showing bounded head/tail preview]\n\n",
            safe_intent, original_bytes,
        );
        body.push_str(truncate_utf8(&header, body_budget));
        let preview_budget = body_budget.saturating_sub(body.len());
        body.push_str(&bounded_head_tail_preview(content, preview_budget));
        IntentMatchTier::FallbackHeadTail
    };

    if let Some(footer_text) = footer {
        if body.len().saturating_add(footer_text.len()) <= effective_budget {
            body.push_str(&footer_text);
        } else {
            let trimmed_budget = effective_budget.saturating_sub(footer_text.len());
            let trimmed = truncate_utf8(&body, trimmed_budget).to_string();
            body = format!("{trimmed}{footer_text}");
        }
    }

    if body.len() > effective_budget {
        body = truncate_utf8(&body, effective_budget).to_string();
    }

    let filtered_bytes = body.len();
    IntentFilterOutcome {
        content: body,
        tier: final_tier,
        original_bytes,
        filtered_bytes,
        matched_chunks: shown,
        total_chunks,
        was_filtered: true,
    }
}

fn bounded_head_tail_preview(content: &str, max_bytes: usize) -> String {
    if content.len() <= max_bytes {
        return content.to_string();
    }
    const SEP: &str = "\n\n[... middle omitted ...]\n\n";
    if max_bytes <= SEP.len() {
        return truncate_utf8(content, max_bytes).to_string();
    }
    let available = max_bytes - SEP.len();
    let head_budget = (available * 2) / 3;
    let tail_budget = available.saturating_sub(head_budget);
    let head = truncate_utf8(content, head_budget);
    let mut tail_start = content.len().saturating_sub(tail_budget);
    while tail_start < content.len() && !content.is_char_boundary(tail_start) {
        tail_start += 1;
    }
    let tail = &content[tail_start..];
    format!("{head}{SEP}{tail}")
}

#[cfg(test)]
#[path = "intent_filter_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "intent_filter_formal_verification.rs"]
mod formal_verification;
