use super::*;
use crate::tools::artifact_view::{parse_artifact_target, ArtifactTarget};
use crate::tools::{ToolExecutor, MAX_OUTPUT_SIZE};

#[test]
fn intent_match_tier_closed_set_round_trips_and_rejects_unknown() {
    for tier in [
        IntentMatchTier::PassThrough,
        IntentMatchTier::Bm25,
        IntentMatchTier::Trigram,
        IntentMatchTier::Fuzzy,
        IntentMatchTier::FallbackHeadTail,
    ] {
        assert_eq!(IntentMatchTier::parse(tier.as_str()).unwrap(), tier);
    }
    let err = IntentMatchTier::parse("semantic").unwrap_err();
    assert!(err.contains("pass_through"), "{err}");
    assert!(err.contains("fallback_head_tail"), "{err}");
}

#[test]
fn validate_intent_accepts_optional_and_refuses_invalid_inputs() {
    assert_eq!(validate_intent(&serde_json::json!({})).unwrap(), None);
    assert_eq!(
        validate_intent(&serde_json::json!({"intent": null})).unwrap(),
        None
    );
    assert_eq!(
        validate_intent(&serde_json::json!({"intent": "  linker error  "})).unwrap(),
        Some("linker error".to_string())
    );
    assert!(validate_intent(&serde_json::json!({"intent": 42})).is_err());
    assert!(validate_intent(&serde_json::json!({"intent": "   "})).is_err());
    let oversized = "a".repeat(MAX_INTENT_BYTES + 1);
    assert!(validate_intent(&serde_json::json!({"intent": oversized})).is_err());
}

#[test]
fn chunker_splits_on_markdown_headings_and_keeps_code_fences_intact() {
    let doc = "\
# Intro
Some overview text.

## Configuration
```rust
# not a heading inside code fence
fn configure_rate_limit() {
    let limit = 42;
}
```
After fence text.

## Troubleshooting
Error E0425: cannot find value `missing_symbol`.
";
    let chunks = chunk_text_preserving_fences(doc);
    assert_eq!(chunks.len(), 3, "chunks: {chunks:#?}");
    assert_eq!(chunks[0].heading.as_deref(), Some("Intro"));
    assert_eq!(chunks[1].heading.as_deref(), Some("Configuration"));
    assert!(
        chunks[1].text.contains("# not a heading inside code fence")
            && chunks[1].text.contains("fn configure_rate_limit()"),
        "fenced code block must stay atomic: {}",
        chunks[1].text
    );
    assert_eq!(chunks[2].heading.as_deref(), Some("Troubleshooting"));
    assert!(chunks[2].text.contains("E0425"));
}

#[test]
fn cascade_hits_bm25_trigram_fuzzy_and_fallback_tiers() {
    let mut padding = String::new();
    for i in 0..220 {
        padding.push_str(&format!(
            "line {i:04}: routine build step ok padding-padding-padding\n"
        ));
    }
    let body = format!(
        "{padding}\n## Network Rate Limits\nuseEffectHook handles exponentialBackoffRetry for 429 responses.\n\n## Chinese Docs\n用户认证失败时请检查会话令牌。\n{padding}"
    );
    let uri = format!("aster://tool-output/bash/{}", "a".repeat(64));

    // Tier 1: BM25 (camelCase + CJK)
    let bm25 = filter_output_by_intent(&body, "exponential backoff retry", 4_096, Some(&uri));
    assert_eq!(bm25.tier, IntentMatchTier::Bm25);
    assert!(bm25.was_filtered);
    assert!(bm25.content.contains("exponentialBackoffRetry"));
    assert!(bm25.content.contains(&uri));
    assert!(bm25.content.len() <= 4_096);

    let cjk = filter_output_by_intent(&body, "用户认证 会话令牌", 4_096, Some(&uri));
    assert_eq!(cjk.tier, IntentMatchTier::Bm25);
    assert!(cjk.content.contains("用户认证失败"));

    // Tier 2: Trigram substring (mid-word slice with zero whole-token overlap)
    let trigram = filter_output_by_intent(&body, "ffectHoo", 4_096, Some(&uri));
    assert_eq!(trigram.tier, IntentMatchTier::Trigram);
    assert!(trigram.content.contains("useEffectHook"));
    assert!(trigram.content.len() <= 4_096);

    // Tier 3: Fuzzy typo tolerance (single transposition with zero trigram overlap)
    let fuzzy_body = format!("{padding}\n## Diagnostic\nqxmkpz_custom_marker\n{padding}");
    let fuzzy = filter_output_by_intent(&fuzzy_body, "qxkmpz", 4_096, Some(&uri));
    assert_eq!(fuzzy.tier, IntentMatchTier::Fuzzy);
    assert!(fuzzy.content.contains("qxmkpz_custom_marker"));

    // Tier 4: Fallback head/tail when nothing matches
    let fallback = filter_output_by_intent(&body, "zzzz_nonexistent_qqqq", 2_048, Some(&uri));
    assert_eq!(fallback.tier, IntentMatchTier::FallbackHeadTail);
    assert!(fallback.was_filtered);
    assert_eq!(fallback.matched_chunks, 0);
    assert!(fallback.content.contains("fallback_head_tail"));
    assert!(fallback.content.contains(&uri));
    assert!(fallback.content.len() <= 2_048);
}

