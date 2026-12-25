//! Query, wait for, or cancel an existing child without launching it again.

use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use async_trait::async_trait;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::subagent_task_tracker::{InMemorySubagentTaskTracker, TaskResolution};
use crate::tools::{Tool, ToolCapabilities, ToolContext, ToolOutput};

const MAX_WAIT_MS: u64 = 300_000;

pub(super) enum TaskControlTool {
    Output(Arc<InMemorySubagentTaskTracker>),
    Stop(Arc<InMemorySubagentTaskTracker>),
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OutputRequest {
    task_id: String,
    #[serde(default)]
    timeout_ms: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StopRequest {
    task_id: String,
}

impl TaskControlTool {
    fn parse_request<'a>(
        &self,
        args: &Value,
        context: &'a ToolContext,
    ) -> Result<(&'a str, &Arc<InMemorySubagentTaskTracker>, String, u64)> {
        let parent = context
            .session_id
            .as_deref()
            .ok_or_else(|| anyhow::anyhow!("task control requires a session"))?;
        let (tracker, id, timeout_ms) = match self {
            Self::Output(tracker) => {
                let request: OutputRequest = OutputRequest::deserialize(args)?;
                anyhow::ensure!(
                    request.timeout_ms <= MAX_WAIT_MS,
                    "timeout_ms exceeds 300000"
                );
                (tracker, request.task_id, request.timeout_ms)
            }
            Self::Stop(tracker) => {
                let request: StopRequest = StopRequest::deserialize(args)?;
                (tracker, request.task_id, 0)
            }
        };
        anyhow::ensure!(
            !id.is_empty() && id.len() <= 128,
            "task_id must contain 1 to 128 bytes"
        );
        Ok((parent, tracker, id, timeout_ms))
    }
}

#[async_trait]
impl Tool for TaskControlTool {
    fn name(&self) -> &str {
        match self {
            Self::Output(_) => "get_task_output",
            Self::Stop(_) => "kill_task",
        }
    }

    fn description(&self) -> &str {
        match self {
            Self::Output(_) => {
                "Query child task by task_id; timeout_ms (<=300000) waits, 0 polls. Never relaunch to wait."
            }
            Self::Stop(_) => {
                "Request cancellation of child task by task_id. The cancelled status can precede cleanup. Only the task's original process group is guaranteed to be signalled; on macOS, descendants that create independent process groups with setsid/setpgid can remain running and must be inspected separately."
            }
        }
    }

    fn parameters(&self) -> Value {
        let mut properties = json!({"task_id":{"type":"string","minLength":1,"maxLength":128}});
        if matches!(self, Self::Output(_)) {
            properties["timeout_ms"] =
                json!({"type":"integer","minimum":0,"maximum":MAX_WAIT_MS,"default":0});
        }
        json!({"type":"object","properties":properties,"required":["task_id"],"additionalProperties":false})
    }

    fn capabilities(&self, _args: &Value) -> ToolCapabilities {
        match self {
            Self::Output(_) => ToolCapabilities::parallel_safe_read(4),
            Self::Stop(_) => ToolCapabilities::conservative(),
        }
    }

    // Reject missing session or out-of-contract arguments before preparation
    // runs so `kill_task` (which is non-read-only) refuses cleanly as a denial
    // instead of returning `Err` and booking `Unknown` debt.
    fn validate_execution_available(&self, args: &Value, context: &ToolContext) -> Result<()> {
        self.parse_request(args, context).map(|_| ())
    }

    async fn execute(&self, args: &Value, context: &ToolContext) -> Result<ToolOutput> {
        let (parent, tracker, id, timeout_ms) = self.parse_request(args, context)?;
        let mut task = match tracker.resolve_for_parent(parent, &id).await {
            TaskResolution::Found(task) => *task,
            TaskResolution::Ambiguous(ids) => {
                return Ok(ToolOutput::error(format!(
                    "Task name `{id}` is ambiguous in this session; pass one of the exact task_ids: {}",
                    ids.join(", ")
                )));
            }
            TaskResolution::NotFound => {
                return Ok(ToolOutput::error("Task not found in this session."));
            }
        };
        let resolved_id = task.task_id.clone();
        match self {
            Self::Output(_) if timeout_ms > 0 => {
                let cancellation = context.cancellation_token();
                let Some(observed) = tracker
                    .wait_for_parent(
                        parent,
                        &resolved_id,
                        Duration::from_millis(timeout_ms),
                        &cancellation,
                    )
                    .await?
                else {
                    return Ok(ToolOutput::error("Task not found in this session."));
                };
                task = observed;
            }
            Self::Stop(_) => {
                let requested = tracker.cancel(&resolved_id).await;
                task = tracker.get(&resolved_id).await.unwrap_or(task);
                return Ok(ToolOutput::success(serde_json::to_string(
                    &json!({"cancellation_requested":requested,"task":task}),
                )?));
            }
            _ => {}
        }
        Ok(ToolOutput::success(serde_json::to_string(&task)?))
    }
}

#[cfg(test)]
#[path = "task_control_tests.rs"]
mod tests;
