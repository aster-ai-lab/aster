//! Read the built reference command tree for offline CLI compatibility checks.
//! No pager binary, Rust library or extractor is linked into the K client.
#![recursion_limit = "256"]

use aster_pager::{app::PagerArgs, docs::USER_GUIDE};
use clap::{Arg, Command, CommandFactory};
use serde_json::{Value, json};

fn argument(arg: &Arg, command: &Command, root: &Command) -> Value {
    let range = arg.get_num_args().expect("clap built the command");
    let values = arg
        .get_possible_values()
        .into_iter()
        .map(|item| {
            json!({
                "name": item.get_name(),
                "help": item.get_help().map(ToString::to_string),
                "hidden": item.is_hide_set(),
            })
        })
        .collect::<Vec<_>>();
    let owner = if arg.is_global_set() { root } else { command };
    let conflicts = owner
        .get_arg_conflicts_with(arg)
        .into_iter()
        .map(|other| json!({"short":other.get_short(), "long":other.get_long()}))
        .collect::<Vec<_>>();
    json!({
        "id": arg.get_id().as_str(),
        "short": arg.get_short(),
        "long": arg.get_long(),
        "aliases": arg.get_visible_aliases().unwrap_or_default(),
        "short_aliases": arg.get_visible_short_aliases().unwrap_or_default(),
        "hidden": arg.is_hide_set(),
        "required": arg.is_required_set(),
        "positional": arg.is_positional(),
        "global": arg.is_global_set(),
        "help": arg.get_help().map(ToString::to_string),
        "detail": arg.get_long_help().map(ToString::to_string),
        "heading": arg.get_help_heading(),
        "display": arg.to_string(),
        "environment": arg.get_env().filter(|_| !arg.is_hide_env_set()).and_then(|n|n.to_str()),
        "order": arg.get_display_order(),
        "action": format!("{:?}", arg.get_action()),
        "hint": format!("{:?}", arg.get_value_hint()),
        "value_names": arg.get_value_names().unwrap_or_default().iter().map(|s|s.as_str()).collect::<Vec<_>>(),
        "min": range.min_values(),
        "max": range.max_values(),
        "values":values,
        "hide_values":arg.is_hide_possible_values_set(),
        "hide_default":arg.is_hide_default_value_set(),
        "defaults":arg.get_default_values().iter().map(|s|s.to_str().expect("UTF-8 command metadata")).collect::<Vec<_>>(),
        "conflicts":conflicts,
    })
}

fn command(cmd: &Command, root: &Command) -> Value {
    json!({
        "name":cmd.get_name(),
        "bin":cmd.get_bin_name(),
        "aliases": cmd.get_visible_aliases().collect::<Vec<_>>(),
        "accepted": cmd.get_all_aliases().collect::<Vec<_>>(),
        "order": cmd.get_display_order(),
        "hidden":cmd.is_hide_set(),
        "about":cmd.get_about().map(ToString::to_string),
        "detail":cmd.get_long_about().map(ToString::to_string),
        "after":cmd.get_after_help().map(ToString::to_string),
        "before":cmd.get_before_help().map(ToString::to_string),
        "required":cmd.is_subcommand_required_set(),
        "exclusive": cmd.is_args_conflicts_with_subcommands_set(),
        "args":cmd.get_arguments().map(|a|argument(a,cmd,root)).collect::<Vec<_>>(),
        "children":cmd.get_subcommands().map(|c| command(c,root)).collect::<Vec<_>>(),
    })
}

fn main() {
    let mut root = PagerArgs::command().bin_name("aster");
    root.build();
    let mut registry = command(&root, &root);
    registry["guide"] = Value::Array(
        USER_GUIDE
            .iter()
            .map(|doc| json!([doc.filename, doc.content]))
            .collect(),
    );
    println!("{registry}");
}
