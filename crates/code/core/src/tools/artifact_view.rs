//! Model-facing pages and search over retained `aster://tool-output/...` artifacts.
//!
//! A lossy tool-result transform or intent filter keeps the original bytes in
//! the session artifact store. `read` pages a single artifact while `search`
//! supports `mode=grep` and `mode=bm25` over a single artifact URI, a tool
//! scope (`aster://tool-output/<tool>`), or all retained session artifacts
//! (`aster://tool-output`).

use super::builtin::grep::GrepOutputMode;
use super::intent_filter::{
    chunk_text_preserving_fences, rank_indexed_chunks, render_smart_snippet, IndexedChunk,
    IntentMatchTier, DEFAULT_INTENT_MAX_RESULTS, DEFAULT_SNIPPET_CONTEXT_LINES, MAX_INTENT_RESULTS,
    MAX_SCANNED_ARTIFACT_BYTES, MAX_SNIPPET_CONTEXT_LINES,
};
use super::pagination::PageRequest;
use super::types::{ToolContext, ToolOutput};
use super::{ToolArtifact, MAX_LINE_LENGTH, MAX_READ_LINES};
use crate::text::truncate_utf8;

pub(crate) const TOOL_OUTPUT_URI_ROOT: &str = "aster://tool-output";
pub(crate) const TOOL_OUTPUT_URI_PREFIX: &str = "aster://tool-output/";
const MAX_GREP_CONTEXT: usize = 8;
const MAX_GREP_OUTPUT_BYTES: usize = 64 * 1_024;
const MAX_BM25_QUERY_BYTES: usize = 2_048;

pub(crate) fn is_tool_output_uri(path: &str) -> bool {
    path == TOOL_OUTPUT_URI_ROOT || path.starts_with(TOOL_OUTPUT_URI_PREFIX)
}

/// Closed classification of a `aster://tool-output...` path before store lookup.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum ArtifactTarget<'a> {
    /// All retained session artifacts (`aster://tool-output` or `aster://tool-output/`).
    All,
    /// All retained artifacts produced by one tool (`aster://tool-output/<tool>`).
    ByTool { tool: &'a str },
    /// One content-addressed artifact (`aster://tool-output/<tool>/<64-hex-sha256>`).
    Single {
        uri: &'a str,
        tool: &'a str,
        digest: &'a str,
    },
}

fn valid_tool_segment(segment: &str) -> bool {
    !segment.is_empty()
        && segment
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
}

/// Classify and validate an `aster://tool-output...` target fail-closed before
/// touching the artifact store.
pub(crate) fn parse_artifact_target(path: &str) -> Result<ArtifactTarget<'_>, String> {
    if path == TOOL_OUTPUT_URI_ROOT {
        return Ok(ArtifactTarget::All);
    }
    let Some(rest) = path.strip_prefix(TOOL_OUTPUT_URI_PREFIX) else {
        return Err(format!(
            "Invalid tool output path '{path}'. Expected 'aster://tool-output', 'aster://tool-output/<tool>', or 'aster://tool-output/<tool>/<64-hex-sha256>'."
        ));
    };
    if rest.is_empty() {
        return Ok(ArtifactTarget::All);
    }
    if let Some((tool, digest)) = rest.split_once('/') {
        if !valid_tool_segment(tool) || crate::content_digest::validate_sha256_hex(digest).is_err()
        {
            return Err(format!(
                "Invalid tool output path (aster://tool-output/<tool>/<digest>). Expected a SHA-256 digest of 64 lowercase hex characters, got {} characters. Please copy the complete path from the previous tool result.",
                digest.chars().count()
            ));
        }
        return Ok(ArtifactTarget::Single {
            uri: path,
            tool,
            digest,
        });
    }
    if !valid_tool_segment(rest) {
        return Err(format!(
            "Invalid tool output scope '{path}'. Tool segment must contain only ASCII letters, digits, '_' or '-'."
        ));
    }
    Ok(ArtifactTarget::ByTool { tool: rest })
}

