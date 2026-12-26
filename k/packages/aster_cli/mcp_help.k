namespace mcp_cli;
import std;

fn show_help(action: const u8[:]) -> i32 {
    let long = action == "add" || action == "remove";
    if action.len == 0 {
        print("Manage MCP server configurations\n\nUsage: aster mcp [OPTIONS] <COMMAND>\n\nCommands:",
            "\n  list     List configured MCP servers\n  add      Add or update an MCP server",
            "\n  remove   Remove an MCP server\n  enable   Enable an MCP server\n  disable  Disable an MCP server",
            "\n  doctor   Diagnose MCP server configuration and connectivity",
            "\n  help     Print this message or the help of the given subcommand(s)");
    } else if action == "add" {
        print("Add or update an MCP server\n\nUsage: aster mcp add [OPTIONS] <NAME> [COMMAND_OR_URL] [ARGS]...",
            "\n\nArguments:\n  <NAME>\n          Server name",
            "\n\n  [COMMAND_OR_URL]\n          Command to launch (stdio) or URL to connect to (http, sse)",
            "\n\n  [ARGS]...\n          Arguments passed to the server command. Place them after `--` so flags such as `-y` are passed to the server instead of aster");
    } else if action == "remove" {
        print("Remove an MCP server\n\nUsage: aster mcp remove [OPTIONS] <NAME>\n\nArguments:\n  <NAME>\n          Server name to remove");
    } else if action == "doctor" {
        print("Diagnose MCP server configuration and connectivity\n\nUsage: aster mcp doctor [OPTIONS] [NAME]\n\nArguments:\n  [NAME]  Server name to check");
    } else if action == "list" { print("List configured MCP servers\n\nUsage: aster mcp list [OPTIONS]"); }
    else { print(if action == "enable" { "Enable" } else { "Disable" }, " an MCP server\n\nUsage: aster mcp ", action, " [OPTIONS] <NAME>\n\nArguments:\n  <NAME>  Server name"); }
    print("\nOptions:");
    if action == "list" || action == "doctor" { print("      --json                  Emit machine-readable JSON output"); }
    if long {
        if action == "add" {
            print("  -t, --transport <TRANSPORT>\n          Transport type. Defaults to stdio, or to http when the positional argument is an http(s):// URL",
                "\n\n          Possible values:\n          - stdio: Launch a local process and communicate over stdin/stdout",
                "\n          - http:  Connect to a remote server over streamable HTTP\n          - sse:   Connect to a remote server over Server-Sent Events\n");
        }
        print("  -s, --scope <SCOPE>\n          ",
            if action == "add" { "Config to write to: user (~/.aster/config.toml) or project (./.aster/config.toml)" }
            else { "Config to remove from. When omitted, all scopes are searched" },
            "\n\n          Possible values:\n          - user:    `~/.aster/config.toml`, available in all your projects",
            "\n          - project: `./.aster/config.toml`, shared with everyone working in this directory");
        if action == "add" {
            print("          \n          [default: user]\n\n  -e, --env <KEY=value>\n          Environment variable for the server process (repeatable)",
                "\n\n  -H, --header <NAME: VALUE>\n          HTTP header for remote servers (repeatable)");
        }
        print("\n      --debug\n          Enable debug logging\n\n      --debug-file <FILE>\n          Write debug logs to FILE",
            "\n\n  -h, --help\n          Print help (see a summary with '-h')\n");
    } else {
        print("      --debug                 Enable debug logging\n      --debug-file <FILE>     Write debug logs to FILE\n  -h, --help                  Print help");
    }
    print("      --leader-socket <PATH>", if long { "\n          " } else { "  " },
        "Use a custom leader socket path instead of the default `~/.aster/leader.sock`. ",
        "A local/branch build can thus run an isolated leader without colliding with the default one already running on the machine ",
        "Name it `~/.aster/leader-*.sock` to keep `aster leader list/kill` able to find it; any other location works but won't be auto-discovered");
    if action == "add" {
        print("\nExamples:\n  # Add a stdio server (everything after -- is the server command)\n  aster mcp add xcode -- xcrun mcpbridge",
            "\n\n  # Add a stdio server with environment variables\n  aster mcp add postgres -e DATABASE_URL=postgres://localhost/mydb -- npx -y @modelcontextprotocol/server-postgres",
            "\n\n  # Add a remote HTTP server\n  aster mcp add --transport http sentry https://mcp.sentry.dev/mcp",
            "\n\n  # Add a remote server with an authentication header\n  aster mcp add --transport http api https://mcp.example.com/mcp --header \"Authorization: Bearer YOUR_TOKEN\"",
            "\n\n  # Add to the project config (./.aster/config.toml) instead of ~/.aster/config.toml\n  aster mcp add --scope project github -- npx -y @modelcontextprotocol/server-github");
    }
    return 0;
}
