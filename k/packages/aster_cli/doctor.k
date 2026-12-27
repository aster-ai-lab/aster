// Standalone diagnostics only read the environment and local metadata. Never
// exercise the clipboard, open a microphone, or push terminal modes here.
namespace diagnostics;
import std;
import .auth_cache;
import os;
import json;
import aster_json;
import .options;
import .inspect_command;
import .doctor_terminal;

fn run(topic: cli::Topic, start: i32, version: const u8[:]) -> i32 {
    let usage = if topic == .Doctor { "aster doctor [OPTIONS]\n       aster doctor <COMMAND>" }
        else if topic == .Inspect { cli::INSPECT_USAGE } else { cli::SETUP_USAGE };
    var index = start as i64;
    var global = cli::Global { .. };
    var machine = false;
    while index < arg_count() {
        var token: u8[>..] = [];
        arg(index, token);
        index++;
        if token[..] == "--help" || token[..] == "-h" { return cli::command_help(topic); }
        if token[..] == "--json" {
            if machine { return cli::argument_error("the argument '--json' cannot be used multiple times", usage); }
            machine = true;
            continue;
        }
        let status = cli::global_option(global, token, index, usage);
        if status > 0 { return status; }
        if status == 0 { continue; }
        if topic == .Doctor && !starts_with(token, "-") {
            if token[..] == "fix" { write_stderr("Error: Automatic fixes are unavailable.\n"); return 1; }
            return cli::argument_error(str("unrecognized subcommand '", token[..], "'"), usage);
        }
        return cli::argument_error(str("unexpected argument '", token[..], "' found"), usage);
    }
    if topic == .Inspect { return inspection::run(machine, version); }
    if topic == .Setup { account::startup(); }
    if topic == .Setup { return inspection::setup(machine); }
    let facts = terminal_probe::collect();
    var report = Report { output: if machine { ReportOutput.Json } else { ReportOutput.Human }, .. };
    if machine { json_facts(report, facts); }
    else { human_facts(facts); }
    findings(report, facts);
    notes(report, facts);
    return 0;
}

enum ReportOutput { Human, Json, Panel }

root struct Report {
    output: ReportOutput,
    data: u8[>..] = [],
    issues: i64 = 0,
    recommendations: i64 = 0,
    probes: i64 = 0,
}

fn row(label: const u8[:], result: const u8[:], marker: const u8[:] = "·") {
    let padding = "                            ";
    print("  ", marker, " ", label, padding[min(label.len, padding.len)..], " ", result);
}

fn human_facts(f: const terminal_probe::Facts&) {
    print("Aster Code Doctor\n\nEnvironment");
    row("terminal", f.label);
    row("terminal version", "unavailable", "?");
    row("multiplexer", f.mux_label);
    if f.byobu { row("byobu", f.mux); }
    row("ssh", if f.ssh { "yes" } else { "no" });
    if f.no_color {
        row("color", "none");
        row("themes", "2/5: aster-night, aster-day");
    } else {
        row("color", "unavailable", "?");
        row("themes", "unavailable", "?");
    }
    if f.newline[..] == "xterm_js" { row("newline", str("Alt+Enter (", f.label[..], ": xterm.js cannot distinguish Shift+Enter)")); }
    else if f.newline[..] == "vte" { row("newline", str("Alt+Enter (VTE ", f.vte[..], "; need >= 8200 for Shift+Enter)")); }
    else if f.newline.len > 0 { row("newline", "Alt+Enter (no Kitty keyboard protocol; Shift+Enter equals Enter)"); }
    print("\nClipboard");
    if f.native[..] == "unavailable" { row("native", "unavailable"); }
    else { row("native", str(if f.ssh { "remote" } else { "local" }, " (", f.tool[..], ")")); }
    row("tmux", if f.tmux { "on" } else { "off" });
    row("osc 52", if f.osc { f.capability[..] } else { "off" });
    row("SSH wrap", if f.wrap { "on" } else { "off" });
    if f.display[..] == "wayland" { row("data-control", "unavailable", "?"); }
    row("status", if f.delivery[..] == "failed" { "unavailable" } else { f.delivery[..] });
}

