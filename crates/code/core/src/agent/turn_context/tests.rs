use super::memory::{distinctive_usage_token, record_memory_usage};
use super::render_env_block;

#[path = "execution_target_tests.rs"]
mod execution_target;

#[test]
fn env_block_contains_grounding_facts() {
    let block = render_env_block(&crate::tools::ToolContext::new("/tmp/demo-ws".into()));
    assert!(block.starts_with("<env>"), "block: {block}");
    assert!(block.trim_end().ends_with("</env>"));
    assert!(block.contains("Working directory: /tmp/demo-ws"));
    assert!(block.contains("Host platform:"));
    assert!(block.contains(std::env::consts::OS));
    assert!(block.contains("Today's date:"));
}

#[test]
fn env_block_date_is_iso_yyyy_mm_dd() {
    let block = render_env_block(&crate::tools::ToolContext::new("/tmp".into()));
    let line = block
        .lines()
        .find(|l| l.starts_with("Today's date:"))
        .expect("date line present");
    let date = line.trim_start_matches("Today's date:").trim();
    assert_eq!(date.len(), 10, "date not YYYY-MM-DD: {date}");
    assert_eq!(date.matches('-').count(), 2, "date not YYYY-MM-DD: {date}");
    assert!(date.chars().all(|c| c.is_ascii_digit() || c == '-'));
}

#[test]
fn distinctive_usage_token_picks_the_longest_plain_word() {
    assert_eq!(
        distinctive_usage_token("Prefer the Zephyrquotient metric when ranking"),
        Some("zephyrquotient".to_string())
    );
    // Words with punctuation inside are not purely alphanumeric.
    assert_eq!(distinctive_usage_token("pin at 1.97.1 only"), None);
}

#[tokio::test]
async fn recalled_memory_usage_counts_a_distinctive_token_once() {
    let store = aster_durable_memory::InMemoryStore::new();
    let content = "Prefer the Zephyrquotient metric when ranking providers";
    let item = aster_durable_memory::MemoryItem::new(content);
    let id = item.id.clone();
    aster_durable_memory::MemoryStore::store(&store, item)
        .await
        .unwrap();
    let recalled = vec![(id.clone(), content.to_string(), 1.0)];

    record_memory_usage(
        &store as &dyn aster_durable_memory::MemoryStore,
        &recalled,
        "Ranking done with the zephyrquotient metric as asked.",
    )
    .await;
    let used = aster_durable_memory::MemoryStore::retrieve(&store, &id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        used.metadata.get("usage_count").map(String::as_str),
        Some("1")
    );

    // The same id repeated in one call counts once, and a final text without
    // the token adds nothing further.
    let repeated: Vec<(String, String, f32)> = recalled.clone();
    record_memory_usage(&store, &repeated, "No related vocabulary appeared here.").await;
    let still_once = aster_durable_memory::MemoryStore::retrieve(&store, &id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        still_once.metadata.get("usage_count").map(String::as_str),
        Some("1")
    );
}

#[tokio::test]
async fn recalled_memory_usage_skips_unmatched_and_unresolvable_ids() {
    let store = aster_durable_memory::InMemoryStore::new();

    // A token absent from the final text records nothing.
    let unmatched =
        aster_durable_memory::MemoryItem::new("Prefer the Zephyrquotient metric when ranking");
    let unmatched_id = unmatched.id.clone();
    aster_durable_memory::MemoryStore::store(&store, unmatched)
        .await
        .unwrap();
    record_memory_usage(
        &store as &dyn aster_durable_memory::MemoryStore,
        &[(
            unmatched_id.clone(),
            "Prefer the Zephyrquotient metric".to_string(),
            0.5,
        )],
        "An unrelated reply about toolchains.",
    )
    .await;
    let untouched = aster_durable_memory::MemoryStore::retrieve(&store, &unmatched_id)
        .await
        .unwrap()
        .unwrap();
    assert!(!untouched.metadata.contains_key("usage_count"));

    // Content without any qualifying word cannot produce a signal.
    record_memory_usage(
        &store,
        &[(unmatched_id, "ok done".to_string(), 0.5)],
        "ok done",
    )
    .await;

    // Durable node ids and ledger digests have no V1 store item; they are
    // skipped silently instead of failing the recorder.
    record_memory_usage(
        &store as &dyn aster_durable_memory::MemoryStore,
        &[(
            "durable-node-42".to_string(),
            "A durable node mentioning Zephyrquotient".to_string(),
            0.5,
        )],
        "The reply says zephyrquotient out loud.",
    )
    .await;
    assert_eq!(
        aster_durable_memory::MemoryStore::count(&store)
            .await
            .unwrap(),
        1
    );
}

