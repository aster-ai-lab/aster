namespace agent;
import std;
import json;
import .permission_rules;
import .value;

// The same bits control the model's catalog and the execution boundary.
fn worker_bit(name: const u8[:]) -> i64 {
    for item, i in ["read", "ls", "search", "write", "edit", "patch"] {
        if item == name { return 1 << i; }
    }
    return 0;
}

fn worker_offered(mask: i64, name: const u8[:]) -> bool {
    return (mask & worker_bit(name)) != 0;
}

fn child_tools(scoped: bool, rules: const u8[:], denies: const u8[:], files: bool = false) -> i64 {
    var mask = 0;
    for tool in ["read", "ls", "search", "write", "edit", "patch"] {
        let bit = worker_bit(tool);
        if (bit > 4 && !files) || permissions::matches(denies, tool, true) { continue; }
        if !scoped || permissions::restricted(rules, tool) ||
            (tool == "search" && (permissions::restricted(rules, "grep") || permissions::restricted(rules, "glob"))) {
            mask = mask | bit;
        }
    }
    return mask;
}

fn worker_permitted(rules: const u8[:], name: const u8[:], workspace: const u8[:], args: json::Node?) -> bool {
    let patches = json::member(args, "patches");
    if name == "patch" && patches {
        var count = 0;
        guard patches else { return false; }
        if !value::is_array(patches) { return false; }
        json::each(patches) { entry =>
            if !permissions::matches(rules, name, false, workspace, entry) { return false; }
            count++;
        }
        return count > 0;
    }
    return permissions::matches(rules, name, false, workspace, args);
}
