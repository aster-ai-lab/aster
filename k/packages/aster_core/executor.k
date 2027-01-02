namespace tools;
import std;
import os;
import json;
import sync;
import .turn;
import .governance;
import .policy;
import .workspace;
import .stream;
import .approvals;
import .permission_rules;
import .process;
import .mcp;
import aster_packages;
import .retrieval;
import .wiki;
import .host_search;
import .lsp;
import .git_tool;
import .web_tool;
import .images;
import .checklist;
import .measure;
import .office_tool;
import .plugins;
import .listing;
import .artifacts;
import .artifact_view;

fn shell(run: const agent::Run&, args: json::Node?, out: u8[>..]&, exit_status: i64&, child: sync::CancelToken = sync::CancelToken { .. }, call_id: const u8[:] = "") -> bool {
    if !artifact_view::valid_intent(args, out) { return false; }
    let permissions = value::text(args, "sandbox_permissions");
    if permissions == "request_network_grant" {
        // The direct host runner has no isolated network namespace. This
        // operation is allowed only after an explicit, non-reusable prompt.
        let grant = json::member(args, "network_grant");
        let host = value::text(grant, "host");
        let port = if json::member(grant, "port") { value::number(grant, "port", -1) } else { 443 };
        if call_id.len == 0 || run.unattended || host.len == 0 || host.len > 253 || port < 1 || port > 65535 ||
            !value::fields(grant, " host port ") {
            out.append("A network grant requires one exact host and an interactive authorization");
            return false;
        }
        for c in host {
            if !ascii::is_alnum(c) && c != '.' && c != '-' && c != ':' {
                out.append("A network grant requires one exact host");
                return false;
            }
        }
    } else if permissions == "require_escalated" {
        if trim(value::text(args, "justification")).len == 0 {
            out.append("justification is required when sandbox_permissions is require_escalated"); return false;
        }
    } else if json::member(args, "sandbox_permissions") && permissions != "use_default" {
        out.append("unsupported sandbox_permissions value"); return false;
    }
    let command = value::text(args, "command");
    if command.len == 0 || command.len > 65536 || contains(command, 0) { out.append("Invalid shell command"); return false; }
    let timeout = clamp(value::number(args, "timeout", 120000), 1, 600000);
    let argv = process::command_line(command);
    var raw: u8[>..] = [];
    var errors: u8[>..] = [];
    let code = process::run(argv, run.workspace, "\n", timeout, 1048576,
        if sync::cancel_token_valid(child) { child } else { run.cancel }, raw, errors, run.owner, call_id, "", true);
    if code == process::TIMED_OUT || code == process::CANCELLED {
        exit_status = code;
        out.append(if code == process::CANCELLED { "Command cancelled" } else { "Command timed out" });
        return false;
    }
    if code < 0 { out.append("Command output unavailable or exceeds 1 MiB"); return false; }
    exit_status = code;
    each_utf8(raw[..]) { cp => push_utf8(out, cp); }
    each_utf8(errors[..]) { cp => push_utf8(out, cp); }
    artifact_view::filter(run, "bash", trim(value::text(args, "intent")), out);
    return code == 0;
}

// Cancellation or timeout is returned only after a successful owned stop.
// The final filesystem observation must survive cancellation of that command.
// Keep observing errors and unsettled external operations conservative.
fn settled_shell(name: const u8[:], status: i64) -> bool {
    if name != "bash" { return false; }
    if status >= 0 { return true; }
    return status == process::CANCELLED || status == process::TIMED_OUT;
}

fn action(name: const u8[:]) -> i64 {
    if name == "Skill" || name == "batch" || name == "program" { return 2; }
    if name == "generate_object" || name == "draft_scheduled_task" { return 0; }
    if name == "kill_task" || name == "get_task_output" { return 2; }
    if name == "computer_use" { return 3; }
    if name == "office_file" { return 1; }
    if name == "office_read" || name == "output_check" { return 0; }
    if name == "code_symbols" || name == "code_navigation" || name == "code_diagnostics" { return 0; }
    if name == "read" || name == "ls" || name == "search" || name == "search_wiki" || name == "search_memory" || name == "studio_document_read" || name == "ask_user" || name == "ask_user_form" || name == "update_plan" || name == "scope_open" || name == "scope_close" || name == "scope_next" { return 0; }
    if name == "git" { return 2; }
    if name == "write" || name == "edit" || name == "patch" { return 1; }
    if name == "bash" || name == "background" || name == "task" { return 2; }
    if name == "download" || name == "web_search" || name == "web_fetch" || starts_with(name, "mcp__") || packages::task_name(name) { return 3; }
    return -1;
}