fn load_single(ctx: &ToolContext, uri: &str) -> Result<String, String> {
    match parse_artifact_target(uri)? {
        ArtifactTarget::Single { uri, .. } => {
            let store = ctx.artifact_store.as_ref().ok_or_else(|| {
                format!("{uri} is not readable here: this session retains tool output outside the local artifact store")
            })?;
            store.get(uri).map(|artifact| artifact.content).ok_or_else(|| {
                format!("{uri} is not retained in this session (evicted by the artifact limit or never produced here)")
            })
        }
        ArtifactTarget::All | ArtifactTarget::ByTool { .. } => Err(format!(
            "'{uri}' is a multi-artifact scope; read requires a single artifact URI (aster://tool-output/<tool>/<64-hex-sha256>). Use search (mode=bm25 or grep) to query across artifacts."
        )),
    }
}

fn load_target_artifacts<'a>(
    ctx: &ToolContext,
    path: &'a str,
) -> Result<(ArtifactTarget<'a>, Vec<ToolArtifact>, bool), String> {
    let target = parse_artifact_target(path)?;
    let store = ctx.artifact_store.as_ref().ok_or_else(|| {
        format!("{path} is not readable here: this session retains tool output outside the local artifact store")
    })?;
    match target {
        ArtifactTarget::Single { uri, .. } => {
            let artifact = store.get(uri).ok_or_else(|| {
                format!("{uri} is not retained in this session (evicted by the artifact limit or never produced here)")
            })?;
            Ok((target, vec![artifact], false))
        }
        ArtifactTarget::ByTool { tool } => {
            let mut selected = Vec::new();
            let mut scanned_bytes = 0usize;
            let mut truncated = false;
            // Scan newest retained artifacts first so recent logs win budget.
            for artifact in store.artifacts().into_iter().rev() {
                if artifact.tool_name != tool {
                    continue;
                }
                if scanned_bytes.saturating_add(artifact.content.len()) > MAX_SCANNED_ARTIFACT_BYTES
                    && !selected.is_empty()
                {
                    truncated = true;
                    break;
                }
                scanned_bytes = scanned_bytes.saturating_add(artifact.content.len());
                selected.push(artifact);
            }
            Ok((target, selected, truncated))
        }
        ArtifactTarget::All => {
            let mut selected = Vec::new();
            let mut scanned_bytes = 0usize;
            let mut truncated = false;
            for artifact in store.artifacts().into_iter().rev() {
                if scanned_bytes.saturating_add(artifact.content.len()) > MAX_SCANNED_ARTIFACT_BYTES
                    && !selected.is_empty()
                {
                    truncated = true;
                    break;
                }
                scanned_bytes = scanned_bytes.saturating_add(artifact.content.len());
                selected.push(artifact);
            }
            Ok((target, selected, truncated))
        }
    }
}

fn display_line(line: &str) -> &str {
    truncate_utf8(line, MAX_LINE_LENGTH)
}

/// One `read` page of a single artifact, numbered like a workspace file read.
pub(crate) fn read_page(
    ctx: &ToolContext,
    uri: &str,
    offset: usize,
    limit: usize,
    byte_offset: usize,
) -> ToolOutput {
    let content = match load_single(ctx, uri) {
        Ok(content) => content,
        Err(error) => return ToolOutput::error(error),
    };
    let lines = content.lines().collect::<Vec<_>>();
    let limit = limit.min(MAX_READ_LINES);
    if offset > lines.len() {
        return ToolOutput::error(format!(
            "Offset {offset} exceeds artifact length ({} lines)",
            lines.len()
        ));
    }
    let end = offset.saturating_add(limit).min(lines.len());
    let page = match super::builtin::read::numbered_page(
        &lines[offset..end],
        offset,
        byte_offset,
        ctx.result_budget_bytes(),
    ) {
        Ok(page) => page,
        Err(error) => return ToolOutput::error(error),
    };
    let end = offset + page.returned;
    let mut output = page.text;
    let next_offset = (end < lines.len()).then_some(end);
    if let Some(next) = next_offset {
        output.push_str(&format!(
            "\n... (more lines available; continue with offset={next})\n"
        ));
    } else if output.is_empty() {
        output.push_str("(end of artifact)\n");
    }
    ToolOutput::success(output).with_metadata(serde_json::json!({
        "source_anchors": [uri],
        "range": {
            "offset": offset,
            "returned_lines": end - offset,
            "next_offset": next_offset,
            "eof": next_offset.is_none(),
            "total_lines": lines.len(),
        }
    }))
}

