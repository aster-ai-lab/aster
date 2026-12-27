import std;
import json;
import aster_cli;
import aster_cli.completions;

fn test_headless_cache_is_counted_once() {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let data, error = json::parse("""{"inputTokens":27,"cachedReadTokens":12,"cacheCreationTokens":3,"outputTokens":10,"numTurns":2,"costIsPartial":true}""", nodes, strings);
    assert(error.len == 0);
    let usage = cli::read_usage(data);
    assert(usage.input == 12 && usage.cached == 12 && usage.written == 3);
    assert(usage.turns == 2 && usage.output == 10 && usage.partial);
}

fn test_headless_absent_usage() {
    let usage = cli::read_usage(null);
    assert(usage.input == 0 && usage.turns == 0 && usage.output == 0);
}

fn test_reserved_commands_never_become_prompts() {
    assert(cli::reserved("use") && cli::reserved("workspace") && cli::reserved("disk-usage"));
    assert(!cli::reserved("use the workspace"));
}

fn test_command_paths_include_hidden_aliases_without_publishing_them() {
    let root = grammar::COMMANDS[0];
    let tree = grammar::COMMANDS[grammar::child_index(root, "worktree")];
    let gc = grammar::child_index(tree, "gc");
    assert(gc >= 0 && grammar::child_index(tree, "prune") == gc);
    assert(grammar::child_index(root, "prune") < 0);
    var out: u8[>..] = [];
    clihelp::render(out, tree, true);
    assert(find(out, "  gc ") >= 0 && find(out, "alias: prune") < 0);
    assert(find(out, "[alias: ls]") >= 0);
}

fn test_help_and_completion_use_the_same_command_declarations() {
    var long: u8[>..] = [];
    var short: u8[>..] = [];
    clihelp::render(long, grammar::COMMANDS[0], true);
    clihelp::render(short, grammar::COMMANDS[0], false);
    assert(find(long, "Possible values:\n          - plain\n") >= 0);
    assert(find(short, "[possible values: plain, json, streaming-json, streaming-messages-json]") >= 0);
    var out: u8[>..] = [];
    completion::zsh(out);
    assert(find(out, "'::prompt -- ") < 0 && find(out, "case $line[1] in") > 0);
    assert(find(out, "_aster__worktree__gc_commands()") > 0);
}

fn test_stream_status_preserves_interrupt_and_downstream_close() {
    assert(cli::output_code(-1) == 0);
    assert(cli::output_code(130) == 130);
    assert(cli::output_code(0) == 0);
}