fn json_facts(r: Report&, f: const terminal_probe::Facts&) {
    format(r.data, "{\"schemaVersion\":\"1\",\"facts\":{\"terminal\":{\"name\":", value::quoted(f.name)[..],
        ",\"xtversion\":{\"status\":\"unavailable\",\"value\":null}},\"multiplexer\":{\"kind\":", value::quoted(f.mux)[..], ",\"byobu\":");
    if f.byobu { json::format_string(r.data, f.mux); } else { r.data.append("null"); }
    format(r.data, "},\"ssh\":", f.ssh, ",\"color\":{\"level\":");
    if f.no_color { r.data.append("{\"status\":\"available\",\"value\":\"none\"},\"availableThemes\":[\"aster-night\",\"aster-day\"]"); }
    else { r.data.append("{\"status\":\"unavailable\",\"value\":null},\"availableThemes\":[]"); }
    r.data.append(",\"totalThemes\":5},\"keyboard\":null,\"newline\":");
    if f.newline.len == 0 { r.data.append("null"); }
    else {
        format(r.data, "{\"kind\":", value::quoted(f.newline)[..]);
        if f.newline[..] == "xterm_js" { format(r.data, ",\"terminalName\":", value::quoted(f.name)[..]); }
        if f.newline[..] == "vte" { format(r.data, ",\"version\":", value::quoted(f.vte)[..]); }
        r.data.push('}');
    }
    format(r.data, ",\"clipboard\":{\"nativeRoute\":true,\"nativeTool\":", value::quoted(f.tool)[..],
        ",\"nativePreflight\":", value::quoted(f.native)[..], ",\"tmuxRoute\":", f.tmux, ",\"osc52Route\":", f.osc,
        ",\"osc52Capability\":", value::quoted(f.capability)[..], ",\"wrapSink\":", f.wrap,
        ",\"displayServer\":", value::quoted(f.display)[..], ",\"containerNoDisplay\":", f.container,
        ",\"dataControl\":", if f.display[..] == "wayland" { "\"unavailable\"" } else { "\"not_applicable\"" },
        ",\"delivery\":", value::quoted(f.delivery)[..], ",\"fix\":");
    if f.ssh && f.delivery[..] != "confirmed" { r.data.append("\"aster wrap <ssh command> or /minimal\""); }
    else { r.data.append("null"); }
    r.data.append("}},\"findings\":[");
}

fn finding(r: Report&, issue: bool, id: const u8[:], message: const u8[:], note: const u8[:]) {
    let first = r.issues + r.recommendations == 0;
    if issue { r.issues++; } else { r.recommendations++; }
    if r.output == .Panel {
        format(r.data, "\n", if issue { "! " } else { "i " }, message, "\n  ", note);
        return;
    }
    if r.output == .Human {
        if first { print("\nFindings"); }
        row(id, message, if issue { "!" } else { "i" });
        print("      ", note);
        return;
    }
    if !first { r.data.push(','); }
    format(r.data, "{\"id\":", value::quoted(id)[..], ",\"disposition\":\"", if issue { "issue" } else { "recommendation" },
        "\",\"message\":", value::quoted(message)[..], ",\"remediation\":null,\"automaticRemediation\":null,\"note\":", value::quoted(note)[..], "}");
}

