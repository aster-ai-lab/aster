"""Reconcile exported web search A/B evidence without model credentials or live traffic."""
import argparse
import csv
import hashlib
import json
from collections import Counter, defaultdict
from pathlib import Path

from feature_report import require
from kimi import MODEL, SELECTED
import search_settings
import search_access
import search_weights
import search_cascade
from paired_report import cost_bound, price_envelope, token_ledger, units


def audit(directory):
    def read(name):
        return json.loads((directory / name).read_bytes())

    def digest(name):
        return hashlib.sha256((directory / name).read_bytes()).hexdigest()

    report = read("capabilities.json")
    build = read("build.json")
    formal = read("formal.json")
    require(report["schema"] == "aster.k.capability-compare.v1" and report["model"] == SELECTED
            and report["release_eligible"] is False, "Unexpected comparison")
    require(build["transport"] == "passed" and build["k"]["sha256"] == report["arms"]["B"]["sha256"]
            and build["k"]["build_id"].split(":")[1] == formal["k_sources"]
            and digest("proof.cert") == formal["proof"]["certificate_sha256"], "Candidate binding mismatch")

    def rows(name):
        require(digest(name) == report["artifacts"][name], "CSV digest mismatch")
        with (directory / name).open(newline="") as stream:
            return list(csv.DictReader(stream))

    pairs = rows("capabilities.csv")
    suites = set(report) & {"browser", "search_access", "search_settings", "search_weights", "search_cascade"}
    require(len(suites) == 1, "Missing or ambiguous search suite")
    suite = suites.pop()
    if suite == "browser":
        expected = {"web_engine_" + key for key in ("g", "baidu", "bing_browser", "brave_browser")}
    else:
        fixtures = {"search_access": search_access, "search_settings": search_settings,
                    "search_weights": search_weights, "search_cascade": search_cascade}[suite]
        require(report[suite]["sha256"] == hashlib.sha256(Path(fixtures.__file__).read_bytes()).hexdigest(),
                "Changed search fixtures")
        expected = set(fixtures.CASES)
    require(len(pairs) == report["cases"] == len(expected) and {p["case"] for p in pairs} == expected,
            "Incomplete case set")
    prompted = set()
    calls = defaultdict(list)
    for row in rows("requests.csv"):
        group = calls[row["case"], row["arm"]]
        require(row["call"] == str(len(group)) and row["model"] == row["returned_model"] == MODEL
                and row["status"] == "200", "Invalid live request sequence or model")
        if row["stream"] == row["has_prompt"] == "True":
            prompted.add((row["case"], row["arm"]))
        group.append({k: int(row[k]) for k in ("input_tokens", "cached_tokens", "output_tokens") if row[k]})

    trials = report[suite]["trials"]
    receipts = {(t["case"], t["arm"]): t for t in trials}
    require(len(trials) == len(receipts) == 2 * len(pairs) and calls.keys() == receipts.keys() == prompted,
            "Missing or duplicate trial")
    counts = Counter()
    usage = {}
    for index, pair in enumerate(pairs):
        require(pair["first"] == ("A" if index % 2 == 0 else "B"), "Pair order mismatch")
        passed = []
        for arm in "AB":
            key = pair["case"], arm
            require(key in receipts, "Missing browser receipt")
            trial = receipts[key]
            group = calls[key]
            prefix = arm + "_"
            if suite == "browser":
                ok = trial["success"]
                approvals = int(trial["approved_once"])
                require(not ok or (trial["matched"] and trial["observed_url"] and trial["result_count"] > 0),
                        "Result receipt mismatch")
            elif suite == "search_cascade":
                ok = trial["ok"]
                approvals = 0
                require(trial["browser"] == report[suite]["browser"] and len(trial["browser"]) == 64
                        and len(report[suite]["archive"]) == 64, "Changed browser receipt")
                if ok:
                    require(trial["source"] == "request" and trial["selected"] == ["wiki", "bing_browser"]
                            and search_cascade.valid(pair["case"], trial["outcomes"]), "Incorrect cascade")
            elif suite == "search_weights":
                ok = trial["ok"]
                approvals = 0
                if ok:
                    require(trial["source"] == "config" and trial["selected"] == ["wiki"]
                            and [e["shortcut"] for e in trial["outcomes"]] == ["wiki"]
                            and trial["outcomes"][0]["kind"] == "success"
                            and search_weights.valid(pair["case"], trial["scores"]), "Incorrect ranked scores")
                    if report[suite].get("first_result"):
                        first = trial["first_url_sha256"]
                        require(isinstance(first, str) and len(first) == 64 and first == trial["reply_url_sha256"],
                                "Incorrect first URL")
            else:
                ok = trial["ok"]
                approvals = 0
                if ok or trial.get("receipt_ok"):
                    _, source, selected, *execution = fixtures.CASES[pair["case"]]
                    executed = execution[0] if execution else selected
                    engines = trial["outcomes"]
                    require(trial["source"] == source and trial["selected"] == selected and
                            sorted(x["shortcut"] for x in engines) == sorted(executed),
                            "Incorrect configured search execution")
                    require(suite != "search_access" or trial["receipt_ok"] is True, "Missing receipt")
                    if executed:
                        require(any(x["shortcut"] == "wiki" and x["kind"] == "success"
                                    and type(x["count"]) is int and x["count"] > 0 for x in engines),
                                "No Wikipedia results")
                    else:
                        require(trial["status"] == "failed" and pair[prefix+"failed_tools"] == "1",
                                "Disabled search should fail")
            require(type(ok) is bool and str(ok) == pair[prefix+"ok"], "Result status mismatch")
            if ok:
                passed.append(arm)
            ledger = token_ledger(group)
            for field, value in dict(ledger["measured"], calls=len(group), approvals=approvals,
                                     observed_tokens=ledger["observed_tokens"]).items():
                require(str(value) == pair[prefix+field], f"{key} {field} mismatch")
        outcome = "both_pass" if len(passed) == 2 else passed[0]+"_only" if passed else "both_fail"
        require(outcome == pair["outcome"], "Incorrect paired outcome")
        counts[outcome] += 1
    require(dict(counts) == report["counts"], "Incorrect outcome totals")
    for arm in "AB":
        group = [r for (_, side), records in calls.items() if side == arm for r in records]
        usage[arm] = units(group)
        require(report[arm]["passed"] == counts["both_pass"] + counts[arm+"_only"]
                and report[arm]["calls"] == len(group) and report[arm]["strict_usage"] == usage[arm]
                and report[arm]["token_ledger"] == token_ledger(group), "Arm totals mismatch")
    bound = cost_bound(usage["A"], usage["B"])
    require(bound == report["strict_cost_bound"] and report["relative_price_envelope"] ==
            price_envelope(report["A"]["token_ledger"], report["B"]["token_ledger"]), "Cost bound mismatch")
    result = dict(counts=counts, usage=usage, upper_B_over_A=bound["upper_B_over_A"])
    if suite == "search_weights":
        result["incorrect_score_receipts"] = [[t["case"], t["arm"]] for t in trials
                                              if not search_weights.valid(t["case"], t["scores"])]
        if report[suite].get("first_result"):
            result["same_first_url"] = {}
            for case in sorted(expected):
                a, b = (receipts[case, side] for side in "AB")
                result["same_first_url"][case] = (a["first_url_sha256"] == b["first_url_sha256"]
                                                   if a["ok"] and b["ok"] else None)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directories", type=Path, nargs="+")
    for path in parser.parse_args().directories:
        print(path.name, json.dumps(audit(path)))
