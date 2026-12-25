"""Verify single-source reciprocal rank scores without persisting page content."""
import json
import math

from kimi import SELECTED

CASES = {"web_weight_zero": 0.0, "web_weight_half": 0.5, "web_weight_scaled": 2.5}


def block(case):
    return f"\nsearch {{ timeout = 18 engine {{ wiki {{ weight = {CASES[case]} }} }} }}\n"


def scores(body):
    try:
        rows = json.loads(json.loads(body)["text"])
        if not isinstance(rows, list) or not 1 <= len(rows) <= 3:
            return []
        return [dict(score=x["score"], wikipedia=x["engines"] == ["Wikipedia"]) for x in rows
                if type(x["score"]) in (int, float) and math.isfinite(x["score"])]
    except (ValueError, KeyError, TypeError, OverflowError):
        return []


def valid(case, values):
    return len(values) == 3 and all(
        x.get("wikipedia") is True and type(x.get("score")) in (int, float)
        and math.isclose(x["score"], CASES[case] * 61 / (61 + i), abs_tol=1e-6)
        for i, x in enumerate(values))


def observe(row):
    case = row["case"]
    procs = row["processes"]
    proc = procs[0] if len(procs) == 1 else {}
    engines = proc.get("search_engines", [])
    values = proc.get("search_scores", [])
    if row["ok"] and not (
            proc.get("selected_model") == SELECTED and proc.get("search_exact") is True
            and proc.get("search_source") == "config" and proc.get("search_selected") == ["wiki"]
            and not proc.get("approvals_selected") and proc.get("search_observed") is True
            and [(t["name"], t["status"]) for t in proc["tools"]] == [("web_search", "completed")]
            and len(engines) == 1 and engines[0]["shortcut"] == "wiki" and engines[0]["kind"] == "success"
            and type(engines[0]["count"]) is int and engines[0]["count"] >= 3 and valid(case, values)):
        raise ValueError("Unverified search scores")
    return dict(case=case, arm=row["arm"], ok=row["ok"], scores=values, outcomes=engines,
                source=proc.get("search_source"), selected=proc.get("search_selected"))
