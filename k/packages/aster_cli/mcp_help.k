namespace mcp_cli;
import std;
import .command_help;

fn show_help(action: const u8[:], verbose: bool = true, missing: bool = false) -> i32 {
    if action.len == 0 { return clihelp::path("mcp", verbose, missing); }
    return clihelp::path(str("mcp ", action), verbose);
}