/// Regular-expression line search inside one artifact or a multi-artifact scope.
pub(crate) fn grep(
    ctx: &ToolContext,
    uri: &str,
    pattern: &str,
    case_insensitive: bool,
    context: usize,
    output_mode: GrepOutputMode,
    page_request: PageRequest,
) -> ToolOutput {
    let (target, artifacts, scanned_truncated) = match load_target_artifacts(ctx, uri) {
        Ok(loaded) => loaded,
        Err(error) => return ToolOutput::error(error),
    };
    let regex = match regex::RegexBuilder::new(pattern)
        .case_insensitive(case_insensitive)
        .build()
    {
        Ok(regex) => regex,
        Err(error) => return ToolOutput::error(format!("invalid regular expression: {error}")),
    };

    if matches!(target, ArtifactTarget::Single { .. }) {
        let content = artifacts
            .into_iter()
            .next()
            .map(|artifact| artifact.content)
            .unwrap_or_default();
        return grep_single_content(
            ctx,
            uri,
            &content,
            &regex,
            context,
            output_mode,
            page_request,
        );
    }

    grep_multi_artifacts(
        ctx,
        uri,
        &artifacts,
        scanned_truncated,
        &regex,
        context,
        output_mode,
        page_request,
    )
}

fn grep_single_content(
    ctx: &ToolContext,
    uri: &str,
    content: &str,
    regex: &regex::Regex,
    context: usize,
    output_mode: GrepOutputMode,
    page_request: PageRequest,
) -> ToolOutput {
    let lines = content.lines().collect::<Vec<_>>();
    let context = context.min(MAX_GREP_CONTEXT);
    let matches = lines
        .iter()
        .enumerate()
        .filter_map(|(index, line)| regex.is_match(line).then_some(index))
        .collect::<Vec<_>>();
    let search = serde_json::json!({
        "matching_lines": matches.len(),
        "matching_files": usize::from(!matches.is_empty()),
        "truncated": false,
    });
    if output_mode == GrepOutputMode::Summary {
        return ToolOutput::success(format!(
            "{} matching line(s) in {} file(s)",
            matches.len(),
            usize::from(!matches.is_empty())
        ))
        .with_metadata(serde_json::json!({
            "output_mode": output_mode.as_str(), "source_anchors":[uri], "search":search,
        }));
    }
    if matches!(
        output_mode,
        GrepOutputMode::Count | GrepOutputMode::FilesWithMatches
    ) {
        let paths = if matches.is_empty() {
            vec![]
        } else {
            vec![uri]
        };
        let page = match page_request.page(paths) {
            Ok(page) => page,
            Err(error) => return ToolOutput::error(error),
        };
        let output = if page.items.is_empty() {
            "No matches found".into()
        } else if output_mode == GrepOutputMode::Count {
            format!("{uri}: {} matching line(s)", matches.len())
        } else {
            uri.into()
        };
        return ToolOutput::success(output).with_metadata(serde_json::json!({
            "output_mode":output_mode.as_str(), "source_anchors":page.items,
            "search":search, "page":page.metadata(), "matches":matches.len(),
        }));
    }
    let mut page = match page_request.page(matches) {
        Ok(page) => page,
        Err(error) => return ToolOutput::error(error),
    };
    let mut output = String::new();
    let mut shown = 0usize;
    let mut printed_until = 0usize;
    let mut budget_hit = false;
    let budget = MAX_GREP_OUTPUT_BYTES
        .min(ctx.result_budget_bytes())
        .saturating_sub(super::builtin::read::PAGE_CONTINUATION_RESERVE_BYTES);
    for &index in &page.items {
        let start = index.saturating_sub(context).max(printed_until);
        let end = (index + context + 1).min(lines.len());
        let mut entry = String::new();
        if printed_until > 0 && start > printed_until {
            entry.push_str("--\n");
        }
        for (line_index, line) in lines.iter().enumerate().take(end).skip(start) {
            let separator = if line_index == index { ':' } else { '-' };
            entry.push_str(&format!(
                "{}{separator}{}\n",
                line_index + 1,
                display_line(line)
            ));
        }
        if output.len() + entry.len() > budget {
            budget_hit = true;
            if shown > 0 {
                break;
            }
            // A wide context must not hide the match or prevent cursor progress.
            let label = format!("{}:", index + 1);
            let bytes = budget.saturating_sub(label.len() + 1).min(MAX_LINE_LENGTH);
            entry = format!("{label}{}\n", truncate_utf8(lines[index], bytes));
        }
        output.push_str(&entry);
        printed_until = end;
        shown += 1;
        if budget_hit {
            break;
        }
    }
    page.items.truncate(shown);
    let next = page.offset + shown;
    page.next_cursor = (next < page.total_items).then(|| next.to_string());
    if let Some(cursor) = &page.next_cursor {
        let reason = if budget_hit { "output budget" } else { "limit" };
        output.push_str(&format!(
            "\n... {}/{} matches ({reason}). Continue with cursor={cursor}; read exact lines with read file_path={uri} offset=<line-1>.\n",
            shown,
            page.total_items
        ));
    } else if budget_hit {
        output.push_str(&format!(
            "\nMatch context clipped; read exact lines with read file_path={uri} offset=<line-1>.\n"
        ));
    }
    if output.is_empty() {
        output = format!("No matches in {uri} ({} lines)", lines.len());
    }
    ToolOutput::success(output).with_metadata(serde_json::json!({
        "output_mode": output_mode.as_str(),
        "source_anchors": [uri],
        "matches": page.total_items,
        "shown_matches": shown,
        "search":search,
        "page":page.metadata(),
    }))
}

