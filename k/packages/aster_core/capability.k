// Controls come only from the selected provider's trusted ACL or its own
// model catalog. The default is distinct from sending a reasoning override.
namespace config;
import std;
import json;
import crypto;
import .acl;
import .value;

struct Control {
    mode: u8[..32] = "",
    levels: u8[..128] = "",
    preferred: u8[..16] = "",
    reported: bool = false,
}

fn effort_budget(level: const u8[:]) -> i64 {
    if level == "none" { return 1024; }
    if level == "minimal" { return 1536; }
    if level == "low" { return 2048; }
    if level == "medium" { return 8192; }
    if level == "high" { return 16384; }
    if level == "xhigh" { return 32768; }
    if level == "max" || level == "ultracode" { return 65536; }
    return 0;
}

fn description(level: const u8[:]) -> const u8[:] {
    if level == "low" { return "Faster, lighter reasoning"; }
    if level == "medium" { return "Balanced reasoning"; }
    if level == "high" { return "Heavy reasoning"; }
    if level == "xhigh" { return "Extended reasoning"; }
    if level == "max" { return "Maximum reasoning"; }
    return "Reasoning effort";
}

fn set_effort(selected: u8[..16]&, level: const u8[:]) -> bool {
    if level != "default" && effort_budget(level) == 0 { return false; }
    selected.clear();
    if level != "default" { selected.append(level); }
    return true;
}

fn effort_meta(selected: u8[..16]&, meta: json::Node?) -> bool {
    let field = json::member(meta, "reasoningEffort");
    if !field || value::encode(field)[..] == "null" { return true; }
    let token = value::text(meta, "reasoningEffort");
    if token != "default" && trim(token) == "default" { return false; }
    return set_effort(selected, trim(token));
}

// Only explicit, supported overrides may be introduced by a switch. An
// inherited selection falls back to the new provider's default if needed.
fn switch_effort(selected: u8[..16]&, meta: json::Node?, control: const Control&, model: const u8[:]) -> u8[>..] {
    var next = copy(selected);
    if !effort_meta(next, meta) {
        return str("Unsupported reasoning effort; expected default, none, minimal, low, medium, high, xhigh, max or ultracode.");
    }
    let field = json::member(meta, "reasoningEffort");
    if next.len > 0 && !supports(control, next) {
        if field && value::encode(field)[..] != "null" {
            return str("model ", model, " does not offer reasoning effort ", next[..]);
        }
        next.clear();
    }
    selected = next;
    return [];
}

fn authorities() -> const u8[:] {
    return "sandbox providers verification_contract goal_control search sessions_dir memory_dir memoryDir user_instructions_dir userInstructionsDir global_instructions_dir globalInstructionsDir storage_backend storage_url os import_accounts workspace_retrieval tool_presentation";
}

fn authority_key(name: const u8[:]) -> i64 {
    var flag: i64 = 1;
    for item in split(authorities(), ' ') {
        if name == item { return flag; }
        flag *= 2;
    }
    return 0;
}

fn withheld_blocks(bits: i64) -> u8[>..] {
    var result = str("[");
    var flag: i64 = 1;
    for item in split(authorities(), ' ') {
        if (bits & flag) != 0 {
            if result.len > 1 { result.push(','); }
            json::format_string(result, item);
        }
        flag *= 2;
    }
    result.push(']');
    return result;
}

// Canonical id, stage and comma-separated aliases in byte order. The
// registry is versioned separately from the provider's capabilities.
fn registry() -> const u8[:] {
    return "acp.wire_surface_v1|stable|acp_schema_gate\ncompaction.ledger|stable|compact_budget_ledger\neffect.rollout_bounds|stable|rollout_byte_cap\npermissions.self_test|stable|execpolicy_self_test\nsandbox.permission_profile|stable|\ntools.parallel_task|removed|parallel_task\ntools.patch_codes|experimental|verified_patch";
}

fn feature_meta(out: u8[>..]&) {
    var hash: u8[>..] = [];
    crypto::sha256_hex(registry(), hash);
    format(out, ",\"featureSwitchRegistryDigest\":\"sha256:", hash[..], "\"");
    var switches = str("{");
    var stages = str("{");
    for row in split(registry(), '\n') {
        let id, rest, _ = split_once(row, '|');
        let stage, _, _ = split_once(rest, '|');
        if switches.len > 1 { switches.push(','); stages.push(','); }
        format(switches, "\"", id, "\":", stage != "removed");
        format(stages, "\"", id, "\":\"", stage, "\"");
    }
    format(out, ",\"featureSwitches\":", switches[..], "},\"featureSwitchStages\":", stages[..], "}");
}

