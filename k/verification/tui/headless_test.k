import std;
import json;
import aster_cli;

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
