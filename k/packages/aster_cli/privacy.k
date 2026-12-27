namespace privacy;
import std;
import json;
import aster_json;
import .host_service;

enum Access { Unavailable, SignIn, Admin, Zdr, Editable }

struct Preference {
    access: Access = .Unavailable,
    opt_out: bool = true,
    choosing: bool = false,
    selected: bool = true,
    notice: u8[..128] = "",
}

fn profile(data: const u8[:]) -> Preference {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let user, err = json::parse(data, nodes, strings);
    var pref = Preference { .. };
    if err.len != 0 || trim(value::text(user, "userId")).len == 0 { return pref; }
    let reasons = json::member(user, "teamBlockedReasons");
    if reasons {
        if !value::is_array(reasons) { return pref; }
        json::each(reasons) { item =>
            let reason, ok = json::as_string(item);
            if !ok { return pref; }
            if reason == "BLOCKED_REASON_NO_LOGS" || reason == "BLOCKED_REASON_NO_LOGS_MODERATED" {
                pref.access = .Zdr;
                return pref;
            }
        }
    }
    let sharing = json::member(user, "codingDataRetentionOptOut");
    if sharing {
        let opt_out, known = json::as_bool(sharing);
        if !known { return pref; }
        pref.opt_out = opt_out;
    }
    pref.selected = pref.opt_out;
    let team = value::text(user, "principalType") == "Team";
    let team_id = value::text(user, "teamId");
    if team && team_id.len == 0 { return pref; }
    let admin = json::member(user, "canAdministerTeam");
    if admin {
        match admin.val {
            Bool status => {
                if team && !status.v {
                    pref.access = .Admin;
                    return pref;
                }
            },
            Null => {},
            _ => { return pref; },
        }
    }
    // This advisory capability can be absent. The service authorizes the PUT.
    pref.access = .Editable;
    return pref;
}

fn fetch() -> Preference {
    var reply: u8[>..] = [];
    let status = host_service::exchange("GET", "/user", "", reply);
    if status == 0 || status == 401 { return Preference { access: Access.SignIn, .. }; }
    if status != 200 { return Preference { .. }; }
    return profile(reply);
}

fn apply(pref: Preference&) {
    if pref.access != .Editable || !pref.choosing { return; }
    pref.choosing = false;
    if pref.selected == pref.opt_out { pref.notice = "No change"; return; }
    let body = if pref.selected { """{"codingDataRetentionOptOut":true}""" }
        else { """{"codingDataRetentionOptOut":false}""" };
    var reply: u8[>..] = [];
    let status = host_service::exchange("PUT", "/privacy/coding-data-retention", body, reply);
    if status == 401 { pref.access = .SignIn; return; }
    if status == 403 { pref.notice = "The service denied this change"; return; }
    if status >= 200 && status < 300 {
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let response, err = json::parse(reply, nodes, strings);
        let saved, valid = json::as_bool(json::member(response, "codingDataRetentionOptOut"));
        if err.len == 0 && valid && saved == pref.selected {
            pref.opt_out = saved;
            pref.notice = "Saved";
            return;
        }
    }
    pref.notice = "Change unconfirmed. Reload before trying again.";
    pref.access = .Unavailable;
}