fn kind(name: const u8[:]) -> const u8[:] {
    if name == "bash" || name == "background" || name == "git" { return "execute"; }
    if starts_with(name, "mcp__") { return "other"; }
    if name == "write" || name == "edit" || name == "patch" || name == "office_file" { return "edit"; }
    if name == "download" || name == "web_fetch" { return "fetch"; }
    if starts_with(name, "code_") || name == "web_search" || name == "search" || name == "search_wiki" || name == "search_memory" { return "search"; }
    if name == "read" || name == "studio_document_read" || name == "office_read" { return "read"; }
    return "other";
}

fn denied(run: const agent::Run&, name: const u8[:], args: json::Node? = null) -> bool {
    return !permitted(run.host, name) || permissions::matches(run.denies, name, true, run.workspace, args) ||
        (run.client_workspace[..] != run.workspace[..] && permissions::matches(run.denies, name, true, run.client_workspace, args));
}

fn tool_access(mode: i64, action: i64, denied: bool, granted: bool, unattended: bool, review: bool) -> i64 {
    let consent = policy::automatic_grant(mode, unattended, review);
    return policy::access(mode, action, denied || (mode == 3 && review), consent || (granted && !review));
}

fn shell_review_denial(name: const u8[:], result: u8[>..]&) {
    format(result, "Shell command rejected: ", name,
        " requires interactive review for possible shell expansion or sensitive output. reason_code=needs_interactive_review; rule=shell_review; retryable=false; execution_started=false. ",
        "Unattended mode cannot approve this request. Use a bounded command or an interactive session.");
}

fn has_rule_line(rules: const u8[:], target: const u8[:]) -> bool {
    if target.len == 0 { return false; }
    for line in split(rules, '\n') { if line == target { return true; } }
    return false;
}

