//! Strongly-typed notification metadata.
//!
//! Parses the `_meta` JSON from `SessionNotification` into a struct with typed fields.
//! All fields are `Option`, so parsing degrades gracefully when aster-shell hasn't been updated or meta is absent.

use agent_client_protocol as acp;
use serde::{Deserialize, Serialize};

/// Wire `_meta` key stamped on `session/request_permission` naming the
/// authoritative confirmation timeout (`{"timeoutSecs": <u64|null>, "neverExpires": <bool>}`).
pub const CONFIRMATION_TIMEOUT_META_KEY: &str = "aster/confirmationTimeout";

/// Wire `_meta` key stamped on a terminal `ToolCallUpdate(Failed)` when a
/// pending user confirmation/question/form timed out unanswered on the agent side.
pub const CONFIRMATION_TIMED_OUT_META_KEY: &str = "aster/confirmationTimedOut";

/// Structured payload carried under [`CONFIRMATION_TIMED_OUT_META_KEY`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfirmationTimedOutMeta {
    pub tool_call_id: String,
    #[serde(default)]
    pub tool_name: Option<String>,
    #[serde(default)]
    pub timeout_secs: Option<u64>,
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
}

/// Parsed fields from `SessionNotification._meta`.
///
/// Extracted once in [`acp_handler`](super::super::app::acp_handler) and passed downstream to the tracker and agent state.
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct NotificationMeta {
    pub subagent_background: Option<bool>,
    pub output_language: Option<String>,
    /// Accumulated token count across the session (`totalTokens`).
    pub total_tokens: Option<u64>,
    /// UTC ms when this notification was sent (`agentTimestampMs`).
    pub agent_timestamp_ms: Option<i64>,
    /// UTC ms when the current LLM streaming response started (`streamStartMs`).
    /// Resets each tool-use loop iteration.
    pub stream_start_ms: Option<i64>,
    /// UTC ms when the current turn started (`turnStartMs`).
    /// Constant for the entire turn.
    pub turn_start_ms: Option<i64>,
    /// Stable id for the prompt this notification belongs to (`promptId`).
    /// The client passes a UUID in `PromptRequest._meta.promptId`; the agent echoes it on every notification it emits while processing that prompt.
    /// Used to drop chunks for cancelled / rewound turns.
    pub prompt_id: Option<String>,
    /// Whether this notification is historical replay from `session/load`.
    pub is_replay: bool,
    /// The pager already received the durable Goal status for this session.
    #[serde(skip)]
    pub goal_status_in_chrome: bool,
    /// Raw `eventId` string (`"{sessionId}-{counter}"`). The agent resolves it by exact string match against persisted
    /// lines, so the full id is kept.
    pub event_id: Option<String>,
    /// Monotonic per-process sequence parsed from `eventId` (`"{sessionId}-{counter}"`, see `aster-shell
    /// util::event_id`). Per-session events arrive in increasing order, so the pager keeps a highwater and drops
    /// anything at or below it. such updates always apply.
    pub event_seq: Option<u64>,
    /// Present when this live notification announces an agent-side confirmation/question/form timeout.
    #[serde(default)]
    pub confirmation_timed_out: Option<ConfirmationTimedOutMeta>,
}

/// Serializable counterpart of the replay stamp the agent injects on replayed notifications.
/// [`NotificationMeta::from_json`] is the parse side. this is the build side. That spares those sites from
/// hand-writing `json!` literals.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplayMetaStamp {
    pub is_replay: bool,
}

impl ReplayMetaStamp {
    /// `_meta` value for a replayed (`session/load`) notification.
    pub fn replayed() -> serde_json::Value {
        serde_json::to_value(Self { is_replay: true }).expect("serialize replay meta stamp")
    }

    /// The replay stamp as an ACP `Meta`.
    pub fn replayed_meta() -> acp::Meta {
        Self::replayed()
            .as_object()
            .cloned()
            .expect("replay meta stamp is an object")
    }
}