#[allow(clippy::too_many_arguments)]
fn grep_multi_artifacts(
    ctx: &ToolContext,
    scope: &str,
    artifacts: &[ToolArtifact],
    scanned_truncated: bool,
    regex: &regex::Regex,
    context: usize,
    output_mode: GrepOutputMode,
    page_request: PageRequest,
) -> ToolOutput {
    let context = context.min(MAX_GREP_CONTEXT);
    let mut per_artifact: Vec<(&ToolArtifact, Vec<usize>)> = Vec::new();
    let mut flat_matches: Vec<(usize, usize)> = Vec::new();
    for (artifact_idx, artifact) in artifacts.iter().enumerate() {
        let matched: Vec<usize> = artifact
            .content
            .lines()
            .enumerate()
            .filter_map(|(line_idx, line)| regex.is_match(line).then_some(line_idx))
            .collect();
        if !matched.is_empty() {
            for &line_idx in &matched {
                flat_matches.push((artifact_idx, line_idx));
            }
            per_artifact.push((artifact, matched));
        }
    }
    let total_lines = flat_matches.len();
    let matching_files = per_artifact.len();
    let search = serde_json::json!({
        "matching_lines": total_lines,
        "matching_files": matching_files,
        "searched_artifacts": artifacts.len(),
        "truncated": scanned_truncated,
    });
    let matched_uris: Vec<String> = per_artifact
        .iter()
        .map(|(artifact, _)| artifact.artifact_uri.clone())
        .collect();

    if output_mode == GrepOutputMode::Summary {
        return ToolOutput::success(format!(
            "{total_lines} matching line(s) in {matching_files} artifact(s) (searched {})",
            artifacts.len()
        ))
        .with_metadata(serde_json::json!({
            "output_mode": output_mode.as_str(),
            "source_anchors": matched_uris,
            "search": search,
        }));
    }

    if matches!(
        output_mode,
        GrepOutputMode::Count | GrepOutputMode::FilesWithMatches
    ) {
        let rows: Vec<String> = per_artifact
            .iter()
            .map(|(artifact, lines)| {
                if output_mode == GrepOutputMode::Count {
                    format!(
                        "{}: {} matching line(s)",
                        artifact.artifact_uri,
                        lines.len()
                    )
                } else {
                    artifact.artifact_uri.clone()
                }
            })
            .collect();
        let page = match page_request.page(rows) {
            Ok(page) => page,
            Err(error) => return ToolOutput::error(error),
        };
        let output = if page.items.is_empty() {
            format!("No matches found in {scope}")
        } else {
            page.items.join("\n")
        };
        return ToolOutput::success(output).with_metadata(serde_json::json!({
            "output_mode": output_mode.as_str(),
            "source_anchors": matched_uris,
            "search": search,
            "page": page.metadata(),
            "matches": total_lines,
        }));
    }

    let mut page = match page_request.page(flat_matches) {
        Ok(page) => page,
        Err(error) => return ToolOutput::error(error),
    };
    let mut output = String::new();
    let mut shown = 0usize;
    let mut budget_hit = false;
    let budget = MAX_GREP_OUTPUT_BYTES
        .min(ctx.result_budget_bytes())
        .saturating_sub(super::builtin::read::PAGE_CONTINUATION_RESERVE_BYTES);

    for &(artifact_idx, line_idx) in &page.items {
        let Some(artifact) = artifacts.get(artifact_idx) else {
            continue;
        };
        let lines: Vec<&str> = artifact.content.lines().collect();
        let start = line_idx.saturating_sub(context);
        let end = (line_idx + context + 1).min(lines.len());
        let mut entry = String::new();
        for (idx, line) in lines.iter().enumerate().take(end).skip(start) {
            let separator = if idx == line_idx { ':' } else { '-' };
            entry.push_str(&format!(
                "{}:{}{separator}{}\n",
                artifact.artifact_uri,
                idx + 1,
                display_line(line)
            ));
        }
        if output.len().saturating_add(entry.len()) > budget {
            budget_hit = true;
            if shown > 0 {
                break;
            }
            let label = format!("{}:{}:", artifact.artifact_uri, line_idx + 1);
            let bytes = budget.saturating_sub(label.len() + 1).min(MAX_LINE_LENGTH);
            entry = format!("{label}{}\n", truncate_utf8(lines[line_idx], bytes));
        }
        output.push_str(&entry);
        shown += 1;
        if budget_hit {
            break;
        }
    }
    page.items.truncate(shown);
    let next = page.offset + shown;
    page.next_cursor = (next < page.total_items).then(|| next.to_string());
    if let Some(cursor) = &page.next_cursor {
        let reason = if budget_hit { "output budget" } else { "limit" };
        output.push_str(&format!(
            "\n... {}/{} matches ({reason}). Continue with cursor={cursor}.\n",
            shown, page.total_items
        ));
    }
    if output.is_empty() {
        output = format!(
            "No matches in {scope} (searched {} artifact(s))",
            artifacts.len()
        );
    }
    ToolOutput::success(output).with_metadata(serde_json::json!({
        "output_mode": output_mode.as_str(),
        "source_anchors": matched_uris,
        "matches": page.total_items,
        "shown_matches": shown,
        "search": search,
        "page": page.metadata(),
    }))
}

