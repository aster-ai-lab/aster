//! Original tool-call identities used by compaction and model replay.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet, VecDeque};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

use super::{
    is_tool_result_line, tool_output_text, ModelDecision, ToolCall, ToolExecutionResultV1,
};
use crate::log::{ANCHOR_KIND, PRUNED_KIND};
use crate::{ActorError, Fact};

const RETAINED_RESULT: &str = "retained_tool_result_v1";

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct StoredResult {
    response_seq: u64,
    call: ToolCall,
    result_sha256: [u8; 32],
}

enum ResultBytes<'a> {
    Original { ok: bool, text: Cow<'a, str> },
    Digest([u8; 32]),
}

impl ResultBytes<'_> {
    fn matches(&self, line: &str) -> bool {
        match self {
            Self::Original { ok, text } => {
                line.strip_prefix(result_prefix(*ok)) == Some(text.as_ref())
            }
            Self::Digest(digest) => *digest == <[u8; 32]>::from(Sha256::digest(line.as_bytes())),
        }
    }

    fn digest(self) -> [u8; 32] {
        match self {
            Self::Original { ok, text } => Sha256::new()
                .chain_update(result_prefix(ok))
                .chain_update(text.as_bytes())
                .finalize()
                .into(),
            Self::Digest(digest) => digest,
        }
    }
}

struct CompletedResult<'a> {
    result_seq: u64,
    response_seq: u64,
    call: ToolCall,
    result: ResultBytes<'a>,
}

/// Reconstruct completed calls in the order their results appear in the folded
/// model transcript. Each pair gives the original response sequence and call.
///
/// Returns a schema error for inconsistent original results and a recovery
/// error when a legacy prune removed identities still required by the tail.
pub fn recorded_tool_calls(facts: &[Fact]) -> Result<Vec<(u64, ToolCall)>, ActorError> {
    Ok(completed_results(facts)?
        .into_iter()
        .map(|result| (result.response_seq, result.call))
        .collect())
}

/// Only result facts still referenced by the compaction anchor need a payload
/// after pruning. The original result bytes already live in the anchor.
pub(crate) fn retained_result_payloads(facts: &[Fact]) -> Result<HashMap<u64, Value>, ActorError> {
    if facts
        .last()
        .map(retained_lines)
        .transpose()?
        .unwrap_or_default()
        .is_empty()
    {
        return Ok(HashMap::new());
    }
    completed_results(facts)?
        .into_iter()
        .map(|result| {
            let stored = StoredResult {
                response_seq: result.response_seq,
                call: result.call,
                result_sha256: result.result.digest(),
            };
            let stored = serde_json::to_value(stored).map_err(|error| {
                ActorError::Schema(format!("cannot store retained tool history: {error}"))
            })?;
            Ok((
                result.result_seq,
                serde_json::json!({ (RETAINED_RESULT): stored }),
            ))
        })
        .collect()
}

fn completed_results(facts: &[Fact]) -> Result<Vec<CompletedResult<'_>>, ActorError> {
    let mut pending = VecDeque::new();
    let mut completed = Vec::new();
    let mut unavailable: Vec<&str> = Vec::new();
    let mut last_anchor = 0;
    let mut pruned = false;
    for fact in facts {
        match fact.kind.as_str() {
            "model.turn" if fact.payload.get("kind").and_then(Value::as_str) == Some("tool") => {
                pending = batch_calls(fact)?;
            }
            "tool.result" => completed.push(original_result(fact, &mut pending)?),
            "confirmation.answered"
                if fact.payload.get("approved").and_then(Value::as_bool) == Some(false) =>
            {
                let tool_call_id = fact.payload.get("tool_call_id").and_then(Value::as_str);
                if pending
                    .front()
                    .is_some_and(|(_, call)| Some(call.id.as_str()) == tool_call_id)
                {
                    if let Some((response_seq, call)) = pending.pop_front() {
                        // Matches coding.rs: when queued calls remain, denial appends
                        // `tool-error\ndenied` and advances to the next call; when empty,
                        // the turn terminates with assistant text and no tool-result line.
                        if !pending.is_empty() {
                            completed.push(CompletedResult {
                                result_seq: fact.seq,
                                response_seq,
                                call,
                                result: ResultBytes::Original {
                                    ok: false,
                                    text: Cow::Borrowed("denied"),
                                },
                            });
                        }
                    }
                }
            }
            PRUNED_KIND => {
                pruned = true;
                if let Some(payload) = fact.payload.get(RETAINED_RESULT) {
                    let stored = StoredResult::deserialize(payload).map_err(|error| {
                        ActorError::Schema(format!(
                            "invalid retained tool result at fact {}: {error}",
                            fact.seq
                        ))
                    })?;
                    if stored.response_seq == 0 || stored.response_seq >= fact.seq {
                        return Err(ActorError::Schema(format!(
                            "retained tool result at fact {} has an invalid original response sequence",
                            fact.seq
                        )));
                    }
                    completed.push(CompletedResult {
                        result_seq: fact.seq,
                        response_seq: stored.response_seq,
                        call: stored.call,
                        result: ResultBytes::Digest(stored.result_sha256),
                    });
                }
            }
            ANCHOR_KIND => {
                let kept = retained_lines(fact)?;
                let start = completed.len().saturating_sub(kept.len());
                let missing = kept.len().saturating_sub(completed.len());
                if missing > 0 && !pruned {
                    let Some(start) = unavailable.len().checked_sub(missing) else {
                        return Err(ActorError::Schema(
                            "retained tool results have no original calls".into(),
                        ));
                    };
                    if unavailable[start..] != kept[..missing] {
                        return Err(retained_mismatch(fact.seq));
                    }
                }
                if completed[start..]
                    .iter()
                    .zip(&kept[missing..])
                    .any(|(original, kept)| !original.result.matches(kept))
                {
                    return Err(retained_mismatch(fact.seq));
                }
                unavailable = kept[..missing].to_vec();
                completed.drain(..start);
                pending.clear();
                last_anchor = fact.seq;
                pruned = false;
            }
            _ => {}
        }
    }
    if pruned
        && completed.iter().any(|entry| {
            entry.result_seq > last_anchor && matches!(entry.result, ResultBytes::Digest(_))
        })
    {
        return Err(ActorError::Schema(
            "retained tool result is missing its compaction anchor".into(),
        ));
    }
    if !unavailable.is_empty() {
        return Err(ActorError::RetainedToolHistoryUnavailable {
            compaction_seq: last_anchor,
            missing_results: unavailable.len(),
        });
    }
    Ok(completed)
}