/// User-prompt content-block `_meta` keys (`TextContent.meta`). Shared by the producers (`dispatch/queue.rs` drain,
/// `effects.rs` prompt send) and the replay consumer (`acp/tracker.rs` `handle_user_message`). Sharing the
/// constants keeps the wire keys from drifting. Tests keep raw literals; they pin the wire values.
pub mod user_prompt_meta {
    /// Clean display text shown in scrollback instead of the wire text.
    pub const DISPLAY_TEXT: &str = "displayText";
    /// Render the display text as a skill invocation (teal leading token).
    pub const DISPLAY_AS_SKILL: &str = "displayAsSkill";
    /// Render the display text as a scheduled (cron) prompt.
    pub const DISPLAY_AS_CRON: &str = "displayAsCron";
    /// `[[start, end], …]` byte ranges of recognized slash tokens into the block's `text`.
    /// Only meaningful when that text is displayed verbatim (never stamped alongside `displayText`).
    pub const SKILL_TOKEN_RANGES: &str = "skillTokenRanges";
    /// See [`aster_prompt_queue::COMBINED_DISPLAY_TEXTS_META`].
    pub const COMBINED_DISPLAY_TEXTS: &str = aster_prompt_queue::COMBINED_DISPLAY_TEXTS_META;
}

/// `UserMessageChunk` / `ContentChunk._meta` keys stamped by the shell and
/// read by the pager (live and on replay).
pub mod user_message_chunk_meta {
    /// Prompt index for rewind / attribution.
    pub const PROMPT_INDEX: &str = "promptIndex";
    /// When true, the chunk must not become a scrollback user prompt.
    /// See [`aster_shell::session::PromptOrigin::hide_user_echo_from_scrollback`].
    pub const HIDE_FROM_SCROLLBACK: &str = "hideFromScrollback";
    /// When true, the chunk is a persisted mid-turn interjection; replay renders its `displayText` as an interjection block.
    pub const INTERJECTION: &str = aster_shell::session::storage::INTERJECTION_META_KEY;
    /// Daemon `UserMessage.message_id`. An interjection stamps this with its injection id.
    pub const MESSAGE_ID: &str = "messageId";
}

/// `AgentMessageChunk` / `ContentChunk._meta` keys stamped by aster-acp.
/// The ACP crate duplicates these keys because it cannot depend on the pager.
pub mod agent_message_chunk_meta {
    /// When true, the chunk is a goal status card, not markdown prose.
    pub const GOAL_STATUS: &str = "asterGoalStatus";
    /// Structured TodoList steps (`[{ "label": "...", "status": "..." }]`) for a Goal status card.
    pub const GOAL_STEPS: &str = "asterGoalSteps";
    /// When true, Tasks shows the live checklist and the timeline shows the Goal summary.
    pub const GOAL_STATUS_SUMMARY: &str = "asterGoalStatusSummary";
}

/// Parse structured Goal TodoList steps attached to an `AgentMessageChunk`'s `_meta.asterGoalSteps`.
pub fn parse_goal_steps(
    chunk: &agent_client_protocol::ContentChunk,
) -> Vec<crate::scrollback::blocks::GoalTodoStep> {
    use crate::scrollback::blocks::{GoalStepStatus, GoalTodoStep};
    let Some(items) = chunk
        .meta
        .as_ref()
        .and_then(|meta| meta.get(agent_message_chunk_meta::GOAL_STEPS))
        .and_then(|value| value.as_array())
    else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(|item| {
            let obj = item.as_object()?;
            let label = obj.get("label")?.as_str()?.trim();
            if label.is_empty() {
                return None;
            }
            let status = obj
                .get("status")
                .and_then(|value| value.as_str())
                .and_then(GoalStepStatus::parse)?;
            Some(GoalTodoStep {
                label: label.to_string(),
                status,
            })
        })
        .collect()
}

/// Extract the numeric counter from an `eventId` (`"{sessionId}-{counter}"`).
/// The counter is the part after the last `-` (session ids themselves contain `-`).
pub fn event_id_counter(event_id: &str) -> Option<u64> {
    event_id
        .rsplit('-')
        .next()
        .and_then(|c| c.parse::<u64>().ok())
}