fn supports(control: const Control&, level: const u8[:]) -> bool {
    if effort_budget(level) == 0 { return false; }
    for item in split(control.levels[..], ' ') { if item == level { return true; } }
    return false;
}

fn add_level(control: Control&, level: const u8[:]) -> bool {
    if effort_budget(level) == 0 { return false; }
    if !supports(control, level) {
        if control.levels.len + level.len + 1 > control.levels.cap { return false; }
        if control.levels.len > 0 { control.levels.push(' '); }
        control.levels.append(level);
    }
    return true;
}

fn read_control(input: acl::Scanner&, control: Control&) -> bool {
    if acl::next(input).tag != '{' { return false; }
    loop {
        let key = acl::next(input);
        if key.tag == '}' { break; }
        if key.tag == ',' { continue; }
        if key.tag != 'w' || acl::next(input).tag != '=' { return false; }
        if key.raw == "levels" {
            if acl::next(input).tag != '[' { return false; }
            loop {
                let item = acl::next(input);
                if item.tag == ']' { break; }
                if item.tag == ',' { continue; }
                var name: u8[>..] = [];
                if !acl::string_value(item, name) || !add_level(control, name) { return false; }
            }
        } else {
            var field: u8[>..] = [];
            if !acl::scalar(input, false, field) { return false; }
            if key.raw == "mode" {
                if field.len > control.mode.cap || control.mode.len != 0 { return false; }
                control.mode.append(field[..]);
            }
            if key.raw == "default_level" && !set_effort(control.preferred, field) { return false; }
        }
    }
    return control.preferred.len == 0 || supports(control, control.preferred);
}

fn reported_control(node: json::Node?, out: Control&) -> bool {
    let effort = json::member(node, "effort");
    var levels = json::member(effort, "supported_levels");
    if !levels { levels .= json::member(node, "supported_reasoning_efforts"); }
    guard levels else { return false; }
    if !value::is_array(levels) { return false; }
    json::each(levels) { item =>
        let name, valid = json::as_string(item);
        let level = if valid { name } else { value::text(item, "effort") };
        if effort_budget(level) > 0 && !add_level(out, level) { return false; }
    }
    if out.levels.len == 0 { return false; }
    var fallback = value::text(effort, "default_level");
    if fallback.len == 0 { fallback = value::text(node, "default_reasoning_effort"); }
    if supports(out, fallback) { out.preferred.append(fallback); }
    out.mode.append("effort");
    out.reported = true;
    return true;
}

fn control_meta(out: u8[>..]&, ctrl: const Control&, status: i64, context: i64, reported: bool, image: bool, effort: const u8[:], cred_source: const u8[:] = "", host: const u8[:] = "") {
    let state = if status == 1 { "loading" } else if status == 2 { "ready" } else if status == 3 { "unreported" } else if status == 4 { "unavailable" } else { "unqueried" };
    let source = if ctrl.reported { "provider" } else if ctrl.mode[..] == "preset" { "account" } else { "declared" };
    let window = if reported { "provider" } else if context > 0 { "configured" } else { "unknown" };
    format(out, "{\"capabilitiesStatus\":\"", state, "\",\"contextWindowSource\":\"", window, "\",\"contextWindowKnown\":", context > 0);
    if cred_source.len > 0 { format(out, ",\"credentialSource\":", value::quoted(cred_source)[..]); }
    if host.len > 0 { format(out, ",\"serviceHost\":", value::quoted(host)[..]); }
    if context > 0 { format(out, ",\"totalContextTokens\":", context); }
    if image { out.append(",\"acceptsImages\":true"); }
    format(out, ",\"supportsReasoningEffort\":", ctrl.levels.len > 0, ",\"reasoningControlKnown\":", ctrl.mode.len > 0 && ctrl.mode[..] != "unknown");
    if ctrl.mode.len > 0 { format(out, ",\"reasoningControl\":", value::quoted(ctrl.mode)[..], ",\"reasoningSource\":\"", source, "\""); }
    if supports(ctrl, effort) { format(out, ",\"reasoningEffort\":", value::quoted(effort)[..]); }
    if ctrl.preferred.len != 0 { format(out, ",\"defaultReasoningEffort\":", value::quoted(ctrl.preferred)[..], ",\"defaultReasoningEffortSource\":\"", source, "\""); }
    out.append(",\"reasoningEffortReset\":true,\"reasoningEfforts\":[");
    var sep = false;
    for level in split(ctrl.levels[..], ' ') {
        if level.len == 0 { continue; }
        if sep { out.push(','); }
        sep = true;
        let q = value::quoted(level);
        format(out, "{\"value\":", q[..], ",\"id\":", q[..], ",\"label\":", q[..], ",\"description\":", value::quoted(description(level))[..], "}");
    }
    out.append("]}");
}