/// A deterministic bucketing provider: any text naming the sentinel
/// animal embeds to axis A, everything else to axis B. Cosine similarity
/// is then 1.0 within a bucket and 0.0 across — a fully deterministic
/// semantic judge for pins.
struct BucketProvider;

#[async_trait::async_trait]
impl crate::embedding::EmbeddingProvider for BucketProvider {
    fn descriptor(&self) -> crate::embedding::EmbeddingProviderDescriptor {
        crate::embedding::EmbeddingProviderDescriptor {
            provider: "bucket".to_string(),
            model: "bucket-2d".to_string(),
            revision: None,
            dimension: 2,
            normalization: crate::embedding::EmbeddingNormalization::None,
        }
    }

    async fn embed(
        &self,
        request: crate::embedding::EmbeddingBatchRequest,
        _cancellation: tokio_util::sync::CancellationToken,
    ) -> Result<crate::embedding::EmbeddingBatchResponse, crate::embedding::EmbeddingProviderError>
    {
        let vectors = request
            .inputs()
            .iter()
            .map(|input| {
                let axis = if input.text().contains("quokka") {
                    0
                } else {
                    1
                };
                let values = if axis == 0 {
                    vec![1.0, 0.0]
                } else {
                    vec![0.0, 1.0]
                };
                crate::embedding::EmbeddingVector::new(input.id(), values)
            })
            .collect();
        Ok(crate::embedding::EmbeddingBatchResponse::new(
            self.descriptor(),
            vectors,
        ))
    }
}

#[tokio::test]
async fn semantic_usage_judge_counts_a_paraphrase_the_lexical_arm_missed() {
    let store = aster_durable_memory::InMemoryStore::new();
    // No word of eight-plus characters exists here, so the lexical arm
    // cannot decide; the reply paraphrases without reusing any long token.
    let content = "The quokka colony sleeps at noon";
    let item = aster_durable_memory::MemoryItem::new(content);
    let id = item.id.clone();
    aster_durable_memory::MemoryStore::store(&store, item)
        .await
        .unwrap();
    let judge = crate::memory::SemanticUsageJudge::new(
        std::sync::Arc::new(BucketProvider),
        crate::memory::SEMANTIC_USAGE_DEFAULT_THRESHOLD,
    )
    .unwrap();

    super::memory::record_memory_usage_with_semantics(
        &store as &dyn aster_durable_memory::MemoryStore,
        &[(id.clone(), content.to_string(), 1.0)],
        "The little quokka group rested through the midday heat.",
        Some(&judge),
    )
    .await;
    let used = aster_durable_memory::MemoryStore::retrieve(&store, &id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        used.metadata.get("usage_count").map(String::as_str),
        Some("1"),
        "a same-bucket paraphrase counts as use"
    );
}

#[tokio::test]
async fn semantic_usage_judge_skips_different_bucket_and_errors() {
    let store = aster_durable_memory::InMemoryStore::new();
    let off_topic = "toolchain pins rust at the workspace root";
    let item = aster_durable_memory::MemoryItem::new(off_topic);
    let off_id = item.id.clone();
    aster_durable_memory::MemoryStore::store(&store, item)
        .await
        .unwrap();
    let judge = crate::memory::SemanticUsageJudge::new(
        std::sync::Arc::new(BucketProvider),
        crate::memory::SEMANTIC_USAGE_DEFAULT_THRESHOLD,
    )
    .unwrap();

    super::memory::record_memory_usage_with_semantics(
        &store as &dyn aster_durable_memory::MemoryStore,
        &[(off_id.clone(), off_topic.to_string(), 0.5)],
        "The little quokka group rested through the midday heat.",
        Some(&judge),
    )
    .await;
    let untouched = aster_durable_memory::MemoryStore::retrieve(&store, &off_id)
        .await
        .unwrap()
        .unwrap();
    assert!(
        !untouched.metadata.contains_key("usage_count"),
        "a different-bucket memory is not used"
    );

    // A failing provider decides nothing: telemetry degrades to the
    // lexical arm, never to a wrong bump.
    struct FailingProvider;
    #[async_trait::async_trait]
    impl crate::embedding::EmbeddingProvider for FailingProvider {
        fn descriptor(&self) -> crate::embedding::EmbeddingProviderDescriptor {
            crate::embedding::EmbeddingProviderDescriptor {
                provider: "failing".to_string(),
                model: "failing".to_string(),
                revision: None,
                dimension: 2,
                normalization: crate::embedding::EmbeddingNormalization::None,
            }
        }
        async fn embed(
            &self,
            _request: crate::embedding::EmbeddingBatchRequest,
            _cancellation: tokio_util::sync::CancellationToken,
        ) -> Result<
            crate::embedding::EmbeddingBatchResponse,
            crate::embedding::EmbeddingProviderError,
        > {
            Err(crate::embedding::EmbeddingProviderError::Unavailable { retry_after: None })
        }
    }
    let failing = crate::memory::SemanticUsageJudge::new(
        std::sync::Arc::new(FailingProvider),
        crate::memory::SEMANTIC_USAGE_DEFAULT_THRESHOLD,
    )
    .unwrap();
    super::memory::record_memory_usage_with_semantics(
        &store as &dyn aster_durable_memory::MemoryStore,
        &[(off_id.clone(), off_topic.to_string(), 0.5)],
        "nothing matches lexically here",
        Some(&failing),
    )
    .await;
    let still = aster_durable_memory::MemoryStore::retrieve(&store, &off_id)
        .await
        .unwrap()
        .unwrap();
    assert!(
        !still.metadata.contains_key("usage_count"),
        "an embedding error must not bump usage"
    );
}