fn findings(r: Report&, f: const terminal_probe::Facts&) {
    if f.byobu && !f.tmux {
        finding(r, true, "terminal.byobu-screen", "Byobu is using GNU screen, which has limited clipboard and display support",
            "Switch Byobu to its tmux backend, then restart or reattach the session. tmux-specific fixes apply only after you switch backends.");
    }
    if f.no_color {
        finding(r, true, "terminal.limited-color", "Colors are off because `NO_COLOR` is set", "Unset `NO_COLOR`, then restart Aster Code.");
    }
    if f.delivery[..] == "failed" {
        finding(r, true, "clipboard.delivery-unavailable", "This clipboard route can't reach the target clipboard",
            "Use a terminal with OSC 52 support or a local clipboard tool.");
    } else if f.delivery[..] == "unverified" {
        finding(r, true, "clipboard.delivery-unverified", "Aster Code can't verify this clipboard route across the remote boundary",
            "Check whether the outer terminal accepts OSC 52.");
    }
    if f.newline[..] == "xterm_js" {
        finding(r, false, "terminal.newline-fallback", "Shift+Enter can't insert a newline in this xterm.js terminal",
            str("Use Alt+Enter to insert a newline in ", f.label[..], ". xterm.js sends Shift+Enter as Enter in this setup."));
    } else if f.newline[..] == "vte" {
        finding(r, false, "terminal.newline-fallback", "Shift+Enter can't insert a newline in this VTE terminal",
            str("Use Alt+Enter to insert a newline. This terminal reports VTE ", f.vte[..], ". Upgrade to VTE 0.82 or later to use Shift+Enter."));
    } else if f.newline.len > 0 {
        finding(r, false, "terminal.newline-fallback", "Shift+Enter can't insert a newline because the keyboard protocol is unavailable",
            "Use Alt+Enter to insert a newline. If your terminal supports the Kitty keyboard protocol, enable it and restart Aster Code.");
    }
    if f.ssh && f.name[..] == "iterm2" {
        finding(r, false, "terminal.iterm2-clipboard-permission", "iTerm2 may block OSC 52 clipboard access",
            "In iTerm2, open Settings → General → Selection and turn on “Applications in terminal may access clipboard.” Aster Code can't read this setting, so check it there if copies don't paste.");
    }
}

// Snapshot once when the panel opens. No clipboard access or terminal mode changes.
fn interactive_report() -> u8[>..] {
    let f = terminal_probe::collect();
    var r = Report { output: .Panel, .. };
    format(r.data, "Terminal: ", f.label[..], "\nMultiplexer: ", f.mux_label[..],
        "\nSSH: ", if f.ssh { "yes" } else { "no" },
        "\nNO_COLOR: ", if f.no_color { "set" } else { "unset" },
        "\nClipboard: ", f.delivery[..], " (route estimate)",
        "\nOSC 52: ", if f.osc { f.capability[..] } else { "off" },
        "\n\nFindings");
    findings(r, f);
    if r.issues + r.recommendations == 0 { r.data.append("\nNo issues detected."); }
    return str(r.data[..]);
}

fn probe(r: Report&, name: const u8[:]) {
    if r.output == .Json {
        if r.probes > 0 { r.data.push(','); }
        format(r.data, "{\"probe\":", value::quoted(name)[..], ",\"status\":\"unavailable\",\"message\":null}");
    } else if name != "runtime.xtversion" && name != "terminal.color" && name != "wayland.data-control" {
        row(name, "unavailable", "?");
    }
    r.probes++;
}

fn notes(r: Report&, f: const terminal_probe::Facts&) {
    if r.output == .Json { r.data.append("],\"probeNotes\":["); }
    else { print("\nChecks not completed"); }
    if f.tmux {
        for name in ["tmux.version", "tmux.extended-keys", "tmux.set-clipboard", "tmux.allow-passthrough-support", "tmux.control-mode", "tmux.client-features"] {
            probe(r, name);
        }
    }
    if f.display[..] == "wayland" { probe(r, "wayland.data-control"); }
    probe(r, "runtime.fullscreen-active");
    probe(r, "runtime.kitty-flags-pushed");
    probe(r, "runtime.xtversion");
    if !f.no_color { probe(r, "terminal.color"); }
    if r.output == .Json {
        format(r.data, "],\"counts\":{\"issues\":", r.issues, ",\"recommendations\":", r.recommendations, ",\"probeNotes\":", r.probes, "}}");
        print(r.data[..]);
    } else {
        print("\nNeeds a running session\n  Some checks only run in Aster Code. Start Aster Code and run /doctor.\n");
        print(r.issues, if r.issues == 1 { " issue, " } else { " issues, " }, r.recommendations,
            if r.recommendations == 1 { " recommendation" } else { " recommendations" });
    }
}