impl NotificationMeta {
    /// Parse from the `_meta` JSON map on a `SessionNotification`.
    pub fn from_json(meta: Option<&serde_json::Map<String, serde_json::Value>>) -> Self {
        let Some(m) = meta else {
            return Self::default();
        };
        let event_id = m
            .get("eventId")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        let event_seq = event_id.as_deref().and_then(event_id_counter);
        let confirmation_timed_out = m
            .get(CONFIRMATION_TIMED_OUT_META_KEY)
            .and_then(|v| serde_json::from_value::<ConfirmationTimedOutMeta>(v.clone()).ok())
            .filter(|info| !info.tool_call_id.trim().is_empty());
        Self {
            subagent_background: m.get("subagentBackground").and_then(|v| v.as_bool()),
            output_language: m
                .get("outputLanguage")
                .and_then(|v| v.as_str())
                .map(str::to_owned),
            goal_status_in_chrome: false,
            total_tokens: m.get("totalTokens").and_then(|v| v.as_u64()),
            agent_timestamp_ms: m.get("agentTimestampMs").and_then(|v| v.as_i64()),
            stream_start_ms: m.get("streamStartMs").and_then(|v| v.as_i64()),
            turn_start_ms: m.get("turnStartMs").and_then(|v| v.as_i64()),
            prompt_id: m
                .get("promptId")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string()),
            is_replay: m.get("isReplay").and_then(|v| v.as_bool()).unwrap_or(false),
            event_id,
            event_seq,
            confirmation_timed_out,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parse_full_meta() {
        let meta_json = json!({
            "totalTokens": 5000u64,
            "agentTimestampMs": 1700000000000i64,
            "streamStartMs": 1700000000000i64 - 3200,
            "turnStartMs": 1700000000000i64 - 5000,
            "eventId": "sess-1-7",
        });
        let map = meta_json.as_object().unwrap();
        let meta = NotificationMeta::from_json(Some(map));

        assert_eq!(meta.total_tokens, Some(5000));
        assert_eq!(meta.agent_timestamp_ms, Some(1700000000000));
        assert_eq!(meta.stream_start_ms, Some(1700000000000 - 3200));
        assert_eq!(meta.turn_start_ms, Some(1700000000000 - 5000));
        assert!(!meta.is_replay);
        assert_eq!(meta.event_id.as_deref(), Some("sess-1-7"));
        assert_eq!(meta.event_seq, Some(7));
    }

    #[test]
    fn goal_status_chunk_meta_key_is_stable() {
        assert_eq!(agent_message_chunk_meta::GOAL_STATUS, "asterGoalStatus");
    }

    #[test]
    fn parse_missing_new_fields() {
        // Simulate old aster-shell that doesn't send streamStartMs/turnStartMs
        let meta_json = json!({
            "totalTokens": 1000u64,
            "agentTimestampMs": 1700000000000i64,
        });
        let map = meta_json.as_object().unwrap();
        let meta = NotificationMeta::from_json(Some(map));

        assert_eq!(meta.total_tokens, Some(1000));
        assert_eq!(meta.agent_timestamp_ms, Some(1700000000000));
        assert_eq!(meta.stream_start_ms, None);
        assert_eq!(meta.turn_start_ms, None);
        assert!(!meta.is_replay);
    }

    #[test]
    fn parse_replay_flag() {
        let meta_json = json!({
            "isReplay": true,
        });
        let map = meta_json.as_object().unwrap();
        let meta = NotificationMeta::from_json(Some(map));

        assert!(meta.is_replay);
    }

    /// The build side ([`ReplayMetaStamp::replayed`]) and the parse side ([`NotificationMeta::from_json`]) must agree on the wire key.
    /// A rename on either side breaks replay detection silently.
    #[test]
    fn replay_meta_stamp_round_trips_through_parser() {
        let stamp = ReplayMetaStamp::replayed();
        let map = stamp.as_object().unwrap();
        let meta = NotificationMeta::from_json(Some(map));
        assert!(meta.is_replay, "stamped meta must parse as a replay");
    }

    #[test]
    fn parse_event_id_keeps_raw_string_and_seq() {
        let meta_json = json!({
            "eventId": "sess-ab-12-42",
        });
        let map = meta_json.as_object().unwrap();
        let meta = NotificationMeta::from_json(Some(map));

        assert_eq!(meta.event_id.as_deref(), Some("sess-ab-12-42"));
        assert_eq!(meta.event_seq, Some(42));
    }

    /// A non-numeric suffix yields no seq (dedup disabled) but the raw id is still kept for the reconnect cursor (string-matched agent-side).
    #[test]
    fn parse_event_id_without_numeric_suffix() {
        let meta_json = json!({
            "eventId": "weird-id-zzz",
        });
        let map = meta_json.as_object().unwrap();
        let meta = NotificationMeta::from_json(Some(map));

        assert_eq!(meta.event_id.as_deref(), Some("weird-id-zzz"));
        assert_eq!(meta.event_seq, None);
    }

    #[test]
    fn parse_none_meta() {
        let meta = NotificationMeta::from_json(None);
        assert_eq!(meta.total_tokens, None);
        assert_eq!(meta.agent_timestamp_ms, None);
        assert_eq!(meta.stream_start_ms, None);
        assert_eq!(meta.turn_start_ms, None);
        assert!(!meta.is_replay);
        assert_eq!(meta.event_id, None);
        assert_eq!(meta.event_seq, None);
    }
}