#[test]
fn pass_through_keeps_small_output_unmodified() {
    let small = "ok: 3 tests passed\n";
    let outcome = filter_output_by_intent(small, "tests passed", 16_384, None);
    assert_eq!(outcome.tier, IntentMatchTier::PassThrough);
    assert!(!outcome.was_filtered);
    assert_eq!(outcome.content, small);
}

#[test]
fn strict_budget_holds_with_multibyte_utf8_and_cjk_emoji() {
    let mut body = String::new();
    for i in 0..300 {
        body.push_str(&format!(
            "记录 {i:03} 🚀 关键诊断信息 authentication_failure_code_{i} 详情说明🙂\n"
        ));
    }
    let uri = format!("aster://tool-output/web_fetch/{}", "b".repeat(64));
    for budget in [512usize, 1_024, 2_048, 4_096] {
        let outcome =
            filter_output_by_intent(&body, "authentication_failure_code_150", budget, Some(&uri));
        assert!(
            outcome.content.len() <= budget,
            "budget={budget}, got {}",
            outcome.content.len()
        );
        assert_eq!(outcome.filtered_bytes, outcome.content.len());
    }
}

#[test]
fn artifact_target_grammar_classifies_scopes_and_preserves_issue388() {
    assert_eq!(
        parse_artifact_target("aster://tool-output").unwrap(),
        ArtifactTarget::All
    );
    assert_eq!(
        parse_artifact_target("aster://tool-output/").unwrap(),
        ArtifactTarget::All
    );
    assert_eq!(
        parse_artifact_target("aster://tool-output/bash").unwrap(),
        ArtifactTarget::ByTool { tool: "bash" }
    );
    let valid_uri = format!("aster://tool-output/web_fetch/{}", "f".repeat(64));
    assert_eq!(
        parse_artifact_target(&valid_uri).unwrap(),
        ArtifactTarget::Single {
            uri: &valid_uri,
            tool: "web_fetch",
            digest: &"f".repeat(64),
        }
    );
    // Issue #388: short or non-hex digest after second slash must fail closed with SHA-256 hint.
    let short_err =
        parse_artifact_target(&format!("aster://tool-output/web_fetch/{}", "f".repeat(60)))
            .unwrap_err();
    assert!(
        short_err.contains("SHA-256") && short_err.contains("60"),
        "{short_err}"
    );
    assert!(parse_artifact_target("aster://tool-output/bash/").is_err());
    assert!(parse_artifact_target("aster://tool-output/bad tool").is_err());
}

