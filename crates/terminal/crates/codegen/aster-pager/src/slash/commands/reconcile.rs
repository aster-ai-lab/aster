//! `/reconcile`: acknowledge workspace state to unlock a session with unresolved effects or a stuck run.

use crate::app::actions::Action;
use crate::slash::command::{CommandExecCtx, CommandResult, SlashCommand, slash_meta};

pub struct ReconcileCommand;

impl SlashCommand for ReconcileCommand {
    slash_meta! {
        name: "reconcile",
        description: "Unlock this session after verifying workspace effects",
        usage: "/reconcile",
    }

    fn run(&self, _ctx: &mut CommandExecCtx, args: &str) -> CommandResult {
        if args.trim().is_empty() {
            CommandResult::Action(Action::ReconcileSession)
        } else {
            CommandResult::Message("Usage: /reconcile".into())
        }
    }
}