#[test]
fn semantic_usage_threshold_validates_fail_closed() {
    for bad in [f32::NAN, 1.5, -1.5] {
        assert!(
            crate::memory::SemanticUsageJudge::new(std::sync::Arc::new(BucketProvider), bad)
                .is_err(),
            "threshold {bad} must refuse construction"
        );
    }
}

#[tokio::test]
async fn prepare_turn_context_keeps_recalled_memories_out_of_system_for_kv_cache_stability() {
    struct StaticMemoryProvider;
    #[async_trait::async_trait]
    impl crate::context::ContextProvider for StaticMemoryProvider {
        fn name(&self) -> &str {
            "test-memory"
        }
        async fn query(
            &self,
            query: &crate::context::ContextQuery,
        ) -> anyhow::Result<crate::context::ContextResult> {
            let mut res = crate::context::ContextResult::new("test-memory");
            res.add_item(crate::context::ContextItem::new(
                format!("mem-{}", query.query),
                crate::context::ContextType::Memory,
                format!("Remembered fact for: {}", query.query),
            ));
            res.add_item(crate::context::ContextItem::new(
                "static-doc",
                crate::context::ContextType::Resource,
                "Static workspace guidance",
            ));
            Ok(res)
        }
    }

    struct DummyClient;
    #[async_trait::async_trait]
    impl crate::llm::LlmClient for DummyClient {
        async fn complete(
            &self,
            _messages: &[crate::llm::Message],
            _system: Option<&str>,
            _tools: &[crate::llm::ToolDefinition],
        ) -> anyhow::Result<crate::llm::LlmResponse> {
            anyhow::bail!("unused")
        }
        async fn complete_streaming(
            &self,
            _messages: &[crate::llm::Message],
            _system: Option<&str>,
            _tools: &[crate::llm::ToolDefinition],
            _cancel_token: tokio_util::sync::CancellationToken,
        ) -> anyhow::Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
            anyhow::bail!("unused")
        }
    }

    let tmp = tempfile::tempdir().unwrap();
    let engine = crate::agent::AgentLoop::new(
        std::sync::Arc::new(DummyClient),
        std::sync::Arc::new(crate::tools::ToolExecutor::new(
            tmp.path().display().to_string(),
        )),
        crate::tools::ToolContext::new(tmp.path().to_path_buf()),
        crate::agent::AgentConfig {
            context_providers: vec![std::sync::Arc::new(StaticMemoryProvider)],
            ..Default::default()
        },
    );

    let t1 = engine
        .prepare_turn_context("base system", "first question", 1, Some("s1"), &None)
        .await
        .unwrap();
    let t2 = engine
        .prepare_turn_context("base system", "second question", 3, Some("s1"), &None)
        .await
        .unwrap();

    assert_eq!(t1.augmented_system, t2.augmented_system);
    let sys = t1.augmented_system.unwrap();
    assert!(sys.contains("Static workspace guidance"));
    assert!(!sys.contains("type=\"Memory\""));
    assert!(t1
        .effective_prompt
        .contains("Remembered fact for: first question"));
    assert!(t1.effective_prompt.contains("first question"));
    assert!(t2
        .effective_prompt
        .contains("Remembered fact for: second question"));
    assert!(t2.effective_prompt.contains("second question"));
}