/// Ranked BM25 (with trigram & fuzzy fallback cascade) search over one retained
/// artifact URI, a tool scope (`aster://tool-output/<tool>`), or all session
/// artifacts (`aster://tool-output`).
pub(crate) fn bm25_search(
    ctx: &ToolContext,
    path: &str,
    query: &str,
    limit: Option<usize>,
    context_lines: Option<usize>,
) -> ToolOutput {
    let query = query.trim();
    if query.is_empty() {
        return ToolOutput::error("query parameter is required");
    }
    if query.len() > MAX_BM25_QUERY_BYTES {
        return ToolOutput::error(format!(
            "query exceeds the {MAX_BM25_QUERY_BYTES}-byte limit"
        ));
    }
    let limit = match limit {
        Some(0) => return ToolOutput::error("limit must be at least 1"),
        Some(value) if value > MAX_INTENT_RESULTS => {
            return ToolOutput::error(format!("limit must not exceed {MAX_INTENT_RESULTS}"));
        }
        Some(value) => value,
        None => DEFAULT_INTENT_MAX_RESULTS,
    };
    let context_lines = match context_lines {
        Some(value) if value > MAX_SNIPPET_CONTEXT_LINES => {
            return ToolOutput::error(format!(
                "context must not exceed {MAX_SNIPPET_CONTEXT_LINES}"
            ));
        }
        Some(value) => value,
        None => DEFAULT_SNIPPET_CONTEXT_LINES,
    };

    let (target, artifacts, scanned_truncated) = match load_target_artifacts(ctx, path) {
        Ok(loaded) => loaded,
        Err(error) => return ToolOutput::error(error),
    };
    if artifacts.is_empty() {
        let message = match target {
            ArtifactTarget::ByTool { tool } => {
                format!("No retained artifacts found for tool '{tool}'")
            }
            ArtifactTarget::All => "No retained tool-output artifacts in this session".to_string(),
            ArtifactTarget::Single { uri, .. } => {
                format!("{uri} is not retained in this session")
            }
        };
        return ToolOutput::success(message).with_metadata(serde_json::json!({
            "match_tier": IntentMatchTier::FallbackHeadTail.as_str(),
            "searched_artifacts": 0,
            "total_chunks": 0,
            "matches": 0,
            "shown_matches": 0,
            "source_anchors": [],
            "scanned_truncated": false,
        }));
    }

    let mut indexed_chunks: Vec<IndexedChunk> = Vec::new();
    let mut cache_hits = 0usize;
    let store = ctx.artifact_store.as_ref();
    for artifact in &artifacts {
        let chunks = if let Some(store) = store {
            let (cached_chunks, hit) = store.chunks_for_artifact(artifact);
            if hit {
                cache_hits += 1;
            }
            cached_chunks
        } else {
            std::sync::Arc::new(chunk_text_preserving_fences(&artifact.content))
        };
        for chunk in chunks.iter() {
            indexed_chunks.push(IndexedChunk {
                source_uri: Some(artifact.artifact_uri.clone()),
                heading: chunk.heading.clone(),
                start_line: chunk.start_line,
                end_line: chunk.end_line,
                text: chunk.text.clone(),
            });
        }
    }

    let total_chunks = indexed_chunks.len();
    let (tier, hits) = rank_indexed_chunks(&indexed_chunks, query, limit);
    if hits.is_empty() {
        return ToolOutput::success(format!(
            "No ranked matches for \"{query}\" in {path} (searched {} artifact(s), {} chunk(s))",
            artifacts.len(),
            total_chunks,
        ))
        .with_metadata(serde_json::json!({
            "match_tier": IntentMatchTier::FallbackHeadTail.as_str(),
            "searched_artifacts": artifacts.len(),
            "total_chunks": total_chunks,
            "matches": 0,
            "shown_matches": 0,
            "source_anchors": [],
            "scanned_truncated": scanned_truncated,
            "cache_hits": cache_hits,
        }));
    }

    let budget = MAX_GREP_OUTPUT_BYTES.min(ctx.result_budget_bytes());
    let mut output = format!(
        "[artifact bm25 ({}): {} hit(s) across {} artifact(s) ({} chunks)]\n",
        tier.as_str(),
        hits.len(),
        artifacts.len(),
        total_chunks,
    );
    let per_hit_budget = budget
        .saturating_sub(output.len())
        .checked_div(hits.len())
        .unwrap_or(0)
        .max(256);

    let mut shown = 0usize;
    let mut anchors: Vec<String> = Vec::new();
    for (rank, hit) in hits.iter().enumerate() {
        let Some(chunk) = indexed_chunks.get(hit.chunk_index) else {
            continue;
        };
        let remaining = budget.saturating_sub(output.len());
        if remaining < 64 {
            break;
        }
        let uri = chunk.source_uri.as_deref().unwrap_or(path);
        let heading_suffix = chunk
            .heading
            .as_deref()
            .map(|heading| format!(" | {heading}"))
            .unwrap_or_default();
        let entry_header = format!(
            "\n[#{rank_no} {uri} L{}-L{} score={:.2}{heading_suffix}]\n",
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
        let snippet = render_smart_snippet(chunk, query, context_lines, snippet_budget);
        if snippet.is_empty() {
            continue;
        }
        output.push_str(&entry_header);
        output.push_str(&snippet);
        if !anchors.iter().any(|existing| existing == uri) {
            anchors.push(uri.to_string());
        }
        shown += 1;
    }

    if output.len() > budget {
        output = truncate_utf8(&output, budget).to_string();
    }

    ToolOutput::success(output).with_metadata(serde_json::json!({
        "match_tier": tier.as_str(),
        "searched_artifacts": artifacts.len(),
        "total_chunks": total_chunks,
        "matches": hits.len(),
        "shown_matches": shown,
        "source_anchors": anchors,
        "scanned_truncated": scanned_truncated,
        "cache_hits": cache_hits,
    }))
}

#[cfg(test)]
#[path = "artifact_view_tests.rs"]
mod tests;
