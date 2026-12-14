use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use aster_effect::{
    coding_actor, ingest_coding, message_fact, ActorError, CodingServices, Compactor, Completion,
    CompletionMode, CompletionRequest, HarnessConfig, MemoryLog, ModelDecision, ToolCall,
    ToolRunner, ToolSpec,
};

struct RecordingModel {
    tool_counts: Mutex<Vec<usize>>,
    modes: Mutex<Vec<CompletionMode>>,
    messages: Mutex<Vec<Vec<String>>>,
    calls: AtomicUsize,
}

impl Completion for RecordingModel {
    fn complete(
        &self,
        request: CompletionRequest,
        cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        self.complete_with_mode(request, cancel, CompletionMode::Standard)
    }

    fn complete_with_mode(
        &self,
        request: CompletionRequest,
        _cancel: tokio_util::sync::CancellationToken,
        mode: CompletionMode,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.tool_counts.lock().unwrap().push(request.tools.len());
        self.modes.lock().unwrap().push(mode);
        self.messages.lock().unwrap().push(request.messages);
        Box::pin(async move {
            Ok(match mode {
                CompletionMode::Standard => ModelDecision::Text {
                    text: "done".into(),
                },
                CompletionMode::ToolBudgetExhausted => ModelDecision::Tool {
                    call: ToolCall {
                        id: "late-read".into(),
                        name: "read".into(),
                        args: serde_json::json!({}),
                        needs_confirmation: true,
                        text: None,
                        reasoning: None,
                    },
                    also: Vec::new(),
                },
            })
        })
    }
}

struct NoTools;

impl ToolRunner for NoTools {
    fn run(
        &self,
        _call: aster_effect::ToolCall,
        _cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<serde_json::Value, ActorError>> {
        Box::pin(async { Ok(serde_json::json!("unused")) })
    }
}

struct NoCompact;

impl Compactor for NoCompact {
    fn compact(
        &self,
        _messages: &[String],
    ) -> aster_effect::coding::BoxFuture<Result<String, ActorError>> {
        Box::pin(async { Ok("summary".into()) })
    }
}

#[tokio::test]
async fn tool_round_cap_distinguishes_presentation_from_execution_allowance() {
    for (allowance, mode, answer) in [
        (4, CompletionMode::Standard, "done"),
        (0, CompletionMode::ToolBudgetExhausted, "budget"),
    ] {
        let model = Arc::new(RecordingModel {
            tool_counts: Mutex::new(Vec::new()),
            modes: Mutex::new(Vec::new()),
            messages: Mutex::new(Vec::new()),
            calls: AtomicUsize::new(0),
        });
        let config = HarnessConfig::new(
            allowance,
            10_000,
            8,
            1,
            vec!["system".into()],
            vec![ToolSpec {
                name: "read".into(),
                description: "Read a file".into(),
            }],
        )
        .unwrap()
        .with_tool_round_cap(0);
        let actor = coding_actor(config);
        let services = Arc::new(CodingServices {
            completion: model.clone(),
            tools: Arc::new(NoTools),
            compactor: Arc::new(NoCompact),
        });
        let log = MemoryLog::new();
        let settled = ingest_coding(
            &actor,
            &log,
            services,
            "thread-1",
            message_fact("m1", "hello"),
            8,
        )
        .await
        .expect("ingest");
        assert_eq!(settled.view.assistant.as_deref(), Some(answer));
        assert_eq!(model.modes.lock().unwrap().as_slice(), &[mode]);
        assert!(settled.view.pending_confirmation.is_none());
        assert_eq!(
            settled
                .log
                .iter()
                .filter(|fact| fact.kind == "budget.denied")
                .count(),
            usize::from(allowance == 0)
        );
        assert!(!settled
            .log
            .iter()
            .any(|fact| fact.kind == "tool.prepared" || fact.kind == "tool.result"));
        assert_eq!(model.calls.load(Ordering::SeqCst), 1);
        assert_eq!(model.tool_counts.lock().unwrap().as_slice(), &[0]);
        let messages = model.messages.lock().unwrap().clone();
        assert_eq!(messages, vec![vec!["user\nhello".to_string()]]);
        assert!(messages
            .iter()
            .flatten()
            .all(|line| !line.contains("TOOL_BUDGET_FINALIZATION")));
    }
}