#[tokio::test]
async fn prepare_turn_context_runs_providers_and_memory_recall_concurrently() {
    use aster_durable_memory::{InMemoryStore, MemoryItem, MemoryStore, PrunePolicy};

    struct SlowProvider;
    #[async_trait::async_trait]
    impl crate::context::ContextProvider for SlowProvider {
        fn name(&self) -> &str {
            "slow-provider"
        }
        async fn query(
            &self,
            _query: &crate::context::ContextQuery,
        ) -> anyhow::Result<crate::context::ContextResult> {
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            let mut res = crate::context::ContextResult::new("slow-provider");
            res.add_item(crate::context::ContextItem::new(
                "doc-1",
                crate::context::ContextType::Resource,
                "Slow provider doc",
            ));
            Ok(res)
        }
    }

    struct SlowMemoryStore(InMemoryStore);
    #[async_trait::async_trait]
    impl MemoryStore for SlowMemoryStore {
        async fn store(&self, item: MemoryItem) -> anyhow::Result<()> {
            self.0.store(item).await
        }
        async fn retrieve(&self, id: &str) -> anyhow::Result<Option<MemoryItem>> {
            self.0.retrieve(id).await
        }
        async fn search(&self, query: &str, limit: usize) -> anyhow::Result<Vec<MemoryItem>> {
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            self.0.search(query, limit).await
        }
        async fn search_by_tags(
            &self,
            tags: &[String],
            limit: usize,
        ) -> anyhow::Result<Vec<MemoryItem>> {
            self.0.search_by_tags(tags, limit).await
        }
        async fn get_recent(&self, limit: usize) -> anyhow::Result<Vec<MemoryItem>> {
            self.0.get_recent(limit).await
        }
        async fn get_important(
            &self,
            threshold: f32,
            limit: usize,
        ) -> anyhow::Result<Vec<MemoryItem>> {
            self.0.get_important(threshold, limit).await
        }
        async fn delete(&self, id: &str) -> anyhow::Result<()> {
            self.0.delete(id).await
        }
        async fn clear(&self) -> anyhow::Result<()> {
            self.0.clear().await
        }
        async fn count(&self) -> anyhow::Result<usize> {
            self.0.count().await
        }
        async fn prune(&self, policy: &PrunePolicy) -> anyhow::Result<usize> {
            self.0.prune(policy).await
        }
    }

    struct DummyClient;
    #[async_trait::async_trait]
    impl crate::llm::LlmClient for DummyClient {
        async fn complete(
            &self,
            _messages: &[crate::llm::Message],
            _system: Option<&str>,
            _tools: &[crate::llm::ToolDefinition],
        ) -> anyhow::Result<crate::llm::LlmResponse> {
            anyhow::bail!("unused")
        }
        async fn complete_streaming(
            &self,
            _messages: &[crate::llm::Message],
            _system: Option<&str>,
            _tools: &[crate::llm::ToolDefinition],
            _cancel_token: tokio_util::sync::CancellationToken,
        ) -> anyhow::Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
            anyhow::bail!("unused")
        }
    }

    let store = std::sync::Arc::new(SlowMemoryStore(InMemoryStore::new()));
    store
        .store(MemoryItem::new("concurrent memory rule"))
        .await
        .unwrap();

    let tmp = tempfile::tempdir().unwrap();
    let engine = crate::agent::AgentLoop::new(
        std::sync::Arc::new(DummyClient),
        std::sync::Arc::new(crate::tools::ToolExecutor::new(
            tmp.path().display().to_string(),
        )),
        crate::tools::ToolContext::new(tmp.path().to_path_buf()),
        crate::agent::AgentConfig {
            context_providers: vec![std::sync::Arc::new(SlowProvider)],
            memory: Some(std::sync::Arc::new(crate::memory::AgentMemory::new(store))),
            ..Default::default()
        },
    );

    let start = std::time::Instant::now();
    let turn = engine
        .prepare_turn_context(
            "base system",
            "concurrent memory rule",
            1,
            Some("s-concurrent"),
            &None,
        )
        .await
        .unwrap();
    let elapsed = start.elapsed();

    assert!(
        elapsed < std::time::Duration::from_millis(350),
        "expected context provider + memory recall to overlap (< 350ms), took {elapsed:?}"
    );
    assert!(turn
        .augmented_system
        .as_deref()
        .is_some_and(|s| s.contains("Slow provider doc")));
    assert!(turn.effective_prompt.contains("concurrent memory rule"));
}
