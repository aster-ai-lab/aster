//! `/recover`: open a fresh session with an editable workspace review.

use crate::app::actions::Action;
use crate::slash::command::{CommandExecCtx, CommandResult, SlashCommand, slash_meta};

pub struct RecoverCommand;

impl SlashCommand for RecoverCommand {
    slash_meta! {
        name: "recover",
        description: "Draft a review in a new session",
        usage: "/recover",
    }

    fn run(&self, _ctx: &mut CommandExecCtx, args: &str) -> CommandResult {
        if args.trim().is_empty() {
            CommandResult::Action(Action::RecoverSession)
        } else {
            CommandResult::Message("Usage: /recover".into())
        }
    }
}
