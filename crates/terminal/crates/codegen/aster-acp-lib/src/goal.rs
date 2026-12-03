//! Wire metadata for the durable Goal status attached to an ACP plan.

use serde::{Deserialize, Serialize};

/// Initialize flag for English interface messages without changing the model's reply language.
pub const ENGLISH_UI_META: &str = "aster/englishUi";

/// Plan metadata carrying the durable Goal's current status and progress.
pub const GOAL_PLAN_STATUS_META: &str = "asterGoalPlanStatus";

/// Message metadata marking a routine update already represented by the plan status.
pub const GOAL_PROGRESS_IN_STATUS_BAR_META: &str = "asterGoalProgressInStatusBar";

/// Durable lifecycle state displayed alongside a Goal's checklist.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum GoalPlanState {
    Active,
    Waiting,
    Paused,
    Completed,
    Cancelled,
}

/// Goal status usable even when the checklist is collapsed or a run plan is shown.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GoalPlanStatus {
    pub state: GoalPlanState,
    pub completed: usize,
    pub total: usize,
}
