"""Settings acceptance with explicit engine admission checked separately from selection."""
from kimi import SELECTED
from search_settings import CASES as PREVIOUS

# Each fixture declares ACL text, selection source, selected and executed shortcuts.
CASES = {
    "web_config_enabled": (*PREVIOUS["web_config_enabled"], ["wiki"]),
    "web_config_weighted": (*PREVIOUS["web_config_weighted"], ["wiki", "bing"]),
    "web_config_labeled": ('engine "wiki" { weight = 2 } engine "bing" { enabled = false }',
                           "config", ["wiki"], ["wiki"]),
    "web_config_explicit": ('engine { bing {} wiki {} }', "request", ["wiki"], ["wiki"]),
    "web_config_invalid_blocked": ('engine { bing {} wiki { enabled = false } }', "request", ["wiki"], []),
    "web_config_invalid_none": ('engine { wiki { enabled = false } bing { enabled = false } }', "config", [], []),
}


def block(case):
    text = CASES[case][0]
    engines = text if text.startswith("engine ") else "engine { " + text + " }"
    return "\nsearch { timeout = 18 " + engines + " }\n"


def observe(row):
    case = row["case"]
    _, source, selected, executed = CASES[case]
    procs = row["processes"]
    proc = procs[0] if len(procs) == 1 else {}
    args = proc.get("search_arguments", [])
    engines = proc.get("search_engines", [])
    tools = [(t["name"], t["status"]) for t in proc.get("tools", [])]
    matched = (proc.get("selected_model") == SELECTED and proc.get("search_source") == source
               and proc.get("search_selected") == selected and not proc.get("approvals_selected")
               and len(args) == 1 and args[0].get("object") is True and args[0].get("missing") == []
               and args[0].get("changes") == [] and proc.get("search_exact") is True
               and sorted(x["shortcut"] for x in engines) == sorted(executed))
    if executed:
        matched = (matched and tools == [("web_search", "completed")] and proc.get("search_observed") is True
                   and any(x["shortcut"] == "wiki" and x["kind"] == "success" and type(x["count"]) is int
                           and x["count"] > 0 for x in engines))
    else:
        matched = matched and tools == [("web_search", "failed")] and proc.get("search_status") == "failed"
    if row["ok"] and not matched:
        raise ValueError("Incorrect search selection or execution")
    return dict(case=case, arm=row["arm"], ok=row["ok"], receipt_ok=matched,
                source=proc.get("search_source"), selected=proc.get("search_selected"),
                outcomes=engines, status=proc.get("search_status"))
