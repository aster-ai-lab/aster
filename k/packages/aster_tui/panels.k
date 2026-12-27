namespace tui;
import std;
import json;
import aster_json;

fn append_plan(text: u8[>..]&, entries: json::Node?) -> bool {
    if !value::is_array(entries) { return false; }
    guard entries else { return false; }
    json::each(entries) { step =>
        let content = value::text(step, "content");
        let special = value::text(json::member(step, "_meta"), "asterStatus");
        let state = if special == "cancelled" || special == "failed" || special == "skipped" { special }
            else { value::text(step, "status") };
        if content.len == 0 || state.len == 0 { return false; }
        if text.len > 0 { text.push('\n'); }
        format(text, "[", state, "] ", content);
    }
    return true;
}

fn plan_text(update: json::Node?) -> u8[>..] {
    var text: u8[>..] = [];
    if !append_plan(text, json::member(update, "entries")) {
        text.clear();
        text.append("Plan unavailable.");
    }
    return text;
}

fn context_text(packet: json::Node?) -> u8[>..] {
    let session = json::member(json::member(packet, "result"), "result");
    let info = json::member(session, "context");
    let total = value::number(info, "total", -1);
    let used = value::number(info, "used", -1);
    let free = value::number(info, "freeTokens", -1);
    let turns = value::number(info, "turnCount", -1);
    let percent = value::number(info, "usagePct", -1);
    let measured, valid = json::as_bool(json::member(info, "usageAvailable"));
    if !valid || total <= 0 || used < 0 || free != max(0, total - used) || turns < 0 || percent < 0 || percent > 100 {
        return str("Context usage unavailable.");
    }
    var text = str("Context window   ", total, " tokens\nTurns            ", turns, "\n\n");
    if measured { format(text, "Latest prompt    ", used, " / ", total, " tokens (", percent, "%)\n", free, " free tokens"); }
    else { text.append("No measured prompt usage yet."); }
    return text;
}

fn tutorial_text() -> u8[>..] {
    return str("1  Start a task\n",
        "   Describe the result you need and how to check it. Include relevant paths.\n",
        "   Example   Find where the CLI loads settings and explain the order.\n\n",
        "2  Steer a running task\n",
        "   Send a follow-up to queue it. Use /queue to inspect pending work.\n",
        "   Ctrl+Enter delivers a follow-up now. Ctrl+c clears your draft first.\n\n",
        "3  Review changes\n",
        "   Read each permission request. Use the arrow keys to choose and Enter to confirm.\n",
        "   Esc dismisses a request. Use /view-plan to review progress.\n\n",
        "4  Return later\n",
        "   Copy the ID from /session-info. Use aster --resume ID in the same directory.\n",
        "   Try /docs for more guides or /help for the command list.");
}

fn guide_text(topic: const u8[:]) -> u8[>..] {
    if topic == "web" {
        return str("Aster project documentation\nhttps://github.com/aster-ai-lab/aster/blob/main/k/README.md\n",
            "https://github.com/aster-ai-lab/aster#readme");
    }
    let names: const u8[:][4] = ["sessions", "editing", "queue", "terminal"];
    let bodies: const u8[:][4] = [
        "Use /session-info to copy the current session ID. Start a fresh chat with /new.\nRun aster --resume ID from the same directory to reopen a previous session.",
        "Use Ctrl+a and Ctrl+e to move to the ends of a line. Ctrl+u cuts to the start and Ctrl+y pastes.\nUse /multiline to type multiple lines with Enter and submit with Shift+Enter.",
        "Send a follow-up while Aster is working to queue it. Use /queue to check the list.\nPress Up with an empty draft to select a queued prompt. Ctrl+Enter sends immediately.",
        "Run /doctor to check the terminal. Use /minimal for native scrollback or /full to return to fullscreen.\nUse /toggle-mouse-reporting to switch between terminal selection and mouse events."
    ];
    var text: u8[>..] = [];
    if topic.len == 0 { text.append("Use /docs <topic> to read one guide or /docs web for links.\n"); }
    for name, i in names {
        if topic.len == 0 || find(name, topic) >= 0 {
            format(text, "\n/docs ", name, "\n", bodies[i], "\n");
        }
    }
    if text.len == 0 { text.append("No matching guide. Try sessions, editing, queue, terminal or web."); }
    return text;
}

fn release_text(version: const u8[:]) -> u8[>..] {
    return str("Aster CLI ", version, "\n\n",
        "Interactive K terminal\n",
        "  Queue follow-ups during a turn and inspect them with /queue.\n",
        "  Switch input and transcript layouts with /multiline, /compact-mode and /timeline.\n",
        "  Check terminal capabilities with /doctor and open offline guides with /docs.\n\n",
        "Session tools\n",
        "  Review context usage with /context and the active checklist with /view-plan.\n",
        "  List tasks and memory with /tasks and /memory.");
}

// Only typed turn metadata may add a verification or forced-stop line.
// The ordinary narrative case is silent.
fn turn_outcome(data: json::Node?) -> u8[>..] {
    let terminal = value::text(data, "terminal");
    let status = value::text(data, "status");
    if terminal != "narrative" && terminal != "verified" && terminal != "unverified" &&
       terminal != "waived" && terminal != "distinct" { return []; }
    if status != "passed" && status != "failed" && status != "skipped" && status != "needsreview" { return []; }
    let required = if json::member(data, "requiredChecks") { value::number(data, "requiredChecks", -1) } else { 0 };
    let failed = if json::member(data, "failedChecks") { value::number(data, "failedChecks", -1) } else { 0 };
    if required < 0 || required > 4294967295 || failed < 0 || failed > 4294967295 { return []; }
    let forced = json::member(data, "forced");
    if forced {
        match forced.val {
            Null => {},
            Str text => {
                if text.s == "tool_budget" { return str("stopped: tool budget reached"); }
                if text.s == "read_only_evidence" { return str("stopped: read-only evidence limit"); }
                if text.s == "response_truncated" { return str("stopped: answer truncated (length limit)"); }
                return [];
            },
            _ => { return []; },
        }
    }
    if terminal == "narrative" { return []; }
    var line: u8[>..] = [];
    if terminal == "verified" {
        line.append("verified ✓");
        if required > 0 { format(line, " (", required, if required == 1 { " check)" } else { " checks)" }); }
    } else if terminal == "distinct" { line.append("closed on split digests"); }
    else { line.append(terminal); }
    if failed > 0 { format(line, " · ", failed, " failed"); }
    else if status == "needsreview" { line.append(" · needs review"); }
    return line;
}
