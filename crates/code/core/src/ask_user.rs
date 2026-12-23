//! Structured question that parks a run without a write, a permission grant,
//! or a host steer.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

pub const USER_QUESTION_SCHEMA: &str = "aster.code.user-question.v1";
pub const USER_ANSWER_SCHEMA: &str = "aster.code.user-answer.v1";
pub const USER_FORM_ERROR_SCHEMA: &str = "aster.code.user-form-error.v1";
pub const CAP_EXCEEDED_GUIDANCE: &str = "ask_user question cap exceeded: this run has reached its limit of interactive questions. Do not call ask_user or ask_user_form again in this turn; proceed with reasonable assumptions and complete the user's request.";
const MAX_QUESTIONS_PER_RUN: u32 = 3;
pub(crate) const MAX_OPTIONS: usize = 8;

/// The immediate question route bypasses the tool registry's schema validator.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct QuestionArgs {
    pub question: String,
    #[serde(default)]
    pub options: Vec<String>,
    #[serde(default)]
    pub allow_free_text: bool,
}

impl QuestionArgs {
    pub fn parse(args: &Value) -> Result<Self, &'static str> {
        if !args.is_object() {
            return Err("ask_user arguments must be an object");
        }
        if args
            .get("options")
            .and_then(Value::as_array)
            .is_some_and(|items| items.len() > MAX_OPTIONS)
        {
            return Err("too many options");
        }
        let parsed = Self::deserialize(args).map_err(|_| "invalid ask_user arguments")?;
        if parsed.question.trim().is_empty() {
            return Err("question is required");
        }
        Ok(parsed)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserQuestionV1 {
    pub schema: String,
    pub question_id: String,
    pub question: String,
    pub options: Vec<String>,
    pub allow_free_text: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AskUserResume {
    Answered { text: String },
    Unanswered,
}

fn counts() -> &'static Mutex<HashMap<String, u32>> {
    static COUNTS: OnceLock<Mutex<HashMap<String, u32>>> = OnceLock::new();
    COUNTS.get_or_init(|| Mutex::new(HashMap::new()))
}

#[derive(Debug)]
pub enum AskUserError {
    CapExceeded,
    Invalid(&'static str),
    /// A pending elicitation with this id already owns the host channel.
    ElicitationBusy,
}

/// Admit one question for `run_id` before a question fact is appended.
///
/// The fourth question in a run is rejected here. An answer is a
/// `question.answered` fact, not an in-process wait.
pub fn begin(
    run_id: &str,
    question_id: &str,
    question: &str,
    options: &[String],
    allow_free_text: bool,
) -> Result<UserQuestionV1, AskUserError> {
    begin_on_channel(
        run_id,
        question_id,
        question,
        options,
        allow_free_text,
        crate::elicitation::ElicitationChannel::AskUser,
    )
}

fn lock_counts() -> std::sync::MutexGuard<'static, HashMap<String, u32>> {
    counts()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Reserve one question slot for `run_id` without registering a pending
/// elicitation entry. Used by `CappedCompletion` to enforce the per-run cap on
/// model-emitted `Question` decisions without leaking `Pending` table rows.
pub fn consume_budget_slot(run_id: &str) -> Result<u32, AskUserError> {
    let mut slots = lock_counts();
    let count = slots.entry(run_id.to_string()).or_insert(0);
    if *count >= MAX_QUESTIONS_PER_RUN {
        return Err(AskUserError::CapExceeded);
    }
    *count += 1;
    Ok(*count)
}

/// Whether `run_id` has already consumed its per-run interactive question budget.
pub fn budget_exhausted(run_id: &str) -> bool {
    lock_counts()
        .get(run_id)
        .is_some_and(|count| *count >= MAX_QUESTIONS_PER_RUN)
}

/// Return one previously reserved question slot if question setup fails before
/// parking on the host surface.
pub(crate) fn rollback_budget_slot(run_id: &str) {
    let mut slots = lock_counts();
    if let Some(count) = slots.get_mut(run_id) {
        *count = count.saturating_sub(1);
        if *count == 0 {
            slots.remove(run_id);
        }
    }
}

/// Same as [`begin`], tagging the elicitation ledger with an explicit channel
/// (AskUser vs Form) so concurrent host surfaces do not cross-label.
pub fn begin_on_channel(
    run_id: &str,
    question_id: &str,
    question: &str,
    options: &[String],
    allow_free_text: bool,
    channel: crate::elicitation::ElicitationChannel,
) -> Result<UserQuestionV1, AskUserError> {
    if question.trim().is_empty() {
        return Err(AskUserError::Invalid("question is required"));
    }
    if options.len() > MAX_OPTIONS {
        return Err(AskUserError::Invalid("too many options"));
    }
    let sequence = consume_budget_slot(run_id)?;
    let question = UserQuestionV1 {
        schema: USER_QUESTION_SCHEMA.to_string(),
        question_id: format!("{question_id}-{sequence}"),
        question: question.to_string(),
        options: options.to_vec(),
        allow_free_text,
    };
    if let Err(error) = crate::elicitation::begin(&question.question_id, channel) {
        rollback_budget_slot(run_id);
        match error {
            crate::elicitation::ElicitationError::DuplicateId => {
                return Err(AskUserError::ElicitationBusy);
            }
            crate::elicitation::ElicitationError::NotFound
            | crate::elicitation::ElicitationError::AlreadyTerminal => {
                return Err(AskUserError::Invalid("elicitation ledger refused begin"));
            }
        }
    }
    Ok(question)
}

/// Release the per-run question budget entry once a run terminates so
/// completed runs do not accumulate in process memory.
pub fn release_run(run_id: &str) {
    lock_counts().remove(run_id);
}

fn pending_answers() -> &'static Mutex<HashMap<String, String>> {
    static ANSWERS: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    ANSWERS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn answer_notify() -> &'static tokio::sync::Notify {
    static NOTIFY: OnceLock<tokio::sync::Notify> = OnceLock::new();
    NOTIFY.get_or_init(tokio::sync::Notify::new)
}

/// Record a host answer for a later `question.answered` fact.
///
/// Returns false. The call does not settle the run; the fact log does.
pub fn answer(question_id: &str, text: &str) -> bool {
    if question_id.trim().is_empty() || text.trim().is_empty() {
        return false;
    }
    // Reject late answers for already-cancelled or already-resolved questions
    // so they cannot sit in `ANSWERS` and poison a future run reusing an id.
    if matches!(
        crate::elicitation::resolve(question_id, text),
        Err(crate::elicitation::ElicitationError::AlreadyTerminal)
    ) {
        return false;
    }
    pending_answers()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .insert(question_id.to_string(), text.to_string());
    answer_notify().notify_waiters();
    false
}

/// Hard ceiling for interactive question/form waits so abandoned elicitations
/// cannot hold session leases indefinitely.
pub(crate) const DEFAULT_INTERACTIVE_WAIT_TIMEOUT: std::time::Duration =
    std::time::Duration::from_secs(30 * 60);

/// Sentinel `timeout_ms` value (`u64::MAX`) indicating an explicitly disabled
/// interactive wait timeout ("never expire", matching `ASTER_PERMISSION_ASK_TIMEOUT_SECS=0`).
pub const NO_INTERACTIVE_WAIT_TIMEOUT_MS: u64 = u64::MAX;

/// Resolve the core-side wait ceiling from a confirmation policy's `timeout_ms`.
///
/// - [`NO_INTERACTIVE_WAIT_TIMEOUT_MS`] disables the ceiling (`None`) so the wait
///   stays open until answered or cancelled.
/// - Any finite value keeps at least [`DEFAULT_INTERACTIVE_WAIT_TIMEOUT`] as the
///   inner safety floor (so short legacy policy defaults never prematurely
///   auto-approve or auto-reject in flight) while honoring explicit longer
///   deadlines (1h, 4h, 8h, custom >30m).
pub(crate) fn interactive_wait_ceiling(timeout_ms: u64) -> Option<std::time::Duration> {
    if timeout_ms == NO_INTERACTIVE_WAIT_TIMEOUT_MS {
        None
    } else {
        Some(std::time::Duration::from_millis(timeout_ms).max(DEFAULT_INTERACTIVE_WAIT_TIMEOUT))
    }
}

/// Wait until [`answer`] stores text for `question_id`, the question is
/// cancelled, the run is cancelled, or the default safety timeout expires.
pub async fn wait_for_answer(
    question_id: &str,
    cancel: &tokio_util::sync::CancellationToken,
) -> Option<String> {
    wait_for_answer_with_timeout(question_id, cancel, Some(DEFAULT_INTERACTIVE_WAIT_TIMEOUT)).await
}

/// Wait until [`answer`] stores text for `question_id`, the question is
/// cancelled, the run is cancelled, or `timeout` (when `Some`) expires.
///
/// Passing `None` disables the wait timeout so the elicitation remains parked
/// until answered or cancelled.
pub async fn wait_for_answer_with_timeout(
    question_id: &str,
    cancel: &tokio_util::sync::CancellationToken,
    timeout: Option<std::time::Duration>,
) -> Option<String> {
    // Use `checked_add` so huge finite durations degrade to unbounded instead of panicking.
    let deadline = timeout.and_then(|dur| tokio::time::Instant::now().checked_add(dur));
    loop {
        let notified = answer_notify().notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if let Some(text) = pending_answers()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(question_id)
        {
            return Some(text);
        }
        if matches!(
            crate::elicitation::get(question_id),
            Some(record) if record.phase == crate::elicitation::ElicitationPhase::Cancelled
        ) {
            return None;
        }
        if cancel.is_cancelled() {
            let _ = crate::elicitation::cancel(question_id);
            return None;
        }
        if let Some(deadline) = deadline {
            tokio::select! {
                biased;
                _ = cancel.cancelled() => {
                    let _ = crate::elicitation::cancel(question_id);
                    return None;
                }
                _ = tokio::time::sleep_until(deadline) => {
                    let _ = crate::elicitation::cancel(question_id);
                    return None;
                }
                _ = &mut notified => {}
            }
        } else {
            tokio::select! {
                biased;
                _ = cancel.cancelled() => {
                    let _ = crate::elicitation::cancel(question_id);
                    return None;
                }
                _ = &mut notified => {}
            }
        }
    }
}

/// Wait for an interactive question/form answer honoring the session's
/// confirmation policy wait ceiling when one is attached.
pub(crate) async fn wait_for_answer_for_policy(
    question_id: &str,
    cancel: &tokio_util::sync::CancellationToken,
    confirmation: Option<&std::sync::Arc<dyn crate::hitl::ConfirmationProvider>>,
) -> Option<String> {
    let ceiling = match confirmation {
        Some(provider) => interactive_wait_ceiling(provider.policy().await.default_timeout_ms),
        None => Some(DEFAULT_INTERACTIVE_WAIT_TIMEOUT),
    };
    wait_for_answer_with_timeout(question_id, cancel, ceiling).await
}

/// Mark the elicitation cancelled and wake any active [`wait_for_answer`] waiter.
pub fn cancel(question_id: &str) -> bool {
    let _ = crate::elicitation::cancel(question_id);
    answer_notify().notify_waiters();
    false
}

pub fn resume_message(question_id: &str, resume: &AskUserResume) -> String {
    let value = match resume {
        AskUserResume::Answered { text } => serde_json::json!({
            "schema": USER_ANSWER_SCHEMA,
            "question_id": question_id,
            "status": "answered",
            "answer": text,
            "permission_grant": false,
        }),
        AskUserResume::Unanswered => serde_json::json!({
            "schema": USER_ANSWER_SCHEMA,
            "question_id": question_id,
            "status": "unanswered",
            "permission_grant": false,
        }),
    };
    value.to_string()
}

pub fn is_permission_grant(metadata: &Value) -> bool {
    metadata
        .get("permission_grant")
        .and_then(Value::as_bool)
        .unwrap_or(false)
        || metadata
            .get("approved")
            .and_then(Value::as_bool)
            .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn begin_keeps_allow_free_text_and_does_not_answer_in_process() {
        let question = begin("run-1", "q-1", "Which file?", &["a.rs".into()], true).unwrap();
        assert_eq!(question.schema, USER_QUESTION_SCHEMA);
        assert!(question.allow_free_text);
        assert_eq!(question.options, vec!["a.rs".to_string()]);
        assert!(!answer(&question.question_id, "a.rs"));
        assert!(!cancel(&question.question_id));
        let message = resume_message(
            &question.question_id,
            &AskUserResume::Answered {
                text: "a.rs".into(),
            },
        );
        let value: Value = serde_json::from_str(&message).unwrap();
        assert_eq!(value["status"], "answered");
        assert!(!is_permission_grant(&value));
    }

    #[test]
    fn question_cap_rejects_a_fourth_question() {
        for index in 0..MAX_QUESTIONS_PER_RUN {
            begin("run-cap", &format!("q-{index}"), "again?", &[], false).unwrap();
        }
        assert!(matches!(
            begin("run-cap", "q-over", "again?", &[], false),
            Err(AskUserError::CapExceeded)
        ));
    }

    #[test]
    fn begin_rejects_empty_question_and_option_overflow() {
        assert!(matches!(
            begin("run-invalid", "q-empty", "   ", &[], false),
            Err(AskUserError::Invalid(_))
        ));
        let options: Vec<String> = (0..=MAX_OPTIONS)
            .map(|index| format!("opt-{index}"))
            .collect();
        assert!(matches!(
            begin("run-invalid", "q-options", "pick one?", &options, false),
            Err(AskUserError::Invalid(_))
        ));
    }

    #[test]
    fn begin_fails_closed_when_elicitation_id_already_pending() {
        // First ask on this run would mint `q-busy-1`. Occupy that ledger id first.
        crate::elicitation::begin("q-busy-1", crate::elicitation::ElicitationChannel::AskUser)
            .expect("seed pending");
        assert!(matches!(
            begin("run-busy", "q-busy", "already open?", &[], false),
            Err(AskUserError::ElicitationBusy)
        ));
        // Cap slot must be released so a later ask can proceed after cancel.
        crate::elicitation::cancel("q-busy-1").expect("clear seed");
        begin("run-busy", "q-busy", "now free?", &[], false).expect("retry after cancel");
    }

    #[tokio::test]
    async fn wait_for_answer_reads_the_stored_host_text() {
        let cancel = tokio_util::sync::CancellationToken::new();
        let question_id = format!("wait-{}", std::process::id());
        let cancel_for_answer = cancel.clone();
        let id = question_id.clone();
        tokio::spawn(async move {
            let _ = cancel_for_answer;
            assert!(!answer(&id, "host-token"));
        });
        let text = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            wait_for_answer(&question_id, &cancel),
        )
        .await
        .expect("host answer")
        .expect("stored answer");
        assert_eq!(text, "host-token");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn wait_for_answer_never_misses_concurrent_answers() {
        for iter in 0..100 {
            let cancel = tokio_util::sync::CancellationToken::new();
            let question_id = format!("wait-race-{}-{iter}", std::process::id());
            let id = question_id.clone();
            let poster = tokio::spawn(async move {
                assert!(!answer(&id, "ok"));
            });
            let text = tokio::time::timeout(
                std::time::Duration::from_secs(2),
                wait_for_answer(&question_id, &cancel),
            )
            .await
            .expect("wait_for_answer must not miss concurrent notify_waiters")
            .expect("stored answer");
            poster.await.unwrap();
            assert_eq!(text, "ok");
        }
    }

    #[test]
    fn answer_and_cancel_return_false_for_unknown_question_ids() {
        assert!(!answer("missing-question", "nope"));
        assert!(!cancel("missing-question"));
    }

    #[test]
    fn is_permission_grant_honors_legacy_approved_field() {
        let metadata = serde_json::json!({"approved": true});
        assert!(is_permission_grant(&metadata));
        assert!(!is_permission_grant(
            &serde_json::json!({"permission_grant": false})
        ));
    }

    #[tokio::test]
    async fn cancel_wakes_active_wait_for_answer_immediately() {
        let cancel_token = tokio_util::sync::CancellationToken::new();
        let question_id = format!("cancel-wake-{}", std::process::id());
        crate::elicitation::begin(
            &question_id,
            crate::elicitation::ElicitationChannel::AskUser,
        )
        .unwrap();
        let id = question_id.clone();
        let waiter = tokio::spawn(async move { wait_for_answer(&id, &cancel_token).await });
        tokio::task::yield_now().await;
        assert!(!cancel(&question_id));
        let answer = tokio::time::timeout(std::time::Duration::from_secs(2), waiter)
            .await
            .expect("cancel must wake wait_for_answer without deadlocking")
            .unwrap();
        assert!(answer.is_none());
    }

    #[test]
    fn interactive_wait_ceiling_preserves_floor_extends_long_and_disables_on_sentinel() {
        assert_eq!(
            interactive_wait_ceiling(5),
            Some(DEFAULT_INTERACTIVE_WAIT_TIMEOUT)
        );
        assert_eq!(
            interactive_wait_ceiling(1_800_000),
            Some(std::time::Duration::from_secs(1800))
        );
        assert_eq!(
            interactive_wait_ceiling(14_400_000),
            Some(std::time::Duration::from_secs(14_400))
        );
        assert_eq!(
            interactive_wait_ceiling(NO_INTERACTIVE_WAIT_TIMEOUT_MS),
            None
        );
    }

    #[tokio::test(start_paused = true)]
    async fn wait_for_answer_with_timeout_honors_extended_and_never_expiring_budgets() {
        let cancel = tokio_util::sync::CancellationToken::new();
        let extended_id = format!("wait-4h-{}", std::process::id());
        crate::elicitation::begin(
            &extended_id,
            crate::elicitation::ElicitationChannel::AskUser,
        )
        .unwrap();
        let id_clone = extended_id.clone();
        let poster = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_secs(31 * 60)).await;
            let _ = answer(&id_clone, "answered-at-31m");
        });
        let got = wait_for_answer_with_timeout(
            &extended_id,
            &cancel,
            Some(std::time::Duration::from_secs(4 * 3600)),
        )
        .await;
        poster.await.unwrap();
        assert_eq!(got.as_deref(), Some("answered-at-31m"));

        let never_id = format!("wait-never-{}", std::process::id());
        crate::elicitation::begin(&never_id, crate::elicitation::ElicitationChannel::AskUser)
            .unwrap();
        let never_clone = never_id.clone();
        let late_poster = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_secs(24 * 3600)).await;
            let _ = answer(&never_clone, "answered-after-24h");
        });
        let got_never = wait_for_answer_with_timeout(&never_id, &cancel, None).await;
        late_poster.await.unwrap();
        assert_eq!(got_never.as_deref(), Some("answered-after-24h"));
    }

    #[tokio::test(start_paused = true)]
    async fn wait_for_answer_with_timeout_expires_cleanly_at_extended_deadline() {
        let cancel = tokio_util::sync::CancellationToken::new();
        let expired_id = format!("wait-expire-2h-{}", std::process::id());
        crate::elicitation::begin(&expired_id, crate::elicitation::ElicitationChannel::AskUser)
            .unwrap();
        let got = wait_for_answer_with_timeout(
            &expired_id,
            &cancel,
            Some(std::time::Duration::from_secs(2 * 3600)),
        )
        .await;
        assert!(got.is_none());
        let record = crate::elicitation::get(&expired_id).expect("elicitation recorded");
        assert_eq!(
            record.phase,
            crate::elicitation::ElicitationPhase::Cancelled
        );
    }
}