fn authorize(run: const agent::Run&, call: const model::Call&, raw: const u8[:], args: json::Node?, result: u8[>..]&, timeout_meta: u8[>..]&, declined: bool&, totals: agent::Usage&, expansion_review: bool = false, inline_code: bool = false) -> bool {
    let shell_review = expansion_review || inline_code;
    let name = call.name[..];
    if name == "computer_use" && (!run.host.computer || run.unattended || run.model.text_only) {
        result.append(if run.model.text_only { "No screen shared. Select a vision model. Do not try another tool." }
            else { "Desktop operation unavailable for this turn." });
        return false;
    }
    if (name == "office_file" || name == "office_read") && !run.host.office { result.append("Office tools were not admitted"); return false; }
    if name == "draft_scheduled_task" && (!run.host.scheduled_task_draft || run.unattended) {
        result.append("The host cannot review a task draft. Do not use an OS scheduler as a fallback.");
        return false;
    }
    if (name == "scope_open" || name == "scope_close" || name == "scope_next") && run.mode == 1 {
        result.append("Tool denied by the active policy");
        return false;
    }
    let execution = if name == "bash" || name == "background" { value::text(args, "sandbox_permissions") } else { "" };
    let network = execution == "request_network_grant";
    let escalate = execution == "require_escalated";
    let rule = if name == "bash" && !shell_review { approvals::eligible(raw) } else { str("") };
    // Session rules cover write/edit/office_file and MCP tools uniformly without
    // a special bitmask; bash prefix rules remain host-persisted ACL entries.
    let session_rule = (name == "write" || name == "edit" || name == "office_file" || starts_with(name, "mcp__")) &&
        !network && !escalate && !shell_review;
    let session_granted = session_rule &&
        (permissions::matches(run.session_rules, name, false, run.workspace, args) ||
         permissions::matches(totals.new_session_rules, name, false, run.workspace, args));
    let host_grant = policy::host_grant(run.direct, run.host_approval.len > 0,
        run.host_approval[..] == call.id[..], network, escalate);
    let grant = host_grant || (name == "computer_use" && run.host.local_approval) ||
        session_granted || permissions::matches(run.allows, name, false, run.workspace, args) ||
        (rule.len > 0 && approvals::check(run.workspace, rule, false));
    let installed = plugin::tool(run.surfaces, name) >= 0;
    if packages::task_name(name) && !installed {
        var ready = false;
        for task in run.runtime_tasks {
            if task.name == name { ready = packages::connected(task.port); }
        }
        if !ready || packages::argv(args).len == 0 {
            result.append("The host has no matching Runtime Task or its argument list is invalid.");
            return false;
        }
    }
    if installed && (!mcp::offered(run.remote, name) || !plugin::workspace_ok(run.plugins, run.workspace)) {
        result.append("Installed tool is unavailable in this workspace");
        return false;
    }
    let browser = name == "web_search" && webtool::browser_request(args, run.headless);
    let selected = run.headless.backend[..] == "moli" && run.headless.binary.len > 0;
    let proxied = if json::member(args, "proxy") { true } else { browser && run.headless.proxy.len > 0 };
    let web_read = policy::public_web(name == "web_search" || name == "web_fetch", browser, selected, run.headless.download, proxied);
    let routine = policy::routine_access(installed, web_read, name == "git" && gitops::automatic(args), network || escalate);
    let effect = if installed { 3 } else if routine { 0 } else { action(name) };
    let hard_denied = denied(run, name, args);
    // In interactive mode (including interactive YOLO), standalone inline
    // interpreter code still requests one-time approval. In unattended YOLO
    // (headless automation/CI/containers), admit it consistently with heredocs.
    let decision = if inline_code && !expansion_review {
        if run.unattended && run.mode == 3 && !hard_denied { 1 }
        else { policy::access(run.mode, 3, hard_denied || run.unattended, false) }
    } else { tool_access(run.mode, if network || shell_review { 3 } else { effect },
        hard_denied, grant && !network && !escalate && !shell_review, run.unattended, shell_review) };
    if decision < 0 {
        if inline_code && run.unattended && !hard_denied { format(result, name, " inline interpreter code requires one-time interactive approval. reason_code=needs_interactive_review; rule=inline_interpreter; retryable=false; execution_started=false."); }
        else if shell_review && !hard_denied { shell_review_denial(name, result); }
        else { result.append("Tool denied by the active policy"); }
        return false;
    }
    if !installed && name == "web_search" && !webtool::search_budget(args, result) { return false; }
    if decision == 1 { return !sync::cancel_token_is_canceled(run.cancel); }
    if run.unattended {
        if shell_review && !hard_denied { shell_review_denial(name, result); }
        else { result.append("Tool requires interactive approval"); }
        return false;
    }
    if !agent::preflight(run, governance::PERMISSION_REQUEST, name, raw, run.cancel, result) {
        declined = true;
        return false;
    }
    if starts_with(name, "mcp__") && !mcp::offered(run.remote, name) { result.append("MCP tool is unavailable"); return false; }
    let title = if network { str(name, " (network grant)") }
        else if inline_code { str(name, " (review inline interpreter code on host)") }
        else if shell_review { str(name, " (review possible sensitive output or shell expansion)") }
        else if escalate { str(name, " (host)") } else { str(name) };
    let reason = if network { "Needs approval (the command runs on the host without sandbox isolation, which cannot limit network access to the requested origin)" } else if name == "computer_use" { "Needs approval (share the display with the model or request a desktop input)" } else if installed { "Needs approval (run an installed plugin executable on this host)" } else if browser { "Needs approval (prepare and run Moli to render public search results)" } else if name == "download" || name == "web_fetch" || name == "web_search" { "Needs approval (send a request to a public web service)" } else if packages::task_name(name) { "Needs approval (invoke the host Runtime Task for this package generation)" } else if name == "get_task_output" { "Needs approval (inspect child task output)" } else if name == "program" { "Needs approval (run JavaScript with access to the listed tools)" } else if name == "batch" { "Needs approval (run a group of tool calls)" } else if name == "kill_task" { "Needs approval (cancel a child task)" } else if name == "task" { "Needs approval (delegate a child task)" } else if starts_with(name, "mcp__") { "Needs approval (run a connected MCP tool)" } else if name == "bash" || name == "background" || name == "git" { "Needs approval (run command on host without sandbox)" } else { "Needs approval (modify workspace files)" };
    var params = str("{\"sessionId\":\"", run.session[..], "\",\"toolCall\":{\"toolCallId\":", value::quoted(call.id)[..], ",\"title\":", value::quoted(title)[..], ",\"kind\":\"", kind(name), "\",\"status\":\"pending\",\"rawInput\":", raw, ",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":", value::quoted(str(reason, "\n", raw))[..], "}}]},\"options\":[");
    let label = if network { "Yes, allow this network origin" } else if escalate { "Yes, run on host" } else { "Yes, proceed" };
    format(params, "{\"optionId\":\"allow-once\",\"kind\":\"allow_once\",\"name\":\"", label, "\"},");
    if rule.len > 0 {
        let label = str("Always allow `", rule[..], "` on this host for this workspace");
        format(params, "{\"optionId\":\"allow-always\",\"kind\":\"allow_always\",\"name\":", value::quoted(label)[..], "},");
    } else if session_rule {
        format(params, "{\"optionId\":\"allow-always\",\"kind\":\"allow_always\",\"name\":\"Yes, and always allow ", name, " in this session\"},");
    }
    params.append("""{"optionId":"reject-once","kind":"reject_once","name":"No"}""");
    params.append("],\"_meta\":{");
    if inline_code { params.append("\"aster/explicitReview\":true,"); }
    params.append("\"aster/confirmationTimeout\":{\"timeoutSecs\":");
    if run.confirmation_sec == 0 { params.append("null"); }
    else { format(params, run.confirmation_sec); }
    format(params, ",\"neverExpires\":", run.confirmation_sec == 0, "}}}");
    var answer: u8[>..] = [];
    let started = clock_ns();
    let received = agent::request(run, "session/request_permission", params, run.confirmation_sec, answer, run.track_approvals);
    if !received {
        if run.confirmation_sec > 0 && !sync::cancel_token_is_canceled(run.cancel) &&
           (clock_ns() - started) / 1000000000 >= run.confirmation_sec {
            format(result, "Permission request timed out after ", run.confirmation_sec, if run.confirmation_sec == 1 { " second" } else { " seconds" });
            format(timeout_meta, "{\"toolCallId\":", value::quoted(call.id)[..], ",\"toolName\":", value::quoted(name)[..], ",\"timeoutSecs\":", run.confirmation_sec, ",\"reason\":\"permission_timeout\",\"message\":", value::quoted(result)[..], "}");
        } else { result.append("Permission request cancelled or rejected"); }
        return false;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(answer, nodes, decoded);
    let outcome = json::member(root, "outcome");
    let selected = value::text(outcome, "outcome") == "selected";
    let always = selected && value::text(outcome, "optionId") == "allow-always";
    let persist = policy::remember(received && err.len == 0, rule.len > 0, always, denied(run, name, args), run.mode == 1, sync::cancel_token_is_canceled(run.cancel));
    let local = policy::remember(received && err.len == 0, session_rule, always, denied(run, name, args), run.mode == 1, sync::cancel_token_is_canceled(run.cancel));
    let allow = local || persist || (selected && value::text(outcome, "optionId") == "allow-once");
    if selected && value::text(outcome, "optionId") == "reject-circuit" {
        result.append("Approval paused after three consecutive timeouts. Send a new prompt to resume approvals.");
        declined = true;
        return false;
    }
    if run.track_approvals && err.len == 0 && !sync::cancel_token_is_canceled(run.cancel) &&
        (allow || (selected && value::text(outcome, "optionId") == "reject-once")) {
        agent::post(agent::Event { kind: agent::APPROVAL_ANSWERED, owner: run.owner, .. });
    }
    if !policy::permission_reply(err.len == 0, received, sync::cancel_token_is_canceled(run.cancel), allow) {
        declined = selected && starts_with(value::text(outcome, "optionId"), "reject-");
        result.append("User declined the tool call");
        return false;
    }
    if local && totals.new_session_rules.len + name.len + 1 <= totals.new_session_rules.cap &&
       !has_rule_line(run.session_rules, name) && !has_rule_line(totals.new_session_rules, name) {
        totals.new_session_rules.append(name);
        totals.new_session_rules.push('\n');
    }
    if persist && !approvals::check(run.workspace, rule, true) {
        result.append("The reusable approval could not be saved securely.");
        return false;
    }
    return !sync::cancel_token_is_canceled(run.cancel);
}

