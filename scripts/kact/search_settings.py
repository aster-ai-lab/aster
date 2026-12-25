"""Trusted synthetic search ACL cases shared by live trials and offline receipt checks."""

from kimi import SELECTED

# No real credentials or workspace files. Each block is appended only to the
# temporary ACL pointing at the test meter.
CASES = {
    "web_config_enabled": ('wiki { timeout = 16 } bing { enabled = false }', "config", ["wiki"]),
    "web_config_override": ('bing {} wiki { enabled = false }', "request", ["wiki"]),
    "web_config_weighted": ('bing { weight = 0.5 } wiki { weight = 2.5 }', "config", ["wiki", "bing"]),
    "web_config_invalid_disabled": ('wiki { enabled = false } bing { enabled = false }', "config", []),
}


def observe(row):
    case = row["case"]
    _, source, selected = CASES[case]
    procs = row["processes"]
    proc = procs[0] if len(procs) == 1 else {}
    engines = proc.get("search_engines", [])
    args = proc.get("search_arguments", [])
    tools = [(t["name"], t["status"]) for t in proc.get("tools", [])]
    if row["ok"]:
        if proc.get("selected_model") != SELECTED:
            raise ValueError("Wrong search model")
        if proc.get("search_source") != source or proc.get("search_selected") != selected:
            raise ValueError("Search selection mismatch")
        if len(args) != 1 or not args[0].get("object") or args[0]["missing"] or args[0]["changes"]:
            raise ValueError("Changed arguments")
        if proc.get("approvals_selected") or tools != [("web_search", "completed" if selected else "failed")]:
            raise ValueError("Unexpected search invocation")
        if sorted(x["shortcut"] for x in engines) != sorted(selected):
            raise ValueError("Unexpected search engine execution")
        if selected:
            if not proc.get("search_observed") or not any(
                    x["shortcut"] == "wiki" and x["kind"] == "success" and type(x["count"]) is int
                    and x["count"] > 0 for x in engines):
                raise ValueError("Missing Wikipedia result")
        elif proc.get("search_status") != "failed":
            raise ValueError("Disabled search did not fail")
    return dict(case=case, arm=row["arm"], ok=row["ok"], source=proc.get("search_source"),
                selected=proc.get("search_selected"), outcomes=engines, status=proc.get("search_status"))