#[tokio::test]
async fn search_bm25_queries_single_tool_scoped_and_all_session_artifacts() {
    let workspace = tempfile::tempdir().unwrap();
    let executor = ToolExecutor::new(workspace.path().display().to_string());
    let store = executor.artifact_store();
    let registry = executor.registry();

    let retain = |tool: &str, text: &str| -> String {
        let meta = crate::tools::tool_output_artifact(tool, text, 0);
        store
            .put_content_addressed(crate::tools::ToolArtifact {
                artifact_id: meta.artifact_id,
                artifact_uri: meta.artifact_uri.clone(),
                tool_name: tool.to_string(),
                content: text.to_string(),
                original_bytes: text.len(),
                shown_bytes: 0,
            })
            .unwrap();
        meta.artifact_uri
    };

    let bash_uri = retain(
        "bash",
        &format!(
            "{}\nerror[E0382]: borrow of moved value `session_token` in crates/auth/src/lib.rs\n",
            "compiling crate padding line\n".repeat(300)
        ),
    );
    let web_uri = retain(
        "web_fetch",
        &format!(
            "# API Guide\n{}\n## OAuth Rate Limits\nRetry-After header specifies backoff seconds.\n",
            "intro paragraph padding text\n".repeat(300)
        ),
    );

    // 1. Single-artifact BM25
    let single = registry
        .execute(
            "search",
            &serde_json::json!({
                "mode": "bm25",
                "query": "borrow moved session_token",
                "path": bash_uri
            }),
        )
        .await
        .unwrap();
    assert_eq!(single.exit_code, 0, "{}", single.output);
    assert!(single.output.contains("E0382"), "{}", single.output);
    assert!(single.output.contains("session_token"), "{}", single.output);

    // 2. Session-wide BM25 across all retained artifacts
    let all = registry
        .execute(
            "search",
            &serde_json::json!({
                "mode": "bm25",
                "query": "Retry-After backoff OAuth",
                "path": "aster://tool-output"
            }),
        )
        .await
        .unwrap();
    assert_eq!(all.exit_code, 0, "{}", all.output);
    assert!(all.output.contains(&web_uri), "{}", all.output);
    assert!(all.output.contains("Retry-After"), "{}", all.output);

    // 3. Tool-scoped BM25 (`aster://tool-output/bash` must NOT return web_fetch hits)
    let scoped = registry
        .execute(
            "search",
            &serde_json::json!({
                "mode": "bm25",
                "query": "Retry-After backoff OAuth",
                "path": "aster://tool-output/bash"
            }),
        )
        .await
        .unwrap();
    assert_eq!(scoped.exit_code, 0, "{}", scoped.output);
    assert!(!scoped.output.contains(&web_uri), "{}", scoped.output);

    // 4. `read` refuses multi-artifact scope fail-closed
    let read_all = registry
        .execute(
            "read",
            &serde_json::json!({"file_path": "aster://tool-output"}),
        )
        .await
        .unwrap();
    assert_ne!(read_all.exit_code, 0);
    assert!(read_all.output.contains("multi-artifact scope"));

    // 5. Unsupported modes (`glob`, `semantic`, `hybrid`) remain refused fail-closed
    for bad_mode in ["glob", "semantic", "hybrid"] {
        let res = registry
            .execute(
                "search",
                &serde_json::json!({"mode": bad_mode, "query": "token", "path": "aster://tool-output"}),
            )
            .await
            .unwrap();
        assert_ne!(res.exit_code, 0, "mode={bad_mode} should fail");
    }

    // 6. Ensure giant artifact stays bounded under MAX_OUTPUT_SIZE
    let giant = format!(
        "{}\nNEEDLE_TOKEN_OMEGA\n",
        "noise padding line\n".repeat(MAX_OUTPUT_SIZE / 10)
    );
    let giant_uri = retain("bash", &giant);
    let hit = registry
        .execute(
            "search",
            &serde_json::json!({"mode": "bm25", "query": "NEEDLE_TOKEN_OMEGA", "path": giant_uri}),
        )
        .await
        .unwrap();
    assert_eq!(hit.exit_code, 0, "{}", hit.output);
    assert!(hit.output.contains("NEEDLE_TOKEN_OMEGA"), "{}", hit.output);
}

#[test]
fn zero_token_punctuation_chunks_never_shift_bm25_chunk_indices() {
    let body = format!(
        "{}\n\n---\n***\n\n## Real Target\nexact_needle_after_blank_and_punctuation\n{}",
        "filler line padding\n".repeat(120),
        "trailing filler line\n".repeat(120),
    );
    let uri = format!("aster://tool-output/bash/{}", "9".repeat(64));
    let out = filter_output_by_intent(
        &body,
        "exact_needle_after_blank_and_punctuation",
        1_024,
        Some(&uri),
    );
    assert_eq!(out.tier, IntentMatchTier::Bm25);
    assert!(
        out.content
            .contains("exact_needle_after_blank_and_punctuation"),
        "expected exact target chunk despite preceding zero-token chunks: {}",
        out.content
    );
}