fn retained_lines(fact: &Fact) -> Result<Vec<&str>, ActorError> {
    #[derive(Deserialize)]
    struct CompactionPayload<'a> {
        #[serde(borrow, default)]
        kept: Vec<&'a str>,
    }
    let payload = CompactionPayload::deserialize(&fact.payload).map_err(|error| {
        ActorError::Schema(format!(
            "invalid retained tool history at compaction {}: {error}",
            fact.seq
        ))
    })?;
    Ok(payload
        .kept
        .into_iter()
        .filter(|line| is_tool_result_line(line))
        .collect())
}

fn retained_mismatch(seq: u64) -> ActorError {
    ActorError::Schema(format!(
        "retained tool results disagree with the original suffix at compaction {seq}"
    ))
}

fn batch_calls(fact: &Fact) -> Result<VecDeque<(u64, ToolCall)>, ActorError> {
    let ModelDecision::Tool { call, also } =
        ModelDecision::deserialize(&fact.payload).map_err(|error| {
            ActorError::Schema(format!("invalid original tool-call metadata: {error}"))
        })?
    else {
        return Err(ActorError::Schema("invalid original tool decision".into()));
    };
    let mut ids = HashSet::new();
    std::iter::once(call)
        .chain(also)
        .map(|call| {
            if !ids.insert(call.id.clone()) {
                return Err(ActorError::Schema(
                    "duplicate original tool-call identity in batch".into(),
                ));
            }
            Ok((fact.seq, call))
        })
        .collect()
}

fn original_result<'a>(
    fact: &'a Fact,
    pending: &mut VecDeque<(u64, ToolCall)>,
) -> Result<CompletedResult<'a>, ActorError> {
    #[derive(Deserialize)]
    struct ResultPayload<'a> {
        #[serde(default, rename = "toolCallId")]
        tool_call_id: Option<&'a str>,
        ok: bool,
    }
    let payload = ResultPayload::deserialize(&fact.payload).map_err(|error| {
        ActorError::Schema(format!("invalid original tool-result metadata: {error}"))
    })?;
    let receipt = fact
        .payload
        .get("receipt")
        .map(|receipt| {
            let parsed = ToolExecutionResultV1::deserialize(receipt).map_err(|error| {
                ActorError::Schema(format!("invalid original tool receipt: {error}"))
            })?;
            parsed.validate()?;
            Ok::<_, ActorError>(parsed)
        })
        .transpose()?;
    let (response_seq, call) = pending
        .pop_front()
        .ok_or_else(|| ActorError::Schema("tool result has no original pending call".into()))?;
    // Legacy results may omit the ID, in which case the serial batch order
    // identifies the call. Every explicit ID must confirm that same pairing.
    if payload.tool_call_id.is_some_and(|id| id != call.id)
        || receipt.is_some_and(|receipt| receipt.identity.tool_call_id != call.id)
    {
        return Err(ActorError::Schema(
            "tool-result identity disagrees with the original pending call".into(),
        ));
    }
    let text: Cow<'a, str> = match fact
        .payload
        .get("output")
        .and_then(Value::as_str)
        .filter(|text| !text.is_empty())
    {
        Some(text) => Cow::Borrowed(text),
        None => match fact
            .payload
            .get("receipt")
            .and_then(|receipt| receipt.get("output"))
        {
            Some(Value::String(text)) => Cow::Borrowed(text.as_str()),
            Some(value) => Cow::Owned(tool_output_text(value)),
            None => Cow::Borrowed(""),
        },
    };
    Ok(CompletedResult {
        result_seq: fact.seq,
        response_seq,
        call,
        result: ResultBytes::Original {
            ok: payload.ok,
            text,
        },
    })
}

fn result_prefix(ok: bool) -> &'static str {
    if ok {
        "tool\n"
    } else {
        "tool-error\n"
    }
}
