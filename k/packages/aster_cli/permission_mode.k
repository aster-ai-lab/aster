// Follow Aster's managed permission pins before a request reaches ACP.
namespace posture;
import std;
import os;
import toml;
import .plugin_config;
import aster_acp_client.policy;
import text.unicode;
import aster_core.config_paths;
import aster_core.store_files;

struct Policy {
    bypass: bool = true,
    auto: bool = true,
}

fn read_policy(policy: Policy&, source: const u8[:], required: bool) -> bool {
    var doc = toml::Doc { .. };
    if !unicode::valid_utf8(source) || pluginprefs::parse(source, doc) < 0 { return false; }
    let enabled, valid = toml::get_bool(doc, "auto_mode.enabled");
    if valid { policy.auto = enabled; }
    if required {
        let pin, set = toml::get_bool(doc, "ui.disable_bypass_permissions_mode");
        let legacy, present = toml::get_bool(doc, "ui.yolo");
        if (set && pin) || (present && !legacy) { policy.bypass = false; }
    }
    return true;
}

fn layer(policy: Policy&, file: const u8[:], required: bool) {
    if stat_kind(file, false) == 0 { return; }
    var source: u8[>..] = [];
    if !store::read_bounded(file, 1048576, source) || !read_policy(policy, source, required) {
        if required { policy.bypass = false; }
        policy.auto = false;
    }
}

fn resolve() -> Policy {
    var policy = Policy { .. };
    let home = store::product_home();
    layer(policy, config::join_path(home, "config.toml"), false);
    var flag: u8[>..] = [];
    if env("GROK_AUTO_PERMISSION_MODE", flag) {
        to_lower(flag[..]);
        if flag[..] == "0" || flag[..] == "false" || flag[..] == "off" { policy.auto = false; }
        if flag[..] == "1" || flag[..] == "true" || flag[..] == "on" { policy.auto = true; }
    }
    layer(policy, config::join_path(home, "requirements.toml"), true);
    var platform: u8[>..] = [];
    if host_os(platform) && platform[..] != "windows" {
        layer(policy, "/etc/grok/requirements.toml", true);
    }
    return policy;
}

fn allowed(policy: Policy, mode: const u8[:]) -> bool {
    if mode == "dontAsk" { return true; }
    if mode == "acceptEdits" { return policy.auto; }
    let code = if mode == "default" { 0 } else if mode == "plan" { 1 }
        else if mode == "auto" { 2 } else if mode == "yolo" { 3 } else { -1 };
    return tuipolicy::mode_allowed(code, policy.auto, policy.bypass);
}

fn cycle(policy: Policy, current: const u8[:]) -> const u8[:] {
    if current == "yolo" { return "default"; }
    if current != "auto" && policy.auto { return "auto"; }
    if policy.bypass { return "yolo"; }
    return "default";
}

fn label(mode: const u8[:]) -> const u8[:] {
    if mode == "acceptEdits" { return "Accept edits"; }
    if mode == "dontAsk" { return "Don't ask"; }
    if mode == "plan" { return "Plan"; }
    if mode == "yolo" { return "YOLO"; }
    if mode == "auto" { return "Auto"; }
    return "Normal";
}