// Only validate the draft. The local scheduler owns timezone, cron semantics and persistence.
fn valid_task_draft(args: json::Node?) -> bool {
    if !value::fields(args, " title prompt repeat expression remainingRuns ") { return false; }
    let title = value::text(args, "title");
    let prompt = value::text(args, "prompt");
    let rule = value::text(args, "expression");
    let repeat = value::text(args, "repeat");
    if json::member(args, "remainingRuns") {
        let count = value::number(args, "remainingRuns");
        if repeat == "once" || count < 1 || count > 525600 { return false; }
    }
    if trim(title).len == 0 || title.len > 512 || trim(prompt).len == 0 || prompt.len > 32768 ||
       rule.len == 0 || rule.len > 128 { return false; }
    if repeat == "once" {
        if rule.len != 16 || rule[10] != 'T' || rule[13] != ':' || measure::ordinal(rule[..10]) < 0 { return false; }
        for i in [11, 12, 14, 15] { if rule[i] < '0' || rule[i] > '9' { return false; } }
        let h, _ = parse_int(rule[11..13]);
        let m, _ = parse_int(rule[14..]);
        return h < 24 && m < 60;
    }
    if repeat == "interval" {
        for ch in rule { if ch < '0' || ch > '9' { return false; } }
        let minutes, ok = parse_int(rule);
        return ok && minutes > 0 && minutes <= 525600;
    }
    if repeat != "cron" { return false; }
    var count = 0;
    for part in split(rule, ' ') {
        if part.len == 0 { return false; }
        for ch in part { if !contains("0123456789*,-/", ch) { return false; } }
        count++;
    }
    return count == 5;
}

