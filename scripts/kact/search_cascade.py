"""Live public search tiers. A single source cannot meet limit two."""
import json

from kimi import SELECTED

CASES = {
    "web_engine_cascade_stop": (1, ["wiki"]),
    "web_engine_cascade_continue": (2, ["wiki", "bing_browser"]),
    "web_engine_cascade_reverse": (2, ["bing_browser", "wiki"]),
}


def block(case, browser):
    order = 'cascade_order = ["headless", "http"]' if case == "web_engine_cascade_reverse" else ""
    return (f'\nsearch {{ timeout = 30 {order} '
            'headless { backend = "moli" auto_download_moli = false browser_path = '
            + json.dumps(str(browser)) + ' } }\n')


def valid(case, outcomes):
    return ([x["shortcut"] for x in outcomes] == CASES[case][1]
            and all(x["kind"] == "success" and type(x["count"]) is int and x["count"] > 0
                    for x in outcomes))


def observe(row):
    case = row["case"]
    procs = row["processes"]
    proc = procs[0] if len(procs) == 1 else {}
    engines = proc.get("search_engines", [])
    if row["ok"] and not (
            proc.get("selected_model") == SELECTED and proc.get("search_exact") is True
            and proc.get("search_source") == "request" and proc.get("search_selected") == ["wiki", "bing_browser"]
            and not proc.get("approvals_selected") and proc.get("search_observed") is True
            and [(t["name"], t["status"]) for t in proc["tools"]] == [("web_search", "completed")]
            and valid(case, engines)):
        raise ValueError("Unverified search tier execution")
    return dict(case=case, arm=row["arm"], ok=row["ok"], outcomes=engines,
                source=proc.get("search_source"), selected=proc.get("search_selected"),
                browser=row.get("browser_sha256"))
