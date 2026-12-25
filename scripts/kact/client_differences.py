"""Reconcile failed synthetic client trials against a sealed live export."""
import argparse
import hashlib
import json
from pathlib import Path
import re

from qualification import unique
from toolchain import sha


# Fixed, public synthetic test values. Never emit arbitrary trial content.
VALUES = ("visible", "visible()", "*", "•", "&amp;", "&", "")
PHASES = ("primary", "client-tui", "client-desktop", "native-tui")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def known(value):
    return next((text for text in VALUES if digest(text.encode()) == value), None)


def reconcile(root, metrics):
    report = json.loads(metrics.read_bytes(), object_pairs_hook=unique)
    evidence = []
    for phase in PHASES:
        name = phase + "/trials.jsonl"
        raw = (root/name).read_bytes()
        if digest(raw) != report["input_sha256"][name]:
            raise ValueError(f"{phase} changed after export")
        rows = [json.loads(line, object_pairs_hook=unique) for line in raw.splitlines()]
        if len(rows) != 2 * report["phases"][phase]["pairs"]:
            raise ValueError("Mismatched trial count")
        for i, row in enumerate(rows):
            if row["passed" if phase in ("primary", "native-tui") else "ok"]:
                continue
            case = row["test" if phase == "native-tui" else "task"]
            if not re.fullmatch(r"[a-zA-Z0-9_:-]+", case) or row["arm"] not in ("A", "B"):
                raise ValueError("Unexpected trial identity")
            item = dict(phase=phase, arm=row["arm"], case=case, line=i+1)
            if phase == "primary":
                item.update(repeat=row["repeat"], read_ok=row["read_ok"])
                if isinstance(row["answer"], str) and row["answer"] in VALUES:
                    item["answer_sha256"] = digest(row["answer"].encode())
            elif phase == "native-tui":
                paths = row["failed_locations"]
                if any(not re.fullmatch(r"apps/aster/tests/[a-zA-Z0-9_/]+\.rs:\d+:\d+", p) for p in paths):
                    raise ValueError("Unexpected source location")
                item.update(locations=paths)
            else:
                for key in ("answer_sha256", "source_sha256", "rendered_sha256"):
                    if row.get(key) is not None:
                        if not re.fullmatch("[a-f0-9]{64}", row[key]):
                            raise ValueError("Unexpected output hash")
                        item[key] = row[key]
                for key in ("source_correct", "source_matches_display", "rendered_as_list"):
                    if type(row.get(key)) is bool:
                        item[key] = row[key]
            for key, value in list(item.items()):
                if key.endswith("_sha256") and known(value) is not None:
                    item[key.removesuffix("_sha256") + "_literal"] = known(value)
            evidence.append(item)
    return dict(schema="aster.k.client-differences.v1", metrics_sha256=sha(metrics),
                diagnostic_only=True, failures=evidence)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("root", type=Path)
    ap.add_argument("metrics", type=Path)
    args = ap.parse_args()
    print(json.dumps(reconcile(args.root, args.metrics), ensure_ascii=False, indent=2))