fn invoke(run: const agent::Run&, name: const u8[:], args: json::Node?, out: u8[>..]&, dir: const u8[:], photos: images::Batch&, details: u8[>..]&) -> bool {
    if sync::cancel_token_is_canceled(run.cancel) { return false; }
    if name == "draft_scheduled_task" {
        if !run.host.scheduled_task_draft || run.unattended || !valid_task_draft(args) {
            out.append("Task draft unavailable or invalid. Nothing was scheduled. Do not use an OS scheduler.");
            return false;
        }
        out.append("Draft ready for review. Nothing is scheduled until the user opens the draft and saves it in the app. Each run starts a new chat. To pause or delete it, open Tasks, select the task and choose Pause or Delete. Do not create another task or use an OS scheduler.");
        return true;
    }
    for item in run.surfaces {
        if item.kind == "tool" && item.name == name {
            return mcp::offered(run.remote, name) && plugin::execute(run.plugins, run.workspace, item, value::encode(args), run.cancel, out);
        }
    }
    if name == "office_read" { return documents::read(run, args, out); }
    if name == "output_check" {
        var result: u8[>..] = [];
        if !measure::evaluate(run, args, result) || result.len > 1048576 { out.append("Invalid output_check arguments or result exceeds 1 MiB"); return false; }
        out.append(result[..]);
        return true;
    }
    if name == "update_plan" { return checklist::replace(run, args, out); }
    if name == "web_search" { return webtool::search(args, run.cancel, out, details, run.headless, run.circuit); }
    if name == "web_fetch" {
        if !artifact_view::valid_intent(args, out) || !webtool::fetch(args, run.cancel, out, details) { return false; }
        artifact_view::filter(run, name, trim(value::text(args, "intent")), out);
        return true;
    }
    let requested = value::text(args, if name == "read" { "file_path" } else { "path" });
    if (name == "read" || name == "search") && artifacts::address(requested) {
        if denied(run, "read", args) || permissions::restricted(run.denies, "read") {
            out.append("Artifact access restricted by file access rules");
            return false;
        }
        if name == "read" { return artifact_view::read(run, requested, args, out); }
        return artifact_view::search(run, requested, args, out);
    }
    if name == "code_symbols" || name == "code_navigation" || name == "code_diagnostics" {
        if permissions::restricted(run.denies, "read") { out.append("Code intelligence restricted by file access rules"); return false; }
        let file = value::text(args, "path");
        var full: u8[>..] = [];
        if json::member(args, "path") && (trim(file).len == 0 || !resolve_for(run, file, false, full) || stat_kind(full, false) != 1) {
            out.append("Invalid source file path"); return false;
        }
        if !intelligence::query(run.workspace, full, name, args, run.cancel, out) { return false; }
        details.append(out[..]);
        return true;
    }
    if name == "read" || (name == "studio_document_read" && run.client_read) {
        return read_text(run, args, name == "studio_document_read", out, dir, photos, details);
    }
    if name == "search_wiki" || name == "search_memory" {
        if run.search.id == 0 || denied(run, "read") ||
            (name == "search_wiki" && denied(run, "open_local_asset")) { out.append("Permission denied"); return false; }
        return host_search::invoke(run, args, name == "search_memory", out);
    }
    if name == "search" && (value::text(args, "mode") == "hybrid" || value::text(args, "mode") == "semantic" || value::text(args, "mode") == "bm25") {
        if permissions::restricted(run.denies, "read") { out.append("Index search restricted by file access rules"); return false; }
        return retrieval::invoke(run, args, out);
    }
    if name == "ls" || name == "search" { return listing::list(run, args, name == "search", out); }
    if packages::task_name(name) {
        for task in run.runtime_tasks {
            if task.name == name { return packages::dispatch_task(task, run.session, args, run.cancel, out, details); }
        }
        out.append("Runtime Task unavailable");
        return false;
    }
    if starts_with(name, "mcp__") { return mcp::invoke(run.workspace, run.connectors, run.remote, name, args, run.cancel, out); }
    out.append("Unknown or unavailable tool");
    return false;
}
