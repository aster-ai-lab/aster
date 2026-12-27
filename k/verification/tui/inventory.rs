//! Read the actual pager and clap registries in a test-only executable.
use aster_pager::{app::PagerArgs, slash::commands::builtin_commands};
use clap::{Command, CommandFactory};
use serde_json::{json, Value};

fn command(cmd: &Command) -> Value {
    let arguments: Vec<_> = cmd
        .get_arguments()
        .map(|arg| {
            json!({
                "id": arg.get_id().as_str(),
                "short": arg.get_short(),
                "long": arg.get_long(),
                "aliases": arg.get_all_aliases().unwrap_or_default(),
                "short_aliases": arg.get_all_short_aliases().unwrap_or_default(),
                "hidden": arg.is_hide_set(),
                "required": arg.is_required_set(),
                "action": format!("{:?}", arg.get_action()),
                "values": arg.get_possible_values().iter().map(|v| v.get_name()).collect::<Vec<_>>(),
            })
        })
        .collect();
    json!({
        "name": cmd.get_name(),
        "aliases": cmd.get_all_aliases().collect::<Vec<_>>(),
        "hidden": cmd.is_hide_set(),
        "arguments": arguments,
        "children": cmd.get_subcommands().map(command).collect::<Vec<_>>(),
    })
}

fn main() {
    let slash: Vec<_> = builtin_commands()
        .iter()
        .map(|cmd| {
            json!({
                "name": cmd.name(),
                "aliases": cmd.aliases(),
                "usage": cmd.usage(),
                "description": cmd.description(),
                "takes_args": cmd.takes_args(),
                "args_required": cmd.args_required(),
                "session_scoped": cmd.session_scoped(),
                "dashboard_only": cmd.dashboard_only(),
                "required_tools": cmd.required_tools(),
            })
        })
        .collect();
    let cli = PagerArgs::command();
    println!("{}", json!({"cli":command(&cli), "slash":slash}));
}
