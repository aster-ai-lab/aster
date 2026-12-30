#!/usr/bin/env python3
"""Classify every desktop UI RPC method against the K Desktop Host source."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
PROTOCOL = ROOT / "apps/desktop/apps/web/src/api/protocol.ts"
HOST = ROOT / "k/apps/aster-desktop/websocket.k"

# Honest disabled payloads: the method is implemented and reports unavailability.
STATUS_METHODS = {
    "voice.status",
    "remote.status",
    "push.status",
    "push.subscribe",
    "push.unsubscribe",
    "app.checkUpdate",
}

# Protocol methods the K Host currently refuses with unsupported_method.
UNSUPPORTED_METHODS = {
    "providers",
    "market",
    "agents.mentions",
    "projects.archiveThreads",
    "threads.updateQueue",
    "threads.cancelQueued",
    "threads.rollback",
    "threads.rewindFiles",
    "threads.sideQuestion",
    "workspace.watch",
    "workspace.terminal",
}


def protocol_methods(source: str) -> list[str]:
    block = re.search(r"export interface Methods \{(.+?)^\}", source, re.S | re.M)
    if not block:
        raise SystemExit("protocol.ts Methods interface not found")
    return re.findall(r'^\s+"([^"]+)":', block.group(1), re.M)


def host_handled_methods(source: str) -> set[str]:
    handled = set(re.findall(r'method == "([^"]+)"', source))
    if 'starts_with(method, "koffice.")' in source:
        handled.update(method for method in protocol_methods(PROTOCOL.read_text("utf-8")) if method.startswith("koffice."))
    return handled


def classify(methods: list[str], handled: set[str]) -> dict[str, str]:
    matrix: dict[str, str] = {}
    for method in methods:
        if method in UNSUPPORTED_METHODS:
            matrix[method] = "unsupported"
        elif method in STATUS_METHODS:
            matrix[method] = "status"
        elif method in handled:
            matrix[method] = "implemented"
        else:
            matrix[method] = "missing"
    return matrix


def check_source() -> dict[str, object]:
    methods = protocol_methods(PROTOCOL.read_text("utf-8"))
    handled = host_handled_methods(HOST.read_text("utf-8"))
    matrix = classify(methods, handled)
    missing = [method for method, kind in matrix.items() if kind == "missing"]
    unknown_unsupported = sorted(UNSUPPORTED_METHODS - set(methods))
    unknown_status = sorted(STATUS_METHODS - set(methods))
    host = HOST.read_text("utf-8")
    stale_unknown = "Unknown RPC method" in host
    stale_not_found_default = 'code\\":\\"not_found\\"' in host and "Unknown RPC method" in host
    report = {
        "methods": len(methods),
        "implemented": sum(1 for kind in matrix.values() if kind == "implemented"),
        "status": sum(1 for kind in matrix.values() if kind == "status"),
        "unsupported": sum(1 for kind in matrix.values() if kind == "unsupported"),
        "missing": missing,
        "unknown_unsupported": unknown_unsupported,
        "unknown_status": unknown_status,
        "stale_unknown_rpc": stale_unknown,
        "matrix": matrix,
    }
    if missing or unknown_unsupported or unknown_status or stale_unknown or stale_not_found_default:
        raise SystemExit(json.dumps(report, indent=2, sort_keys=True))
    for method in UNSUPPORTED_METHODS:
        if f'method == "{method}"' not in host and f'"{method}"' not in host:
            raise SystemExit(f"K Host source does not mention unsupported method {method}")
    return report


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    report = check_source()
    if args.json:
        json.dump(report, sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
        return
    print(
        f"desktop RPC matrix: {report['methods']} methods, "
        f"{report['implemented']} implemented, {report['status']} status, "
        f"{report['unsupported']} unsupported, {len(report['missing'])} missing"
    )


if __name__ == "__main__":
    main()
