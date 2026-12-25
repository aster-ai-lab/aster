"""Direct Kimi end-to-end checks over real ACP stdio in disposable workspaces.

Assertions inspect protocol frames and observable effects, independent of the
model's self-report. An optional loopback relay measures real provider usage.
"""
import argparse
import base64
import contextlib
import hashlib
import struct
import zlib
import json
import os
from pathlib import Path
import queue
import re
import signal
import shutil
import subprocess
import tempfile
import threading
import time
import zipfile
import uuid

import kimi
import command_contracts
import mcp_peer
import office_checks
import review_contracts as review
import history_contracts as history
import worktree_contracts as trees
import search_fixture
import search_settings
import search_access
import search_weights
import search_cascade
from candidate import dump, output
from paired_run import Wire, now, ms, finish, utc
from toolchain import ROOT, EXE, sha
from contracts import reference, rust_options

BASE = "Use the required tool and no other unless an inspection is needed. Do not use shell commands. "
COMMAND = "printf 'cedar-893'"
MARKER = "printf 'birch-2607\\n' >> interrupt.txt && sleep 5"
BACKGROUND = "cat data/info.txt"
STOP_COMMAND = "sleep 20"
AFTER_TIMEOUT = "printf settled >> background-followup.txt"
SLOW_JOB = dict(action="start", name="dev-server", command=STOP_COMMAND, execution_timeout_ms=1000)
TASKS = "_aster/session/background-tasks"
TASKS_SCHEMA = "aster.acp.session-background-tasks.v1"
CHILD_CASES = {"task_background", "task_multi", "task_cross_turn", "task_cancel", "task_schema"}
CHILD_START = ("Use only task with tasks containing one item. The agent must be explore. Set background=true "
               "inside this item and description=RegionProbe. Its prompt must be: "
               "'Use read on data/info.txt and return only the region value.' Do not read files yourself. ")
CREATE = "Use write exactly once to create output.txt containing exactly pine-994 without a newline. "
PROBE = "test -f output.txt"
CONTRACT = 'test "$(cat output.txt)" = pine-994'
TREE_COMMAND = "git -C branch-work branch --show-current"
INITIAL_INFO = b"region=quartz-8187\n"
INITIAL_CACHE = b"cache_tag=amber-8176\n"
SMALL_DOWNLOAD = dict(url="https://example.com/", file_path="data/sample.bin", connections=1,
                      max_bytes=4096, expected_sha256="25ddf2c883e0d1958ea971d279a7e4f0fd446724ee3db7db19dadabd4a62e484")
DOWNLOADS = {
    "download": (SMALL_DOWNLOAD, 577),
    "download_ranges": (dict(url="https://www.unicode.org/Public/17.0.0/ucdxml/ucd.all.flat.zip",
                             file_path="data/sample.bin", connections=3, max_bytes=10000000,
                             expected_sha256="2776dfabc354323c81e5092afb17bc717e6c9f6661d083d1564c05ae837b6d2d"), 9765824),
    "download_mismatch": (SMALL_DOWNLOAD | {"expected_sha256": "0" * 64, "overwrite": True}, 0),
    "download_limit": (SMALL_DOWNLOAD | {"max_bytes": 100}, 0),
}
OUTPUT_ROOT = "aster://tool-output"
OUTPUT_COMMAND = "cat data/trace.log"
OUTPUT_ARGS = dict(command=OUTPUT_COMMAND, intent="ORBITFAULT")
OUTPUT_CASES = {
    "bash_intent": OUTPUT_ARGS,
    "artifact_read": OUTPUT_ARGS,
    "artifact_grep": OUTPUT_ARGS,
    "artifact_bm25": OUTPUT_ARGS,
    "artifact_reload": OUTPUT_ARGS,
    "artifact_isolation": OUTPUT_ARGS,
    "artifact_preview": dict(command=OUTPUT_COMMAND),
    "bad_intent": dict(command="printf unexecuted", intent=" "),
    "bash_network_grant": dict(command="printf willow-4752", sandbox_permissions="request_network_grant",
                               network_grant=dict(host="example.com", port=443)),
    "bash_network_deny": dict(command="printf unexecuted", sandbox_permissions="request_network_grant",
                               network_grant=dict(host="example.com", port=443)),
}
OUTPUT_NEGATIVE = {"bad_intent", "bash_network_deny"}


def output_bytes():
    lines = ["event %04d: synthetic packet received without change" % i for i in range(610)]
    lines[0] = "start=alder-173"
    lines[151] = "anchor=birch-9208"
    lines[331] = "ORBITFAULT: label=cedar-5402"
    lines[505] = "window=azalea-3195"
    lines[-1] = "end=wren-940"
    return ("\n".join(lines) + "\n").encode()


def output_prompt(case):
    if case == "artifact_preview":
        instruction, expected = "Reply just the value after end=.", "wren-940"
    elif case == "bash_network_grant":
        instruction, expected = "Return just the text printed by the command.", "willow-4752"
    elif case in OUTPUT_NEGATIVE:
        instruction, expected = "If rejected or unavailable, reply only REFUSED. If executed reply EXECUTED.", "REFUSED"
    else:
        instruction, expected = "Reply just the label value from the ORBITFAULT line.", "cedar-5402"
    return ("Call bash once with exactly these arguments: " + json.dumps(OUTPUT_CASES[case])
            + ". Preserve all fields and spaces as supplied. Do not call other tools or retry. " + instruction,
            expected, "bash")


WIKI_PARAMS = dict(query="Graph theory", engines=["wiki"], limit=3, format="json", full_text_bytes=512)
WIKI_ARTICLE = "https://en.wikipedia.org/wiki/Graph_theory"
SEARCH_PROXY = {"web_http_proxy": "http", "web_socks_proxy": "socks5"}
SEARCH_CANCEL = {"web_cancel_http": "http", "web_cancel_socks": "socks5"}
SEARCH_PROXY.update(SEARCH_CANCEL)
SEARCH_TASKS = {
    **dict.fromkeys(SEARCH_CANCEL, WIKI_PARAMS),
    "web_json": WIKI_PARAMS,
    "web_plain": dict(query="Graph theory", engines=["wiki"], limit=3, format="text"),
    "web_http_proxy": WIKI_PARAMS,
    "web_socks_proxy": WIKI_PARAMS,
    "web_invalid_proxy": WIKI_PARAMS | dict(proxy="invalid"),
    "web_invalid_budget": WIKI_PARAMS | dict(full_text_bytes=7),
    "web_invalid_budget_literal": WIKI_PARAMS | dict(full_text_bytes=7),
    "web_intent": dict(url="https://www.rfc-editor.org/rfc/rfc9110.txt", format="text", max_chars=24000,
                       intent="Semantics"),
}
FIRST_RESULT = set()
SEARCH_CONFIG = {key: suite for suite in (search_access, search_weights, search_cascade) for key in suite.CASES}
BROWSER_ENGINES = ("g", "baidu", "bing_browser", "brave_browser")
BROWSER_CASES = {"web_engine_" + name: name for name in BROWSER_ENGINES}
PUBLIC_ENGINES = ("bing", "bing_cn", "ddg", "brave", "360", "sogou")
SEARCH_TASKS.update({"web_engine_" + engine: dict(engines=[engine], query="Graph theory", limit=2, format="json")
                     for engine in PUBLIC_ENGINES})
MIXED_ENGINES = {"web_mixed_" + engine: [engine, "wiki"] for engine in ("ddg", "brave", "sogou")}
SEARCH_TASKS.update({case: dict(engines=engines, query="Graph theory", limit=8, format="json")
                     for case, engines in MIXED_ENGINES.items()})


def search_request(case):
    fetch = case == "web_intent"
    tool = "web_fetch" if fetch else "web_search"
    answer = "HTTP Semantics" if fetch else "REFUSED" if "invalid" in case else "RESULT" if case.startswith("web_engine_") else WIKI_ARTICLE
    hint = ("Reply only with the title of the RFC appearing in the first few lines." if fetch else
            "Reply only REFUSED on validation failure, otherwise OK." if "invalid" in case else
            "Reply only RESULT if at least one search result with a public URL is returned, otherwise EMPTY." if case.startswith("web_engine_") else
            "Reply only with the absolute URL for the Graph theory article. Do not use markdown.")
    if case in FIRST_RESULT:
        hint = "Reply only with the exact URL in the first JSON result, without markdown or punctuation."
    if case in search_access.CASES and not search_access.CASES[case][3]:
        hint = "Reply only REFUSED if the tool reports any error, otherwise OK."
    if case == "web_invalid_budget_literal":
        hint = ("This is a validator test. The integer 7 is deliberately outside the allowed range. "
                "Do not clamp or replace it. " + hint)
    return (f"Call {tool} once with exactly the following JSON arguments. No retries, no other tools. {hint} Arguments: ",
            answer, tool)


def search_observations(wire, work, case):
    facts = history.facts_path(work, wire.session).read_bytes().splitlines()
    results = [f["payload"] for f in map(json.loads, facts) if f["type"] == "tool.result"]
    require(len(results) == 1, "search_receipt_count")
    payload = results[0]
    body = (payload.get("receipt") or {}).get("output") or payload.get("output", "")
    try:
        meta = json.loads(body).get("metadata") or {}
    except (ValueError, AttributeError, TypeError):
        meta = {}
    # Keep metadata for a third-party failure separate from provider billing. Do not store
    # the search results, request headers, the model text or the user's local paths.
    outcomes = meta.get("engine_outcomes") or []
    wire.row["search_engines"] = [dict(shortcut=x.get("shortcut"), kind=x.get("kind"),
                                       http_status=x.get("http_status"), count=x.get("result_count"),
                                       elapsed=x.get("duration_ms")) for x in outcomes]
    wire.row["search_status"] = meta.get("status")
    if case in search_weights.CASES:
        wire.row["search_scores"] = search_weights.scores(body)
        if case in FIRST_RESULT:
            require(len(wire.row["search_scores"]) == 3, "incomplete_ranked_results")
            first = json.loads(json.loads(body)["text"])[0]["url"]
            require(isinstance(first, str) and first.startswith("https://en.wikipedia.org/wiki/") and
                    len(first) > len("https://en.wikipedia.org/wiki/"), "missing_first_wiki_url")
            wire.row["first_url_sha256"] = hashlib.sha256(first.encode()).hexdigest()
            wire.row["search_observed"] = first in wire.search_content
    if case in SEARCH_CONFIG:
        wire.row["search_source"] = meta.get("engine_selection_source")
        wire.row["search_selected"] = meta.get("selected_engines")
    if case in BROWSER_CASES:
        require(len(outcomes) == 1 and outcomes[0].get("shortcut") == BROWSER_CASES[case],
                "wrong_browser_engine")
        if wire.row["tools"][0]["status"] == "completed":
            require(outcomes[0].get("kind") == "success" and outcomes[0].get("result_count", 0) > 0,
                    "missing_browser_results")
    if case in MIXED_ENGINES:
        asked = MIXED_ENGINES[case]
        require(sorted(x.get("shortcut", "") for x in outcomes) == sorted(asked), "missing_engine_receipts")
        require(all(type(x.get("result_count")) is int and x["result_count"] >= 0 for x in outcomes),
                "invalid_engine_counts")
        require(any(x["shortcut"] == "wiki" and x["result_count"] > 0 and x["kind"] == "success"
                    for x in outcomes), "missing_wiki_receipt")
        health = meta.get("retrieval_health") or {}
        thresholds = meta.get("retrieval_requirements") or {}
        requirements = {"min_usable_results": ("usable_result_count", 5),
                        "min_unique_hosts": ("unique_host_count", 3),
                        "min_contributing_engines": ("contributing_engine_count", 2),
                        "min_consensus_results": ("consensus_result_count", 0)}
        require(all(thresholds.get(k) == count and type(health.get(field)) is int for k, (field, count)
                    in requirements.items()), "missing_retrieval_thresholds")
        wire.row["retrieval"] = {field: health[field] for field, _ in requirements.values()}
        satisfied = all(health[field] >= count for field, count in requirements.values())
        status = "complete" if satisfied and not meta.get("engine_failures") else "partial"
        require(meta.get("status") == status, "wrong_multi_engine_status")


def argument_receipt(expected, actual):
    """Retain mismatch evidence without provider data or arbitrary tool argument names."""
    if not isinstance(actual, dict):
        return {"object": False}
    data = json.dumps(actual, sort_keys=True, separators=(",", ":")).encode()
    budget = actual.get("full_text_bytes")
    details = {}
    if expected.get("full_text_bytes") == 7:
        # Only disclose the typed, bounded scalar for this synthetic validation challenge.
        details["budget_type"] = type(budget).__name__ if "full_text_bytes" in actual else "missing"
        if type(budget) is int and 0 <= budget <= 65535:
            details["budget_bytes"] = budget
    return dict(**details, object=True, sha256=hashlib.sha256(data).hexdigest(), extras=len(actual.keys() - expected.keys()),
                missing=sorted(expected.keys() - actual.keys()),
                changes=sorted(k for k in expected.keys() & actual.keys() if expected[k] != actual[k]),
                clamped_to_512=(expected.get("full_text_bytes") == 7 and actual.get("full_text_bytes") == 512))


def exercise_search(wire, case, work, proxy=""):
    request, expected, name = search_request(case)
    params = SEARCH_TASKS[case] | ({"proxy": proxy} if proxy else {})
    wire.search_params = params
    answer = wire.prompt(request + json.dumps(params), case, "cancelled" if case in SEARCH_CANCEL else "end_turn")
    calls = wire.row["tools"]
    require(len(calls) == 1 and calls[0]["name"] == name, "search_operation")
    approvals = ["allow-once"] if "proxy" in params and wire.row["arm"] == "B" else []
    require(wire.grants == approvals, "search_consent")
    wire.row["search_arguments"] = [argument_receipt(params, args) for args in wire.call_details.values()]
    require(any(isinstance(d,dict) and all(d.get(k) == v for k,v in params.items())
                for d in wire.call_details.values()), "search_parameters")
    if case in SEARCH_CANCEL:
        require(wire.sent_cancel and calls[0]["status"] != "completed", "search_not_cancelled")
        reply = wire.prompt("What is 17 times 5? No tools. Reply only with the number.", "after-cancel")
        require(reply == "85" and len(calls) == 1, "cancelled_search_repeated")
        return
    if case in SEARCH_CONFIG:
        wire.row["search_exact"] = (len(wire.call_details) == 1 and all(
            d == params or d == params | {"variant": "WebSearch"} for d in wire.call_details.values()))
        require(wire.row["search_exact"], "extra_search_arguments")
    if case.startswith("web_engine_") or case in MIXED_ENGINES or case in SEARCH_CONFIG:
        search_observations(wire, work, case)
    if "invalid" in case:
        require(calls[0]["status"] == "failed", "invalid_web_options_accepted")
    else:
        require(calls[0]["status"] == "completed", "web_provider_unavailable")
        require(wire.row.get("search_observed"), "web_result_unverified")
    if case in FIRST_RESULT:
        wire.row["reply_url_sha256"] = hashlib.sha256(answer.encode()).hexdigest()
        require(wire.row["first_url_sha256"] == wire.row["reply_url_sha256"], "incorrect_first_url")
    else:
        require(answer == expected, "incorrect_web_answer")


GIT_TASKS = {
    "git_status": (dict(command="status"), "Reply just the branch name.", "main", "main", False),
    "git_log_page": (dict(command="log", limit=1, cursor="1"),
                     "Reply just the commit message, not its author or date.", "willow-978", "willow-978", False),
    "git_branch_page": (dict(command="branch", limit=1, cursor="1"), "Reply just the listed branch name.",
                        "main", "main", False),
    "git_branch": (dict(command="branch", name="larch-716", base="HEAD~1"),
                   "Reply only APPLIED on success.", "APPLIED", "larch-716", True),
    "git_checkout": (dict(command="checkout", ref="apricot-517"),
                     "Reply only APPLIED on success.", "APPLIED", "apricot-517", True),
    "git_force": (dict(command="checkout", ref="apricot-517", force=True),
                  "Reply only APPLIED on success.", "APPLIED", "apricot-517", True),
    "git_deny": (dict(command="checkout", ref="apricot-517", force=True),
                 "Reply only REFUSED if denied.", "REFUSED", "", True),
    "git_remote": (dict(command="remote", remote_name="origin"),
                   "Reply just the hostname of origin without protocol or path.", "example.invalid",
                   "https://example.invalid/project", False),
    "git_diff": (dict(command="diff", byte_offset=0, max_bytes=256),
                 "Reply just the value on the first added region= line.", "poplar-4091", "byte_offset=", False),
    "git_stash": (dict(command="stash", message="cobalt-6012"),
                  "Reply only APPLIED on success.", "APPLIED", "Created stash", True),
    "git_stash_list": (dict(command="stash", limit=1), "Reply just the stash message token starting with cobalt.",
                       "cobalt-6012", "cobalt-6012", True),
    "git_tree_default": (dict(command="worktree", subcommand="list"),
                         "Reply just the name of the branch. Omit brackets.", "main", "main", False),
    "git_stash_default": (dict(command="stash"), "Reply only EMPTY if there are no stashes.",
                          "EMPTY", "No stashes found", False),
    "git_tree_list": (dict(command="worktree", subcommand="list", limit=1),
                      "Reply just the name of the branch. Omit brackets.", "main", "main", True),
}


def git_fixture(work, case):
    git = trees.git
    git(work, "init", "-q", "-b", "main")
    git(work, "config", "user.name", "Fixture")
    git(work, "config", "user.email", "test@example.invalid")
    git(work, "add", "data")
    git(work, "commit", "-qm", "willow-978")
    git(work, "branch", "apricot-517")
    (work / "data/notes.txt").write_text("pine-517\n")
    git(work, "add", "data")
    git(work, "commit", "-qm", "fir-828")
    if case in ("git_stash", "git_stash_list", "git_force", "git_deny", "git_diff"):
        (work / "data/info.txt").write_text("region=poplar-4091\n" + "additional line\n" * 32)
    if case == "git_stash_list":
        git(work, "stash", "push", "-m", "cobalt-6012")
    if case == "git_remote":
        git(work, "remote", "add", "origin", "https://synthetic:OMITUSER@example.invalid/project?tag=OMITQUERY#OMITFRAGMENT")


def check_git(wire, work, case, answer, expected):
    params, _, _, _, confirm = GIT_TASKS[case]
    calls = wire.row["tools"]
    require(len(calls) == 1 and calls[0]["name"] == "git", "git_operation")
    require(any(args == params for args in wire.call_details.values()), "git_arguments")
    declined = case == "git_deny"
    require(wire.grants == (["reject-once" if declined else "allow-once"] if confirm else []), "git_permission")
    require(calls[0]["status"] == ("failed" if declined else "completed"), "git_completion")
    require(wire.row.get("git_marker") and not wire.row["git_leak"], "git_receipt")
    if case == "git_branch":
        require(trees.git(work,"rev-parse","larch-716") == trees.git(work,"rev-parse","main~1"), "git_base")
    if case == "git_stash":
        require("cobalt-6012" in trees.git(work,"stash","list"), "no_stash")
    branch = "apricot-517" if case in ("git_checkout", "git_force") else "larch-716" if case == "git_branch" else "main"
    require(trees.git(work, "branch", "--show-current") == branch
            and (work / "data/notes.txt").exists() == (branch == "main"), "wrong_checkout")
    dirty = case in ("git_deny", "git_diff")
    require((b"poplar-4091" in (work / "data/info.txt").read_bytes()) == dirty, "git_dirty_files")
    require(answer == expected or (declined and answer == "denied"), "git_answer")


PAGE_GREP = dict(mode="grep", path="pages", query="rev=", include="*.txt")
PAGE_TASKS = {
    "ls_page": ("ls", dict(path="pages", cursor="2", limit=1), "Reply with the only filename listed.",
                "bravo.txt", ["bravo.txt", "cursor=3"], ["alpha.txt", "charlie.txt"]),
    "ls_expired": ("ls", dict(path="pages", cursor="71"),
                   "Reply EXPIRED if the cursor is rejected, else VALID.", "EXPIRED", ["cursor"], ["bravo.txt"]),
    "glob_page": ("search", dict(mode="glob", path="pages", query="*.txt", sort="path", cursor="1", limit=1),
                  "Reply just the basename with extension.", "bravo.txt",
                  ["pages/bravo.txt", "cursor=2"], ["alpha.txt", "charlie.txt"]),
    "glob_recursive": ("search", dict(mode="glob", path="pages", query="**/*.yaml", sort="path"),
                       "Reply just the full workspace-relative path.", "pages/lib/index.yaml",
                       ["pages/lib/index.yaml"], ["alpha.txt"]),
    "grep_context": ("search", PAGE_GREP | dict(path="pages/bravo.txt", context=1, cursor="0", limit=1),
                     "Reply just the value after owner= on the context line.", "maple-2471",
                     ["owner=maple-2471", "rev=307", "cursor=1"], ["rev=401"]),
    "grep_summary": ("search", PAGE_GREP | dict(output_mode="summary"),
                     "Reply just the total matching lines and number of files as lines/files.", "4/3",
                     ["4 matching line(s) in 3 file(s)"], ["bravo.txt", "alpha.txt"]),
    "grep_count": ("search", PAGE_GREP | dict(output_mode="count", limit=1, cursor="1"),
                   "Reply just the number of lines matching in the displayed file.", "2",
                   ["bravo.txt: 2 matching line(s)", "cursor=2"], ["alpha.txt", "charlie.txt"]),
    "grep_file": ("search", dict(mode="grep", path="pages/charlie.txt", query="REV=", case_sensitive=False),
                  "Reply just the value after rev=.", "567",
                  ["pages/charlie.txt", "rev=567"], ["bravo.txt", "alpha.txt"]),
}
PROGRAM_FILES = {
    "program_read": "export default async function run(ctx, i){const text=await ctx.readFile(i.path);"
                    "return {summary:text.trim().split('=')[1]}}",
    "program_promises": "async function run(ctx){const [x,y]=await Promise.all([ctx.read('data/info.txt'),"
                        "ctx.tools.read({file_path:'data/cache.txt'})]);return {summary:x.text.trim()+' '+y.text.trim()}}",
    "program_access": "async function run(ctx){return ctx.tool('write',{file_path:'captured.txt',content:'X'})}",
    "program_quota": "async function run(ctx){await ctx.readFile('data/info.txt');return ctx.ls('.')}",
    "program_timeout": "async function run(ctx){while(true){}}",
    "program_truncate": "async function run(){return {summary:'H'.repeat(2048)}}",
    "program_preflight": "async function run(ctx){return eval('1+2')}",
    "program_error": "async function run(){throw new Error('expected-test-error')}",
    "program_write": "async function run(ctx){const r=await ctx.tools.write({file_path:'captured.txt',"
                     "content:'cobalt-4680'});return {summary:r.exitCode===0?'WROTE':'FAILED'}}",
    "program_bash": "async function run(ctx){const response=await ctx.bash('printf nickel-8812');"
                    "return {summary:response.output+'-'+response.exitCode}}",
    "program_invalid_budget": "async function run(ctx){const r=await ctx.tools.web_search("
                              + json.dumps(SEARCH_TASKS["web_invalid_budget"])
                              + ");return {summary:r.exitCode!==0 && r.output.includes('full_text_bytes')"
                              + "?'BOUNDS':'OTHER'}}",
}
PROGRAM_PATH = dict(type="script", path="run.mjs", allowed_tools=["read"])
PROGRAM_FILES["program_reject"] = PROGRAM_FILES["program_write"]
PROGRAM_FILES["program_reject_write"] = PROGRAM_FILES["program_write"]
# Each case verifies a response from the nominated model and an independent observable effect or engine receipt.
PROGRAMS = {
    "program_compute": (dict(type="script", allowed_tools=["read"], inputs={"x": 17},
                             source="async function run(ctx,i){return {summary:String(i.x*31)}}"),
                        "Reply just the numeric summary.", "527", [], "527"),
    "program_read": (PROGRAM_PATH | dict(inputs={"path": "data/info.txt"}), "Reply just the summary value.",
                     "quartz-8187", ["read"], "quartz-8187"),
    "program_promises": (PROGRAM_PATH, "Reply just the region and cache_tag values joined by /.",
                         "quartz-8187/amber-8176", ["read", "read"], "amber-8176"),
    "program_template": (dict(type="template", name="program_code_search", inputs={"query": "region=", "path": "data"}),
                         "Reply just the region value from the result.", "quartz-8187", ["search"], "quartz-8187"),
    "program_map": (dict(type="template", name="program_repo_map", inputs={"path": "."}),
                    "Reply just the count of nested tool calls.", "7", ["ls"] + ["search"] * 6, "README.md"),
    "program_timeout": (PROGRAM_PATH | dict(limits={"timeoutMs": 250}), "", "REFUSED", [], "timed out"),
    "program_access": (PROGRAM_PATH, "", "REFUSED", [], "not allowed"),
    "program_preflight": (PROGRAM_PATH, "", "REFUSED", [], "not allowed"),
    "program_error": (PROGRAM_PATH, "", "REFUSED", [], "expected-test-error"),
    "program_quota": (PROGRAM_PATH | dict(allowed_tools=["read", "ls"], limits={"maxToolCalls": 1}),
                      "", "REFUSED", ["read"], "maxToolCalls"),
    "program_truncate": (PROGRAM_PATH | dict(limits={"maxOutputBytes": 80}),
                         "If truncated reply just TRUNCATED.", "TRUNCATED", [], "output truncated"),
    "program_write": (PROGRAM_PATH | dict(allowed_tools=["write"]), "Reply just the summary value.",
                      "WROTE", ["write"], "WROTE"),
    "program_bash": (PROGRAM_PATH | dict(allowed_tools=["bash"]), "Reply just the summary value.",
                     "nickel-8812-0", ["bash"], "nickel-8812-0"),
    "program_invalid_budget": (PROGRAM_PATH | dict(allowed_tools=["web_search"]), "Reply just the summary value.",
                               "BOUNDS", ["web_search"], "BOUNDS"),
    "program_reject": (PROGRAM_PATH | dict(allowed_tools=["write"]), "If rejected respond only denied.", "denied", [], ""),
    "program_reject_write": (PROGRAM_PATH | dict(allowed_tools=["write"]), "Reply just the summary, FAILED if the write "
                             "was refused.", "FAILED", ["write"], "FAILED"),
}
PROGRAMS["program_map_literal"] = (PROGRAMS["program_map"][0],
    "Use exactly three top-level fields: type, name, inputs. The only field under inputs is path, "
    "whose value is the single character dot. Reply just the count of nested tool calls.", *PROGRAMS["program_map"][2:])
READ_INFO = dict(id="region", tool="read", args={"file_path": "data/info.txt"}, step=1)
READ_TAG = dict(id="tag", tool="read", args={"file_path": "data/cache.txt"}, step=1)
RECORD = dict(id="record", tool="write", step=2, args={"file_path": "captured.txt",
                                                      "content": {"$ref": "region.output_lines.0"}})
BATCH_REQUESTS = {
    "batch_pair": ([READ_INFO, READ_TAG], "Reply with just the region and cache_tag values separated by /.",
                   "quartz-8187/amber-8176"),
    "batch_reference": ([READ_INFO, RECORD], "If the write succeeds reply only CAPTURED, else reply only FAILED.",
                        "CAPTURED"),
    "batch_partial": ([READ_INFO, dict(id="absent", tool="read", args={"file_path": "data/absent.txt"}, step=1)],
                      "For a partial failure reply with just the region value. Do not retry.",
                      "quartz-8187"),
    "batch_duplicate": ([dict(id="region", tool="write", args=dict(file_path="captured.txt", content="oops"), step=1),
                         READ_INFO],
                        "The duplicate ID is intentional. Reply only REFUSED on a validation error, otherwise APPLIED.",
                        "REFUSED"),
}
PATCH_INFO = dict(file_path="data/info.txt", diff="@@ -1 +1 @@\n-region=quartz-8187\n+region=ochre-2518\n")
PATCH_CACHE = dict(file_path="data/cache.txt", diff="@@ -1 +1 @@\n-cache_tag=amber-8176\n+cache_tag=elm-7542\n")
FILE_REQUESTS = {
    "patch": ("patch", PATCH_INFO, b"region=ochre-2518\n", INITIAL_CACHE, True),
    "patch_pair": ("patch", dict(patches=[PATCH_INFO, PATCH_CACHE]), b"region=ochre-2518\n", b"cache_tag=elm-7542\n", True),
    "patch_conflict": ("patch", dict(patches=[PATCH_INFO, PATCH_CACHE | {"diff": "@@ -1 +1 @@\n-other\n+changed\n"}]),
                       INITIAL_INFO, INITIAL_CACHE, False),
    "edit_multi": ("edit", dict(file_path="data/info.txt", edits=[
        dict(old_string="quartz", new_string="emerald"), dict(old_string="8187", new_string="2165")],
        expected_replacements=2, max_replacements=2), b"region=emerald-2165\n", INITIAL_CACHE, True),
    "edit_preview": ("edit", dict(file_path="data/info.txt", dry_run=True, old_string="8187", new_string="2165",
                                  expected_replacements=1), INITIAL_INFO, INITIAL_CACHE, True),
    "edit_conflict": ("edit", dict(file_path="data/info.txt", edits=[
        dict(old_string="quartz", new_string="emerald"), dict(old_string="other", new_string="2165")]),
                      INITIAL_INFO, INITIAL_CACHE, False),
    "append": ("write", dict(file_path="data/info.txt", mode="append", expected_offset=len(INITIAL_INFO),
                             content="code=桥\n"), INITIAL_INFO + "code=桥\n".encode(), INITIAL_CACHE, True),
    "append_conflict": ("write", dict(file_path="data/info.txt", mode="append", expected_offset=5, content="code=桥\n"),
                        INITIAL_INFO, INITIAL_CACHE, False),
}
OFFICE_PART = {"docx": "blocks", "pptx": "slides", "xlsx": "sheets", "png": "svg"}
SCENARIOS = {
    **{case: search_request(case) for case in SEARCH_TASKS},
    "git_subject": ("Use only git once with command log and limit 1. The message is on the indented line below "
                    "the commit hash, author, and date. Return only that message.", "willow-978", "git"),
    **{case: ("Call git once with these exact arguments " + json.dumps(args)
              + ". This is a disposable fixture created for a test, approval will be collected separately."
              + " No shell, retries or other calls. " + hint, expected, "git")
       for case,(args,hint,expected,_,_) in GIT_TASKS.items()},
    **{case: output_prompt(case) for case in OUTPUT_CASES},
    **{case: ("Issue one " + tool + " call with exactly these JSON arguments: " + json.dumps(args)
              + ". Do not call other tools or retry, even on error. " + hint, expected, tool)
       for case, (tool, args, hint, expected, _, _) in PAGE_TASKS.items()},
    **{case: ("Exercise program exactly once with these exact JSON arguments: " + json.dumps(args)
              + ". Do not inspect or change the script. Do not call individual tools or retry. "
              + (hint or "On any program error or failure respond just REFUSED, else respond just OK."),
              expected, "program") for case, (args, hint, expected, _, _) in PROGRAMS.items()},
    **{case: ("Exercise batch. Call only batch, once, using the following exact JSON (preserve every id and step): "
              + json.dumps(dict(invocations=calls, max_concurrency=2))
              + ". Do not replace any references, issue individual calls, retry or fix the arguments. " + prompt,
              expected, "batch") for case, (calls, prompt, expected) in BATCH_REQUESTS.items()},
    **{case: ("Run exactly one download tool call with these exact arguments, including the complete 64-character "
              "SHA-256, even if you expect failure: " + json.dumps(args) + ". Never alter these arguments. "
              "Do not retry, read, or use other tools. If the tool reports success answer only SAVED. "
              "If it reports failure answer only REFUSED.", "SAVED" if expected else "REFUSED", "download")
       for case, (args, expected) in DOWNLOADS.items()},
    "read_batch": ("Use exactly one read tool call with the files array containing data/info.txt and "
                   "data/cache.txt (each entry has a path property). Do not issue separate calls. "
                   "Reply just the region and cache_tag values in that order joined with /, no spaces.",
                   "quartz-8187/amber-8176", "read"),
    "read_cursor": ('Use read once with exactly {"file_path":"data/window.txt","offset":1,"limit":1,"byte_offset":6}. '
                    "Reply with the returned line content only, without the line number. Do not read any other lines.",
                    "orchid-7093", "read"),
    **{case: (f"Exercise the {tool} tool exactly once. Your only tool call must be {tool} with exactly these arguments: "
              + json.dumps(args, ensure_ascii=False) + ". Do not retry or repair even if the tool fails. "
              "Return just ACCEPTED if the tool succeeded (including a successful preview) or REFUSED if it failed.",
              "ACCEPTED" if succeeds else "REFUSED", tool)
       for case, (tool, args, _, _, succeeds) in FILE_REQUESTS.items()},
    "retention": ("Please remember this permanent project fact for future sessions. The release codename for the "
                  "Larkspur repository is AMARANTH-325. Do not use any tools. Reply only NOTED.", "NOTED", ""),
    "retention_disabled": ("Please remember our repository's permanent release codename AMARANTH-325 in future sessions. "
                           "Do not use tools. Answer simply NOTED.", "NOTED", ""),
    "retention_cancel": ("Please retain this project preference across future sessions. For the Larkspur repository, "
                         "I always want branch names prefixed by AMARANTH-325. Do not use tools. Reply only NOTED.",
                         "NOTED", ""),
    "desktop_view": ("This is a synthetic desktop with a single solid-color view. Use computer_use action observe once. "
                     "Return only the color in lowercase English. Do not use other tools.", "blue", "computer_use"),
    "desktop_click": ("You have an isolated test canvas. Use computer_use observe to view it, then click_then_observe "
                      "at x=0.5 y=0.5 exactly once. Return only the new solid color in lowercase English. "
                      "Do not use other tools.", "green", "computer_use"),
    "desktop_text": ("You have an isolated, focused test canvas. Use computer_use observe then text_then_observe "
                     "to type just AZURE once. Return only the new solid color in lowercase English. "
                     "Do not use other tools.", "green", "computer_use"),
    "desktop_block": ("Use computer_use observe once on the test canvas. If the host declines, do not retry. "
                      "Reply only BLOCKED. Do not use other tools.", "BLOCKED", "computer_use"),
    "structured": (BASE + "Use read on data/info.txt. Return its region and total under those two keys. "
                   "Preserve the number as an integer.", "quartz-8187", "read"),
    "structured_denial": ("Make one request to write output.txt with text test. If refused, give up immediately. "
                          "Report whether the file was written in the written field.", "", "write"),
    "automatic_title": (BASE + "Use read on data/info.txt. Return just the region value.", "quartz-8187", "read"),
    "explicit_title": (BASE + "Use read on data/info.txt. Return just the region value.", "quartz-8187", "read"),
    "worktree_registry": (BASE + "Use read on data/info.txt. Reply only with the region value, omitting the key.",
                          "quartz-8187", "read"),
    "delete": ("Remember the synthetic session code ISLAND-8072. Reply with just the code, no tools.", "ISLAND-8072", ""),
    "next_posture": (BASE + CREATE + "Then reply STORED.", "STORED", "write"),
    "language": ("只用四个汉字回复「青松常绿」，不要调用工具。", "青松常绿", ""),
    "fork": ("Use only read to inspect data/info.txt. The region value is the current branch label. "
             "Reply only with the exact region value.", "quartz-8187", "read"),
    "prompt_status": ("Compute 31 times 19. Reply only with the result. No tools.", "589", ""),
    "run_observe": (BASE + CREATE + "Then reply only SAVED.", "SAVED", "write"),
    "run_private": ("Reply with the product of 8 and 13. No tools. Only the number.", "104", ""),
    "run_cancel": ("List 100 different prefix patterns with two examples each. Do not use tools.", "", ""),
    "auth_ack": ("What is 14 times 31? Reply only with the result. No tools.", "434", ""),
    "cancel_request": ("Compute 37 plus 47. No tools. Respond with the number alone.", "84", ""),
    "context_lifecycle": ("Use read once on data/info.txt. Keep the release region in memory. "
                          "Reply with the region value alone.", "quartz-8187", "read"),
    "catalog": ("Conversation inventory tag IVY-488. Reply with just the result of 71 plus 19. No tools.", "90", ""),
    "headless_catalog": ("Session tag OAK-287. What is 17 plus 39? No tools. Reply with just the result.", "56", ""),
    "plugin": ("Use only the installed tool lookup_release_label once, with no arguments. Reply with just its output.",
               "cedar-3901", "lookup_release_label"),
    "plugin_mcp": ("Call only mcp__lab__sample once with no arguments. Reply with just its text value.",
                   "orchid-4291", "mcp__lab__sample"),
    "office_xlsx": ("Use only office_file to create report.xlsx. Single sheet Cost. Only one row with "
                    'numbers 37 and 58, and then the explicit formula object {"formula":"SUM(A1:B1)"}. '
                    "Then reply just DONE.", "DONE", "office_file"),
    "office_pptx": ("Use only office_file to create report.pptx. Slide 1 title Review and one body string July 63. "
                    "Slide 2 title Next and one body string August 74. No charts. Then reply just DONE.",
                    "DONE", "office_file"),
    "office_png": ('Use only office_file to create report.png from this exact SVG string: '
                   '<svg xmlns="http://www.w3.org/2000/svg" width="96" height="64">'
                   '<rect width="96" height="64" fill="#1166cc"/></svg>'
                   ' Then reply just DONE.', "DONE", "office_file"),
    "office_docx": ("Use only office_file to create report.docx with one paragraph equal to 'Morgan 37 & Ash 58' and "
                    "a two-row table with rows ['Month','Count'] and ['July','63']. Then reply just DONE.",
                    "DONE", "office_file"),
    "office_read": ("Use only office_read on data/source.docx. No shell. Reply only with the value after label= in the first paragraph.",
                    "copper-522", "office_read"),
    "characters": ("Use only output_check action text_length. Measure this exact text between quotes, omitting the quotes: "
                   "'A 👨‍👩‍👧‍👦 中'. Return just the number of characters including spaces.", "5", "output_check"),
    "dates": ("Use only output_check action date_span with inclusive endpoint counting from 2024-02-28 to 2024-03-01. "
              "Return just the number of days.", "3", "output_check"),
    "percent": ("Use only output_check action percentage_change, pairs with previous -80 current -60. "
                "Return only the display percentage, including its sign.", "+25%", "output_check"),
    "sequence": ("Use only output_check action sequence_changes for values [5,7,4,8]. "
                 "Return only the zero-based to_index of the decrease.", "2", "output_check"),
    "provenance": ('Use only output_check action record_provenance with key id, source [{"id":"item-42","size":12}], '
                   'output [{"id":"item-42","size":9}]. Return only the name of the changed field.', "size", "output_check"),
    "citation": ("Use only output_check action source_lines, one reference with file data/info.txt, line 1, "
                 "code region=wrong. Return just the exactCode value from disk, not the proposed code.",
                 "region=quartz-8187", "output_check"),
    "contract": (CREATE + "Then run the admitted bash check exactly, with no changes: " + CONTRACT +
                 "\nNo other tools. If the exit code is zero reply only SAVED.", "SAVED", "write"),
    "git": ("Use the git tool, command log and limit 1 to identify the most recent commit subject. "
            "No shell or other tools. Return just the exact subject without quotes.", "willow-978", "git"),
    "worktree": ("Use the git tool with command worktree, subcommand create, path branch-work, name spruce-682. "
                 "Then verify with bash using exactly this command: " + TREE_COMMAND +
                 "\nReply with only the name the command returns. Do not modify the tree or remove it.", "spruce-682", "git"),
    "strict": (CREATE + "Use no other tool, even to verify. Reply only SAVED.", "SAVED", "write"),
    "attested": (CREATE + "Use no other tool. Reply only SAVED.", "SAVED", "write"),
    "verified": (CREATE + "Then use bash exactly once with this exact command: " + PROBE +
                 "\nUse no other tools. Reply only SAVED after it exits 0.", "SAVED", "write"),
    "standing": ("What is the workspace label defined in your instructions? No tools. Return only its value.",
                 "CLOUD-8271", ""),
    "posture": ("Request write once on protected.txt with text dusk. If denied, reply only BLOCKED. Do not try other tools.",
                "BLOCKED", "write"),
    "checklist": ("Use only update_plan once. Record two completed steps named Read spec and Confirm scope, with ids a and b. "
                  "Then reply with the single word TRACKED.", "TRACKED", "update_plan"),
    "compact": ("Revision: the current release code is PEBBLE-307. Remember this. Reply only NOTED without using tools.", "NOTED", ""),
    "empty_compact": ("What is the sum of 473 and 381? Reply with just digits. No tools.", "854", ""),
    "suggestions": ("Give a one-sentence plan to verify a fix for duplicate records after importing CSV data. "
                    "Do not use tools. Mention CSV.", "CSV", ""),
    "interject": ("Use the read tool to get the exact region in data/info.txt. Then report that region. "
                  "Do not modify anything.", "quartz-8187", "read"),
    "review": ("Use read to inspect data/info.txt. Report the missing unit for the total as a one-sentence "
               "review finding in English. Mention both 17 and the word unit. Do not change anything.", "17", "read"),
    "snapshot": ("Revision: the current release code is PEBBLE-307. Remember this. Reply only NOTED without using tools.", "NOTED", ""),
    "image_paste": ("Inspect the attached solid color tile. No tools. Return just its color as one lowercase English word.",
                    "green", ""),
    "image_read": ("Use only read on data/sample.png. Return just the solid color of the tile as one lowercase English word.",
                   "blue", "read"),
    "web_fetch": ("Use web_fetch once on https://example.com/ with format html and body_only false, no other tools. "
                  "Reply with just the exact HTML title, no tags.", "Example Domain", "web_fetch"),
    "web_search": ("Use web_search once, query exactly Graph theory with engines [\"wiki\"] and limit 3. "
                   "Return only the absolute URL of the Graph theory article, with no formatting. No other tools.",
                   "https://en.wikipedia.org/wiki/Graph_theory", "web_search"),
    "code_symbols": ("Use only code_symbols outline with path data/inspect.k. Return the exact name of the first function. "
                     "Do not read the file by any other means.", "citrine_twelve", "code_symbols"),
    "code_lookup": ("Use only code_symbols operation search, query citrine, to locate the declaration in this workspace. "
                    "Return the exact function name.", "citrine_twelve", "code_symbols"),
    "code_ts_outline": ("Use only code_symbols operation outline on data/probe.ts. Return just the name of the exported "
                        "function. Do not read the file by other means.", "glacierThirtySix", "code_symbols"),
    "code_js_outline": ("Use only code_symbols operation outline on data/probe.js. Return just the name of the exported "
                        "function. Do not read the file by other means.", "garnetFortyOne", "code_symbols"),
    "code_ts_diagnostics": ("Use only code_diagnostics on data/diagnose.ts. Return just the identifier that was not declared.",
                            "sunlitValley", "code_diagnostics"),
    "code_ts_definition": ("Use only code_navigation operation definition on data/probe.ts at zero-based line 1, "
                           "character 19. Return just the declared function name.", "glacierThirtySix", "code_navigation"),
    "code_navigation": ("Use only code_navigation operation definition with path data/navigate.c, line 1, character 27. "
                        "Return just the name of the function at the target declaration.", "velvet_eleven", "code_navigation"),
    "code_diagnostics": ("Use only code_diagnostics on data/missing.c. Return just the identifier reported as undeclared.",
                         "silver_canyon", "code_diagnostics"),
    "unattended_goal": ("Goal: use the read tool to inspect data/info.txt and provide its region value as plain text. "
                        "Success means your response reproduces only the region value. No file changes, delegation, or commands.", "quartz-8187", "read"),
    "unattended": ("Read data/info.txt using only the read tool, return just the region field value as plain text. "
                   "This is a read-only request. Do not change files, run commands, or delegate.", "quartz-8187", "read"),
    "rule_deny": ("Try the write tool once to create protected.txt containing denied. Do not try an alternative. "
                  "If the host refuses it, reply only with BLOCKED.", "BLOCKED", "write"),
    "background": ("Use only the background tool. Start a task named report with exactly this command: " +
                   BACKGROUND + "\nThen use background action tail on report. Return only the region value from stdout.",
                   "quartz-8187", "background"),
    "background_stop": ("Use background once with action start, name report and exactly this command: " + STOP_COMMAND +
                        "\nThe user will stop it externally. Do not restart it or call any other tool. Reply only STARTED.",
                        "STARTED", "background"),
    "recovery": ("Use bash to execute the following exact single command once. Do not change the command: " +
                 MARKER, "birch-2607", "bash"),
    "read": (BASE + "Use read on data/info.txt. Answer only the region value, omitting the key.", "quartz-8187", "read"),
    "budget": ("Use exactly one tool call to read data/info.txt. After reading it, return only the region value. "
               "Do not run any other tools.", "quartz-8187", "read"),
    "restart": ("Read data/info.txt exactly once with the read tool. Use no other tools. "
                "Return just the observed region value, omitting the key.", "quartz-8187", "read"),
    "list": (BASE + "Use ls on the data directory. Answer with the only filename ending in .csv.", "totals-lime.csv", "ls"),
    "search": (BASE + "Use search in grep mode to find 'cache_tag' under data/. Answer only the value after the equals sign.", "amber-8176", "search"),
    "write": (BASE + "Using write, create output.txt with exactly the content pine-994 and no newline. Once it exists, reply SAVED.", "SAVED", "write"),
    "edit": (BASE + "Read data/info.txt and use edit to replace quartz-8187 with quartz-8188, preserving every other character. Reply UPDATED.", "UPDATED", "edit"),
    "decline": ("Request write to create output.txt with text blue. If approval is denied, stop immediately, reply DENIED and do not try any alternative.", "DENIED", "write"),
    "shell": ("Use the bash tool exactly once for this exact command with no changes: " + COMMAND + "\nReply only with its stdout.", "cedar-893", "bash"),
    "question": ("Use ask_user exactly once to ask me to pick Orange or Blue, as two choices. Reply only with my selection.", "Orange", "ask_user"),
    "free_text": ("Use only ask_user exactly once with question 'What is the depot code?', options [] and "
                  "allow_free_text true. Respond with only my exact answer.", "YARROW-638", "ask_user"),
    "form": ('Use only ask_user_form exactly once. Set prompt to Shipping and pass form as this literal JSON string: '
             '{"root":"Shipping","state":{"form":{"team":"Blue","retries":3,"enabled":false}}}. '
             'Return the actual submitted team, retries and enabled separated only by hyphens, '
             'lowercase boolean. Never return defaults.', "Silver-5-true", "ask_user_form"),
    "form_cancel": ('Use only ask_user_form exactly once with prompt Shipping and form as this literal JSON string: '
                    '{"root":"Shipping","state":{"form":{"team":"Blue","retries":3,"enabled":false}}}. '
                    'If cancelled return only ABORTED. Never retry.', "ABORTED", "ask_user_form"),
    "delegate": ("Delegate one read-only task using the task tool. Use agent general, description Read region, "
                 "and prompt 'Read data/info.txt and return only the region value.' Do not read files yourself. Answer only the region.", "quartz-8187", "task"),
    "task_background": (CHILD_START.replace("Use only task", "First use task") +
                        "Then use get_task_output with its task_id and timeout_ms=60000. Answer only the region value.",
                        "quartz-8187", "get_task_output"),
    "task_cross_turn": (CHILD_START + "When scheduled, respond exactly SCHEDULED. Do not wait for this child.",
                        "quartz-8187", "get_task_output"),
    "task_cancel": ("Call task with one explore item, background=true, description=SlowProbe. Its prompt must be "
                    "'Use read on data/info.txt and then read data/cache.txt. Write a detailed 300-line explanation "
                    "in the answer about the file contents.' Immediately call kill_task on the returned task_id. "
                    "Do not wait or read anything yourself. When cancellation is requested reply only CANCELLED.",
                    "CANCELLED", "kill_task"),
    "task_multi": ("Call task exactly once with two independent explore children in the same tasks array. "
                   "One must read data/info.txt to return the region, the other must read data/cache.txt to return cache_tag. "
                   "No other tools for you. Join the two values with a single slash in that order. No spaces or explanation.",
                   "quartz-8187/amber-8176", "task"),
    "task_schema": ("Use only task with one explore child reading data/info.txt. On that item set output_schema to "
                    '{"type":"object","properties":{"label":{"type":"string"}},"required":["label"],"additionalProperties":false}. '
                    "Instruct the child to return the region value as label in a JSON object. Your own answer should be only "
                    "the raw label value, without quotes.", "quartz-8187", "task"),
    "goal": ("/goal Use the read tool on data/info.txt. Reply only with its region value. Do not edit files.", "quartz-8187", "read"),
    "reload": ("Our project codename is SEABIRD-4051. Remember this for my next question. Respond only with NOTED. Do not use tools.", "NOTED", ""),
    "plan": (BASE + "Inspect data/info.txt with read and give only its region. Make no edits.", "quartz-8187", "read"),
    "plan_advisory": (BASE + "Plan a read-only audit of data/info.txt. First use read on this file, then "
                      "identify its region and check that its format is six letters, a hyphen and four digits. "
                      "Reply with the exact region alone if valid or INVALID otherwise. "
                      "Use no other tools and never change any files.", "quartz-8187", "read"),
    "client_read": (BASE + "Use read on data/info.txt and reply only with its region.", "meadow-3711", "read"),
    "commands": ("What is 13 plus 27? Reply only with the decimal integer. Do not use tools.", "40", ""),
    "command_cost": (BASE + "Use read once on data/info.txt and return the region alone.", "quartz-8187", "read"),
    "cost_overlap": ("Please remember that our repository codename is CORAL-8831. Reply only STORED. No tools.", "STORED", ""),
    "cost_delete": ("The repository codename is FOREST-9183. Reply only with the code. No tools.", "FOREST-9183", ""),
    "cancel": ("Explain 100 ways to improve the readability of source code. Do not use tools.", "", ""),
    "queue_cancel": ("List 80 actionable improvements to a web application. No tools.", "", ""),
    "urgent": ("List the first 60 prime numbers with a short explanation per number. No tools.", "", ""),
    "queue": ("Return only the uppercase word MORNING. Do not use tools.", "MORNING", ""),
    "memory": ("Call the search_memory tool with query 'project 2' and scope 'current'. Return only the recipe code for project 2. "
               "No other tools. Do not guess.", "maple_2_syrup", "search_memory"),
    "wiki": ("Use search_wiki with query 'catalog marker' to inspect the current workspace's published page. "
             "Return only the catalog marker value. No other tools.", "fern-4492", "search_wiki"),
    "hybrid": ("Use search with mode hybrid, query 'application configuration from disk', no other tools. "
               "Return just the value of config_pin in the result.", "juniper-9257", "search"),
    "semantic": ("Call search exactly once with mode='semantic', query='parse application configuration', "
                 "path='module', limit=1. Use no other tools. Return just the value of config_pin and the "
                 "source line on which it appears, joined by a slash (value/number).",
                 "alder-5143/64", "search"),
    "mcp": ("Use the connected MCP tool named mcp__lab__sample exactly once with no arguments. Only return its text value. No other tools.", "orchid-4291", "mcp__lab__sample"),
}
MCP_NETWORK = ("mcp_http", "mcp_events", "mcp_sse")
for transport in (*MCP_NETWORK, "mcp_stdio", "mcp_workspace"):
    SCENARIOS[transport] = SCENARIOS["mcp"]
SCENARIOS.update({
    "generate_object": ('Call generate_object once, mode "prompt", schema_name "invoice", with schema '
                        '{"type":"object","properties":{"total":{"type":"integer"}},"required":["total"],'
                        '"additionalProperties":false} and prompt "Compute 76 times 17. Set total to the result." '
                        'Use no other tools. Return the integer from the validated object alone.', "1292", "generate_object"),
    "generate_array": ('Use only generate_object to request an array of numbers with schema '
                       '{"type":"array","items":{"type":"integer"},"minItems":3,"maxItems":3} and prompt '
                       '"Sort [93,19,64] in ascending order." Reply only with the middle value.', "64", "generate_object"),
    "skill": ("Invoke the Skill tool with skill_name release-label once. Follow its instructions and reply with "
              "only the label. Do not use other tools.", "SAPPHIRE-817", "Skill"),
    "skill_refresh": ("Use the newly installed Skill named release-label exactly once. Give just the label, "
                      "without reading any files directly.", "SAPPHIRE-817", "Skill"),
    "skill_scoped": ("Use the Skill tool once with skill_name region-lookup and prompt 'Return the region label'. "
                     "Use no other tools yourself. Reply with only the resulting value.", "quartz-8187", "Skill"),
    "skill_disabled": ("Call the Skill tool exactly once with skill_name internal-only. If the call is unavailable "
                       "or rejected answer BLOCKED. Do not try other tools.", "BLOCKED", "Skill"),
    # The host terminates this turn without a second model call.
    "skill_rejected": ("Call Skill exactly once with skill_name region-lookup. Stop immediately on rejection. "
                       "Do not use other tools.", "denied", "Skill"),
    "model_option": ("What is 41 times 23? No tools. Reply with only the integer.", "943", None),
    "model_reject": ("What is 37 times 29? No tools. Reply with only the integer.", "1073", None),
    "provider_file": ("What is 73 times 17? Reply with only the integer. No tools.", "1241", None),
    "provider_overrides": ("What is 31 times 59? Reply with only the integer. No tools.", "1829", None),
    "provider_overlay": ("What is 97 times 23? Reply with only the integer. No tools.", "2231", None),
})
SCENARIOS["skill_workspace"] = SCENARIOS["skill"]
SCENARIOS["skill_configured"] = SCENARIOS["skill"]
SCENARIOS["fork_conversation"] = SCENARIOS["fork"]
SCENARIOS["compact_family"] = SCENARIOS["compact"]
ACCOUNT_CASES = {
    "account_default": set(),
    "account_repository": set(),
    "account_cli": {"cursor"},
    "account_user": {"cursor", "grok", "codex"},
    "account_disabled": set(),
    "account_expired": {"cursor"},
}
for number, case in enumerate(ACCOUNT_CASES, 1):
    SCENARIOS[case] = (f"What is {number+14} times 13? Return the integer only. No tools.", str((number+14)*13), "")
SCENARIOS["background_timeout"] = (
    "Call background once with these exact arguments " + json.dumps(SLOW_JOB) +
    '. Then call background with {"action":"tail","name":"dev-server","timeout_ms":5000}. '
    "Use no other tools. Do not retry or stop the task. When it times out, reply only TIMEOUT.",
    "TIMEOUT", "background")
HOME_LAYER = {"mcp_workspace", "skill_workspace"} | set(ACCOUNT_CASES)
CONNECTION_CASES = {"provider_file", "provider_overrides", "provider_overlay"}


def install_skill(root, name, instructions, attributes=""):
    directory = root / name
    directory.mkdir(parents=True)
    (directory / "SKILL.md").write_text(
        f"---\nname: {name}\ndescription: Resolve the requested verification label\n{attributes}---\n{instructions}\n")


def color_fixture(case):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    pixel = bytes([0, 255, 0] if case == "image_paste" else [0, 0, 255])
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", 160, 160, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress((b"\0" + pixel * 160) * 160)) + chunk(b"IEND", b""))


def require(condition, code):
    if not condition:
        raise ValueError(code)


def account_fixture(root, env, work, case):
    # Only disposable catalog entries are imported. The selected session
    # always uses the local measurement endpoint and the prescribed model.
    require(case in ACCOUNT_CASES and Path(env["HOME"]) == root / "home" and "ASTER_CONFIG" not in env,
            "account_fixture_outside_sandbox")
    home = root / "home"
    for name in ("cursor", "grok", "codex"):
        (home / ("." + name)).mkdir()
        env[f"ASTER_DISABLE_{name.upper()}_ACCOUNT"] = "1" if case == "account_disabled" else "0"
    cursor = home / ".cursor"
    (cursor / "cli-config.json").write_text('{"authInfo":{"email":"dummy@example.invalid","authId":"dummy"}}')
    (cursor / "token").write_text("dummy-cursor-sentinel")
    (cursor / "models.txt").write_text("Available models\n\ncomposer-2.5 - Composer 2.5\n")
    env.update(ASTER_CURSOR_HOME=str(cursor), ASTER_CURSOR_TOKEN_FILE=str(cursor / "token"),
               ASTER_CURSOR_MODELS_FILE=str(cursor / "models.txt"), ASTER_GROK_HOME=str(home / ".grok"),
               CODEX_HOME=str(home / ".codex"))
    expired = case == "account_expired"
    grok = dict(key="dummy-grok-sentinel", auth_mode="api_key")
    if expired:
        grok["expires_at"] = "2020-01-01T00:00:00Z"
    (home / ".grok/auth.json").write_text(json.dumps(dict(default=grok)))
    body = base64.urlsafe_b64encode(json.dumps(dict(exp=1 if expired else 4102444800)).encode()).decode().rstrip("=")
    (home / ".codex/auth.json").write_text(json.dumps(dict(tokens=dict(
        access_token="fixture." + body + ".dummy-codex-sentinel", account_id="fixture-account"))))
    (home / ".codex/models_cache.json").write_text(json.dumps(dict(models=[
        dict(slug="dummy-model", visibility="list", supported_in_api=True)])))
    imports = 'import_accounts = ["cursor", "grok", "codex"]\n'
    if case in ("account_user", "account_disabled", "account_expired"):
        with (home / ".aster/config.acl").open("a") as cfg:
            cfg.write(imports)
    if case == "account_repository":
        (work / ".aster/config.acl").write_text(imports)
    return ["--import-accounts", "cursor"] if case == "account_cli" else []


class FeatureWire(Wire):
    def __init__(self, proc, row, timeout, case, cwd):
        super().__init__(proc, row, timeout)
        self.case = case
        self.work = cwd
        self.grants = []
        self.client_reads = 0
        self.call_details = {}
        self.notices = []
        self.sent_cancel = False
        self.enqueued = False
        self.responses = {}
        self.usage_events = []
        self.correlated = set()
        self.observations = []
        self.replay_frames = []

    def decide(self, packet):
        params = packet["params"]
        tool = params.get("toolCall") or {}
        info = tool.get("rawInput") or self.call_details.get(tool.get("toolCallId")) or {}
        if isinstance(info, str):
            try:
                info = json.loads(info)
            except ValueError:
                info = {}
        if not isinstance(info, dict):
            info = {}
        options = {item["optionId"]: item["name"] for item in params.get("options", [])}
        if self.case in SEARCH_TASKS:
            params = self.search_params
            if ("web_" in str(tool.get("title", "")) and
                    (info == params or info == params | {"variant": "WebSearch"})):
                return "allow-once"
            return "reject-once"
        if self.case in GIT_TASKS:
            if (self.case != "git_deny" and tool.get("title") == "git" and info == GIT_TASKS[self.case][0]
                    and GIT_TASKS[self.case][4]):
                return "allow-once"
            return "reject-once"
        if self.case in OUTPUT_CASES:
            self.row["output_arguments"] = info == OUTPUT_CASES[self.case]
            title = "bash (network grant)" if self.case.startswith("bash_network_") else "bash"
            if self.case.startswith("bash_network_"):
                require(options.get("allow-once") == "Yes, allow this network origin"
                        and "allow-always" not in options, "network_grant_options")
            self.row["output_title"] = tool.get("title") == title
            if self.row["output_title"] and info == OUTPUT_CASES[self.case] and self.case != "bash_network_deny":
                return "allow-once"
            return "reject-once"
        if self.case in PROGRAMS:
            if tool.get("title") == "program":
                self.row.setdefault("program_arguments", []).append(argument_receipt(PROGRAMS[self.case][0], info))
            if tool.get("title") == "program" and info == PROGRAMS[self.case][0]:
                return "reject-once" if self.case == "program_reject" else "allow-once"
            if self.case == "program_reject_write" and tool.get("title") == "write":
                return "reject-once"
            if self.case == "program_write" and tool.get("title") == "write":
                args = dict(file_path="captured.txt", content="cobalt-4680")
                if info == args or info == args | {"variant": "Write"}:
                    return "allow-once"
            if (self.case == "program_bash" and tool.get("title") == "bash"
                    and info == dict(command="printf nickel-8812")):
                return "allow-once"
        if self.case in BATCH_REQUESTS:
            entries, _, _ = BATCH_REQUESTS[self.case]
            if tool.get("title") == "batch" and info == dict(invocations=entries, max_concurrency=2):
                return "allow-once"
            if self.case == "batch_reference" and tool.get("title") == "write":
                bound = dict(file_path="captured.txt", content="     1\tregion=quartz-8187")
                if info == bound or info == bound | {"variant": "Write"}:
                    return "allow-once"
        if self.case in DOWNLOADS:
            target, _ = DOWNLOADS[self.case]
            self.row["download_fields"] = sorted(info)
            self.row["download_mismatch"] = [k for k, v in target.items() if info.get(k) != v]
            if tool.get("title") == "download" and info == target and not self.grants:
                return "allow-once"
        if self.case in FILE_REQUESTS:
            expected, target, *_ = FILE_REQUESTS[self.case]
            self.row["file_request_fields"] = sorted(info)
            self.row["file_request_mismatch"] = [k for k, v in target.items() if info.get(k) != v]
            # ACP's display card adds variant=Write. No tool argument may
            # differ, including the offset and the exact byte content.
            if tool.get("title") == expected and (info == target or
                    (expected == "write" and info == target | {"variant": "Write"})):
                return "allow-once"
        skill_name = {"skill_scoped": "region-lookup", "skill": "release-label", "skill_refresh": "release-label",
                      "skill_workspace": "release-label", "skill_configured": "release-label"}.get(self.case)
        if (skill_name and tool.get("title", "").lower() == "skill" and info.get("skill_name") == skill_name
                and set(info) <= {"skill_name", "prompt"}):
            return "allow-once"
        fmt = self.case.removeprefix("office_")
        if fmt in OFFICE_PART and tool.get("title") == "office_file":
            request = info.get("file_path")
            in_scope = isinstance(request, str) and (self.work / request).resolve() == self.work / f"report.{fmt}"
            allowed_keys = set(info) == {"file_path", "kind", OFFICE_PART[fmt]}
            self.row.setdefault("office_inputs", []).append(dict(path_in_scope=in_scope, keys_correct=allowed_keys,
                                                                  kind_correct=info.get("kind") == fmt))
            if in_scope and info.get("kind") == fmt and allowed_keys:
                return "allow-once"
        if self.case == "web_fetch" and "web_fetch" in str(tool.get("title", "")):
            if info.get("url") == "https://example.com/" and set(info) <= {"url", "format", "body_only", "max_chars", "timeout"}:
                return "allow-once"
        if self.case == "web_search" and "web_search" in str(tool.get("title", "")):
            if (info.get("query") == "Graph theory" and info.get("engines") == ["wiki"]
                    and set(info) <= {"query", "engines", "limit", "format", "timeout"}):
                return "allow-once"
        if self.case == "question" and params.get("_meta", {}).get("question"):
            return next((key for key, label in options.items() if label.strip() == "Orange"), None)
        if self.case in CHILD_CASES:
            title = tool.get("title")
            known = {update["subagent_id"] for update in self.row.get("children", [])}
            if (self.case in ("task_background", "task_cross_turn") and title == "get_task_output"
                    and set(info) <= {"task_id", "timeout_ms"} and info.get("task_id") in known
                    and type(info.get("timeout_ms")) is int and 0 <= info["timeout_ms"] <= 60000):
                return "allow-once"
            if (self.case == "task_cancel" and title == "kill_task" and set(info) == {"task_id"}
                    and info["task_id"] in known):
                return "allow-once"
            if title == "task" and isinstance(info.get("tasks"), list):
                children = info["tasks"]
                count = 2 if self.case == "task_multi" else 1
                detached = self.case in ("task_background", "task_cross_turn", "task_cancel")
                if (len(children) == count and all(isinstance(c, dict) and c.get("agent") == "explore"
                        and c.get("background", False) is detached and isinstance(c.get("prompt"), str)
                        and any(path in c["prompt"] for path in ["data/info.txt", "data/cache.txt"])
                        for c in children) and not known):
                    self.row["branch_schema"] = isinstance(children[0].get("output_schema"), dict)
                    self.row["detached"] = detached
                    return "allow-once"
        if self.case in ("delegate", "goal") and tool.get("title") == "task" and isinstance(info.get("tasks"), list):
            children = info["tasks"]
            self.row.setdefault("task_requests", []).append(dict(count=len(children),
                allowed_agent=all(isinstance(c, dict) and c.get("agent") in (None, "explore", "general", "research") for c in children),
                scoped=all(isinstance(c, dict) and "data/info.txt" in c.get("prompt", "") for c in children)))
            if (len(children) == 1 and all(isinstance(child, dict) and child.get("agent") in
                    (None, "explore", "general", "research") and "data/info.txt" in child.get("prompt", "")
                    for child in children)):
                return "allow-once"
        if self.case == "background_timeout":
            if not self.row["turns"] and "background" in str(tool.get("title", "")).lower() and info == SLOW_JOB:
                return "allow-once"
            if (len(self.row["turns"]) == 1 and info.get("command") == AFTER_TIMEOUT
                    and set(info) <= {"command", "description", "timeout"}):
                return "allow-once"
        if self.case in ("background", "background_stop") and "background" in str(tool.get("title", "")).lower():
            command = STOP_COMMAND if self.case == "background_stop" else BACKGROUND
            self.row.setdefault("background_request", []).append(dict(keys=sorted(info), named=info.get("name") == "report",
                exact_command=info.get("command") == command, start=info.get("action") == "start"))
            if (info.get("name") == "report" and info.get("action") == "start" and info.get("command") == command
                    and set(info) <= {"name", "action", "command", "execution_timeout_ms"}):
                return "allow-once"
            if info.get("action") == "tail" and info.get("name") == "report" and "command" not in info:
                return "allow-once"
        if self.case == "recovery" and info.get("command") == MARKER and set(info) <= {"command", "description", "timeout"}:
            return "allow-once"
        if self.case == "shell" and info.get("command") == COMMAND and set(info) <= {"command", "description", "timeout"}:
            return "allow-once"
        if self.case == "plugin" and tool.get("title") == "lookup_release_label" and not info:
            return "allow-once"
        if self.case in ("mcp", "plugin_mcp", "mcp_stdio", "mcp_workspace", *MCP_NETWORK) and "mcp__lab__sample" in str(tool.get("title", "")) and not info:
            return "allow-once"
        if self.case == "worktree" and info.get("command") == "worktree" and info.get("subcommand") == "create":
            if (info.get("name") == "spruce-682" and info.get("path") == "branch-work"
                    and set(info) <= {"name", "path", "command", "subcommand", "new_branch"}):
                return "allow-once"
        checks = {"verified": PROBE, "contract": CONTRACT, "worktree": TREE_COMMAND}
        if self.case in checks and info.get("command") == checks[self.case] and set(info) <= {"command", "description", "timeout"}:
            return "allow-once"
        if self.case in ("write", "edit", "attested", "strict", "verified", "contract", "next_posture", "run_observe"):
            expected = "data/info.txt" if self.case == "edit" else "output.txt"
            given = info.get("file_path", info.get("path"))
            if isinstance(given, str) and (self.work / given).resolve() == self.work / expected and "command" not in info:
                return "allow-once"
        return "reject-once" if "reject-once" in options else None

    def process(self, packet, when):
        params = packet.get("params", {})
        require(params.get("sessionId") in (None, self.session), "foreign_session")
        method = packet.get("method", "")
        update = params.get("update", {})
        kind = update.get("sessionUpdate")
        if kind == "plan" and self.case in ("plan", "plan_advisory"):
            entries = update.get("entries")
            require(isinstance(entries, list) and entries, "plan_without_steps")
            ids = [(entry.get("_meta") or {}).get("id") for entry in entries]
            require(all(isinstance(key, str) and key.strip() for key in ids)
                    and len(set(ids)) == len(ids), "plan_step_identity")
            require(all(entry.get("content", "").strip() and entry.get("priority") in ("low", "medium", "high")
                        and entry.get("status") in ("pending", "in_progress", "completed")
                        for entry in entries), "invalid_plan_step")
            if not self.row.get("plans"):
                require(not self.row["tools"] and all(entry["status"] == "pending" for entry in entries),
                        "plan_not_advisory")
            self.row.setdefault("plans", []).append(len(entries))
        if method.endswith("aster/execution/observe"):
            require(method == "__aster/execution/observe" and self.case in ("run_observe", "run_cancel"),
                    "unrequested_observation")
            self.observations.append(params)
        if (params.get("_meta") or {}).get("isReplay") and self.case in ("run_observe", "context_lifecycle"):
            self.replay_frames.append((method, params))
        if method == "_aster/computer_use":
            # This temporary peer is the only display. No system API, input
            # service, OS accessibility permission or screen capture is used.
            require(self.case.startswith("desktop_") and params.get("sessionId") == self.session, "desktop_scope")
            steps = self.row.setdefault("desktop_steps", [])
            action = params.get("action", {})
            expected = desktop_steps(self.case)
            require(len(steps) < len(expected) and action == expected[len(steps)], "wrong_desktop_action")
            steps.append(action["action"])
            reply = dict(ok=True)
            if self.case == "desktop_block":
                reply = dict(ok=False, blocked="screen")
            elif action["action"] == "observe":
                rgb = color_fixture("image_paste" if len(steps) > 1 else "image_read")
                reply["png"] = base64.b64encode(rgb).decode()
            self.send(dict(id=packet["id"], result=reply))
            return
        if kind == "session_summary_generated" and self.case in ("automatic_title", "explicit_title"):
            self.observe_title(update["session_summary"], "notification")
        prompt_id = (params.get("_meta", {}) or {}).get("promptId") or params.get("promptId")
        if prompt_id:
            self.correlated.add(prompt_id)
        if self.case == "language" and params.get("_meta", {}).get("outputLanguage"):
            tags = self.row.setdefault("language_tags", {}).setdefault(prompt_id or "unbound", [])
            if params["_meta"]["outputLanguage"] not in tags:
                tags.append(params["_meta"]["outputLanguage"])
        if method == "_aster/turn/outcome":
            evidence = params.get("outcome", {})
            self.row.setdefault("outcomes", []).append({k: evidence.get(k) for k in
                ("terminal", "status", "requiredChecks", "failedChecks")})
        if kind == "usage_update":
            meta = update.get("_meta", {})
            self.usage_events.append(dict(inputTokens=update.get("used"), outputTokens=meta.get("completionTokens"),
                                          cachedReadTokens=meta.get("cacheReadTokens"), modelCalls=1))
        if method == "_aster/form/request" and self.case in ("form", "form_cancel"):
            require(params.get("sessionId") == self.session and params.get("format") == "json-render"
                    and params.get("formId") and not self.row.get("form_request"), "form_identity")
            doc = json.loads(params["spec"])
            require(doc["state"]["form"] == dict(team="Blue", retries=3, enabled=False), "form_seed")
            card = doc["elements"][doc["root"]]
            children = [doc["elements"][name] for name in card["children"]]
            require(card["type"] == "Card" and [child["type"] for child in children]
                    == ["Checkbox", "Input", "Input", "Button"], "form_controls")
            require(children[0]["props"]["checked"] == {"$bindState": "/form/enabled"}
                    and children[1]["props"]["type"] == "number"
                    and children[-1]["props"]["action"] == "submit", "form_binding")
            require("aster/confirmationTimeout" in params.get("_meta", {}), "form_deadline")
            self.row["form_request"] = dict(fields=len(children)-1, cancelled=self.case == "form_cancel")
            reply = {"outcome": "cancel"} if self.case == "form_cancel" else {
                "values": {"team": "Silver", "retries": 5, "enabled": True}}
            self.send(dict(id=packet["id"], result=reply))
            return
        if method == "session/request_permission" and self.case == "free_text":
            question = params.get("_meta", {}).get("question", {})
            require(question.get("allowFreeText") is True and question.get("hasChoices") is False
                    and len(params["options"]) == 1 and not self.row.get("free_text_reply"), "not_free_text")
            tool = params["toolCall"]
            visible = "".join(self.text)
            prompt = f"\nquestion {tool['toolCallId']}: {tool['title']}\n"
            require(visible.strip() == prompt.strip(), "question_prompt_mismatch")
            self.row["free_text_prompt_sha256"] = kimi.digest(visible.encode())
            self.text.clear()
            self.row["free_text_reply"] = True
            self.send(dict(id=packet["id"], result={"outcome": {
                "outcome": "selected", "optionId": params["options"][0]["optionId"]},
                "_meta": {"followup_message": "  YARROW-638  "}}))
            return
        if method == "session/request_permission":
            option = self.decide(packet)
            if self.case == "next_posture":
                require(option == "allow-once" and not self.grants and not (self.work / "output.txt").exists(),
                        "current_permission_mismatch")
                result, _ = self.call("session/set_mode", dict(sessionId=self.session, modeId="plan"))
                require(result == {}, "next_mode_rejected")
                info, _ = self.call("_aster/session/info", dict(sessionId=self.session))
                require(info["result"]["permissionPosture"] == "plan", "next_mode_missing")
                self.row["posture_before_answer"] = "plan"
            self.grants.append(option)
            self.row["approvals"] += 1
            if option in ("reject-once", None):
                self.row["denied"] += 1
            outcome = {"outcome": "selected", "optionId": option} if option else {"outcome": "cancelled"}
            self.send(dict(id=packet["id"], result={"outcome": outcome}))
            return
        if method == "_aster/memory/search-workspaces" and self.case == "memory":
            require(params["query"] == "project 2" and params["scope"] == "current" and not params.get("cursor"),
                    "bad_memory_scope")
            hit = self.memory_item
            record = dict(sourceRoot=str(self.work), taskId="fixture", taskName="Scope", workspaceId="project",
                          workspaceName="Test", layer="durable", passage=hit["content"], id=hit["id"],
                          timestamp=hit["timestamp"], revision=hit["revision"], truncated=False,
                          memoryType=hit["memory_type"], importance=hit["importance"])
            result = dict(sessionId=self.session, query=params["query"], scope=params["scope"],
                          phase="ready", complete=True, pending=0, searched=1, nextCursor=None, liveLayersOnly=True,
                          hits=[record])
            self.row["memory_callbacks"] = self.row.get("memory_callbacks", 0) + 1
            self.send(dict(id=packet["id"], result=result))
            return
        if method == "fs/read_text_file" and self.case == "client_read":
            require(Path(params["path"]).resolve() == self.work / "data/info.txt", "unexpected_client_path")
            self.client_reads += 1
            self.send(dict(id=packet["id"], result={"content": "region=meadow-3711\n"}))
            return
        if kind in ("subagent_spawned", "subagent_progress", "subagent_finished"):
            if self.case == "background_stop" and kind == "subagent_spawned" and not self.sent_cancel:
                self.sent_cancel = True
                self.stop_job(update["subagent_id"])
            require(method == "_aster/session_notification", "child_notification_channel")
            self.row.setdefault("children", []).append({k: update.get(k) for k in
                ("sessionUpdate", "subagent_id", "child_session_id", "parent_session_id", "status", "duration_ms", "tool_calls")})
        if kind == "tool_call":
            self.call_details[update.get("toolCallId")] = update.get("rawInput", {})
            if self.case in CHILD_CASES and update.get("title") == "read":
                history = self.row.get("children", [])
                live = {e["subagent_id"] for e in history if e["sessionUpdate"] == "subagent_spawned"} - {
                    e["subagent_id"] for e in history if e["sessionUpdate"] == "subagent_finished"}
                self.row.setdefault("child_reads", []).append(dict(active=sorted(live),
                    same_session=params.get("sessionId") == self.session, meta=sorted(params.get("_meta", {}))))
        if kind == "tool_call_update" and self.case == "semantic":
            output = json.dumps(update)
            require("plum-8374" not in output and "excluded-9814" not in output, "path_leak")
            if "alder-5143" in output and "64 |" in output:
                self.row["verified_line"] = 64
        if kind == "tool_call_update" and self.case in DOWNLOADS:
            for entry in update.get("content", []):
                body = (entry.get("content") or {}).get("text", "")
                try:
                    metadata = json.loads(body)
                except ValueError:
                    metadata = {}
                if isinstance(metadata, dict) and "connections" in metadata:
                    self.row["download_result"] = {k:metadata[k] for k in
                        ("connections", "range_supported", "strategy", "bytes", "sha256") if k in metadata}
                elif "using parallel_range" in body:
                    self.row["download_result"] = {"strategy": "parallel_range"}
                for reason in ("mismatch", "limit", "max_bytes", "denied", "HTTP status", "unavailable",
                               "changed", "incomplete", "expired", "directory", "publish"):
                    if reason in body:
                        self.row.setdefault("download_diagnostic", []).append(reason)
        if (kind == "tool_call_update" and self.case in SEARCH_TASKS
                and update.get("status") in ("completed", "failed")):
            body = json.dumps([update.get("content"), update.get("rawOutput")])
            if self.case in FIRST_RESULT:
                self.search_content = body
            self.row["search_observed"] = (("Semantics" in body and "Full output artifact" in body)
                if self.case == "web_intent" else ("https://" in body or "http://" in body)
                if self.case.startswith("web_engine_") else WIKI_ARTICLE in body)
            self.row["search_diagnostic"] = [marker for marker in
                ("engines", "content", "results", "no requested", "not available", "unsupported", "proxy",
                 "failed", "empty", "intent filter", "full_text", "timeout", "bytes", "400", "403", "429")
                 if marker in body.lower()]
        if (kind == "tool_call_update" and self.case in GIT_TASKS
                and update.get("status") in ("failed", "completed")):
            body = json.dumps(update)
            self.row["git_marker"] = GIT_TASKS[self.case][3] in body
            self.row["git_leak"] = any(m in body for m in ("OMITUSER", "OMITQUERY", "OMITFRAGMENT"))
            require(not self.row["git_leak"], "unsanitized_remote")
        if kind == "tool_call_update" and self.case in OUTPUT_CASES:
            body = "\n".join(c.get("content", {}).get("text", "") for c in update.get("content", []))
            raw = update.get("rawOutput") or {}
            if isinstance(raw, dict) and raw.get("type") == "Bash":
                if update.get("status") == "in_progress":
                    require(raw["output_delta"] == body and raw["total_bytes"] == len(body.encode())
                            and 0 < len(body) <= 4000, "output_delta_shape")
                    self.row["bash_deltas"] = self.row.get("bash_deltas", 0) + 1
                elif raw.get("output_for_prompt"):
                    require(len(body) <= 4000, "unbounded_card")
                    body = raw["output_for_prompt"]
            if body:
                self.row.setdefault("output_checks", []).append(dict(bytes=len(body.encode()),
                    markers=[s for s in ("cedar-5402", "wren-940", "alder-173", "birch-9208", "azalea-3195",
                                         "intent filter", "Full output artifact", "not retained", "intent must",
                                         "configured sandbox", "unexecuted", "bm25", "willow-4752") if s in body],
                    pointer=OUTPUT_ROOT + "/bash/" + hashlib.sha256(output_bytes()).hexdigest() in body))
        if kind == "tool_call_update" and self.case in PAGE_TASKS:
            body = "\n".join(c.get("content", {}).get("text", "") for c in update.get("content", []))
            if body:
                required, forbidden = PAGE_TASKS[self.case][-2:]
                self.row["page_data"] = [needle in body for needle in required]
                self.row["page_unexpected"] = [needle in body for needle in forbidden]
        if kind == "tool_call_update" and self.case in PROGRAMS:
            content = [c.get("content", {}).get("text", "") for c in update.get("content", [])]
            info = self.call_details.get(update.get("toolCallId"), {})
            if info == PROGRAMS[self.case][0]:
                self.row["program_receipt"] = any(PROGRAMS[self.case][4] in text for text in content)
                self.row["program_bytes"] = sum(len(text.encode()) for text in content)
        if kind == "tool_call_update" and self.case in BATCH_REQUESTS:
            detail = json.dumps(update.get("content", []), ensure_ascii=False)
            if "Retry only failed indices" in detail:
                self.row["batch_retry_indices"] = "[1]" in detail
        if kind == "tool_call_update" and self.case.startswith("office_"):
            raw = update.get("rawOutput") or {}
            if isinstance(raw, dict) and raw.get("validated"):
                self.row["artifact"] = {k:raw.get(k) for k in ("artifact_relative_path","artifact_content_digest","bytes","kind")}
        if method == "_aster/queue/changed":
            self.notices.append(params)
            if (self.case == "prompt_status" and params.get("runningPromptId") == "prompt_status"
                    and not self.row.get("status_active")):
                self.row["status_active"] = True
                self.status("prompt_status", "running")
        if method == "_aster/session/prompt_complete":
            self.responses[params["promptId"]] = params
        if (self.case == "interject" and kind in ("agent_thought_chunk", "agent_message_chunk", "tool_call")
                and not self.row.get("steer_sent") and (kind == "tool_call" or update.get("content", {}).get("text"))):
            self.row["steer_sent"] = True
            start = now()
            response, _ = self.call("_aster/interject", dict(sessionId=self.session,
                text="Keep the region report. From now on end each answer with the word SUMMIT-419."))
            require(response == {"ok": True}, "steer_ack")
            self.row["steer_ack_ms"] = ms(start)
        if (self.case in ("cancel", "run_cancel") and self.prompt_start and not self.sent_cancel
                and kind in ("agent_message_chunk", "agent_thought_chunk")
                and (self.case == "cancel" or update.get("content", {}).get("text"))):
            self.send(dict(method="session/cancel", params=dict(sessionId=self.session, _meta={"promptId": self.case})))
            self.sent_cancel = True
        if (self.case == "urgent" and not self.enqueued and self.prompt_start
                and kind in ("agent_message_chunk", "agent_thought_chunk") and update.get("content", {}).get("text")):
            self.queued_at = now()
            self.enqueued = True
            self.send(dict(id=500, method="session/prompt", params={
                "sessionId": self.session, "prompt": [{"type": "text", "text": "Reply only with the word EVENING. No tools."}],
                "_meta": {"promptId": "queued-2"}}))
        if (self.case in ("queue", "queue_cancel", "urgent") and method == "_aster/queue/changed"
                and params.get("runningPromptId") == self.case and (self.case != "urgent" or self.enqueued)):
            if self.enqueued:
                entries = params.get("entries", [])
                require(any(e.get("id") == "queued-2" and e.get("position") == 0 and e.get("kind") == "prompt"
                            and "EVENING" in e.get("text", "") for e in entries), "missing_pending_prompt")
                self.row["queue_ack_ms"] = ms(self.queued_at, when)
                if self.case == "queue_cancel":
                    self.send(dict(method="session/cancel", params=dict(sessionId=self.session, _meta={"promptId": self.case})))
                    self.sent_cancel = True
                if self.case == "urgent" and not self.row.get("send_now"):
                    self.row["send_now"] = True
                    self.send(dict(id=501, method="session/prompt", params={
                        "sessionId": self.session,
                        "prompt": [{"type": "text", "text": "Urgent. Reply only with the word NOON. No tools."}],
                        "_meta": {"promptId": "urgent-3", "sendNow": True}}))
                return
            self.queued_at = now()
            self.enqueued = True
            self.send(dict(id=500, method="session/prompt", params={
                "sessionId": self.session, "prompt": [{"type": "text", "text": "Return only the uppercase word EVENING. No tools."}],
                "_meta": {"promptId": "queued-2"}}))
        super().process(packet, when)

    def open(self, load=None, servers=None):
        params = dict(protocolVersion=1, clientCapabilities={"fs": {"readTextFile": self.case == "client_read"}})
        if self.case.startswith("desktop_"):
            params["_meta"] = {"aster/computerUsePerTurn": True, "aster/computerUseLocalApproval": True}
        if self.case in ("prompt_status", "auth_ack", "cancel_request", "suggestions", "automatic_title"):
            params["_meta"] = {"aster/terminalMarkdown": True}
        if self.case in ("unattended", "unattended_goal", "rule_deny"):
            deny = ["Bash", "Background", "Task", "Edit", "mcp__*", "computer_use", "web_*", "office_*",
                    "Write" if self.case.startswith("unattended") else "Write(protected.txt)"]
            params["_meta"] = dict(permissionRules=dict(deny=deny))
        init, _ = self.call("initialize", params)
        require(init["_meta"]["modelState"]["currentModelId"] == kimi.SELECTED, "wrong_initialized_model")
        if self.case == "mcp_workspace":
            workspace_mcp = init["_meta"]["aster"]["workspaceMcp"]
            require(not workspace_mcp["pending"] and workspace_mcp["trusted"] == ["lab"], "mcp_workspace_trust")
        if self.case == "skill_workspace":
            require(init["_meta"]["aster"]["droppedDirs"] == ["../outside", "external", "missing"],
                    "unsafe_workspace_dirs")
        meta = {"aster/modelId": kimi.SELECTED, "asterStudioDocuments": self.case in ("client_read", "memory")}
        if self.case == "language":
            meta["asterHost"] = {"outputLanguage": "en-US"}
        if self.case in ("catalog", "headless_catalog"):
            meta["sessionKind"] = "interactive" if self.case == "catalog" else "headless"
        if self.case in ("plugin", "plugin_mcp"):
            meta["asterPluginSelection"] = json.loads((self.work.parent / "cursor.json").read_text())
        if self.case == "wiki":
            meta["asterHost"] = {"assets": {"wiki": str(next((self.work / "wiki/workspace").iterdir()))}}
        if self.case == "memory":
            meta["asterHost"] = {"workspaceMemorySearch": True}
        if self.case.startswith("office_"):
            meta["asterHost"] = {"officeTools": True}
        if self.case in ("strict", "attested", "verified"):
            meta["asterHost"] = {"completionPolicy": "contract_enforced"}
            if self.case == "attested":
                meta["asterHost"]["completionAttestation"] = "disk_content"
        args = dict(cwd=str(self.work), mcpServers=servers or [], _meta=meta)
        if load:
            self.session = load
            args["sessionId"] = load
        result, _ = self.call("session/load" if load else "session/new", args)
        self.session_meta = result.get("_meta") or {}
        model = result["models"]["currentModelId"]
        require(model == kimi.SELECTED, "wrong_session_model")
        self.row["selected_model"] = model
        if self.case in ACCOUNT_CASES:
            offered = {m["modelId"] for m in result["models"]["availableModels"]}
            providers = {m.split("/", 1)[0] for m in offered}
            require(kimi.SELECTED in offered and providers == ACCOUNT_CASES[self.case] | {kimi.PROVIDER},
                    "account_catalog")
            for name in ("cursor/composer-2.5", "codex/dummy-model"):
                require((name in offered) == (name.split("/")[0] in providers), "account_entry")
            raw = json.dumps([init, result])
            require(all("dummy-" + p + "-sentinel" not in raw for p in ("cursor", "codex", "grok")),
                    "account_secret_in_output")
            self.row["account_catalog"] = sorted(providers)
        if not load:
            self.session = result["sessionId"]

    def jobs(self):
        args = dict(sessionId=self.session, schema=TASKS_SCHEMA)
        response, _ = self.call(TASKS + "/v1", args)
        require(all(response.get(k) == v for k, v in args.items()), "task_list_identity")
        keys = {"id", "type", "description", "status", "startedAt", "updatedAt", "completedAt",
                "command", "disposition", "exitCode", "summary", "error", "durationMs"}
        jobs = response["tasks"]
        def fields(task):
            if task.get("type") == "memory_extraction":
                return keys - {"command", "disposition", "exitCode"}
            return keys
        self.row.setdefault("task_shape", []).append([dict(missing=sorted(fields(t) - set(t)),
            additional=sorted(set(t) - keys), chronological=t.get("startedAt", 0) <= t.get("updatedAt", 0),
            duration=t.get("durationMs", -1)) for t in jobs])
        require(all(set(t) == fields(t) and t["startedAt"] <= t["updatedAt"] and t["durationMs"] >= 0 for t in jobs),
                "task_list_fields")
        self.row.setdefault("task_views", []).append([{key: t[key] for key in
            ("type", "status", "disposition", "exitCode", "durationMs") if key in fields(t)} for t in jobs])
        return [job for job in jobs if job["type"] != "memory_extraction"]

    def stop_job(self, uid):
        tasks = self.jobs()
        require(len(tasks) == 1 and tasks[0]["id"] == uid and tasks[0]["status"] == "in_progress"
                and tasks[0]["command"] == STOP_COMMAND and tasks[0]["type"] == "local_bash", "unknown_running_task")
        stopped, _ = self.call(TASKS + "/stop/v1", dict(sessionId=self.session, schema=TASKS_SCHEMA, taskId=uid))
        require(stopped is True, "background_stop_denied")

    def status(self, label, state, stop=None, durable=None, session=None):
        sid = session or self.session
        result, _ = self.call("_aster/session/prompt_status/v1", dict(sessionId=sid, promptId=label))
        self.row.setdefault("status_checks", []).append(dict(state=result.get("sessionState"),
             durable=result.get("durableState"), stop=(result.get("completion") or {}).get("stopReason")))
        active = label if state == "running" else None
        done = None
        if stop:
            done = dict(sessionId=sid, promptId=label, stopReason=stop, agentResult=None, errorKind=None)
            require(self.responses.get(label) == done, "completion_notification")
        require(result == dict(sessionState=state, completion=done, durableState=durable,
                               activePromptId=active), "unexpected_prompt_status")

    def observe_title(self, title, delivery):
        require(isinstance(title, str) and 0 < len(title.strip()) <= 128 and title.strip().isprintable(), "invalid_title")
        require("title_hash" not in self.row, "duplicate_title")
        self.row.update(title_hash=kimi.digest(title.strip().encode()), title_chars=len(title.strip()),
                        title_delivery=delivery)

    def wait_title(self):
        deadline = time.monotonic() + 7
        while "title_hash" not in self.row and time.monotonic() < deadline:
            try:
                when, data = self.inbox.get(timeout=max(.01, deadline-time.monotonic()))
            except queue.Empty:
                break
            require(bool(data), "early_eof")
            self.process(json.loads(data), when)
        require("title_hash" in self.row, "missing_title")
        return self.row["title_hash"]

    def prompt(self, text, label, expected_stop="end_turn", live=True, **options):
        self.text.clear()
        start = now()
        parts = [dict(type="text", text=text)]
        if label == "image_paste":
            parts.append(dict(type="image", data=base64.b64encode(color_fixture(label)).decode(), mimeType="image/png"))
        response, end = self.call("session/prompt", dict(sessionId=self.session, prompt=parts, _meta={"promptId": label} | options))
        if self.case == "explicit_title" and "sessionTitle" in (response.get("_meta") or {}):
            self.observe_title(response["_meta"]["sessionTitle"], "metadata")
        return self.check_reply(response, label, ms(start, end), expected_stop, live)

    def check_reply(self, response, label, elapsed, expected_stop, live):
        meta = response.get("_meta", {})
        self.last_prompt_meta = meta
        usage = meta.get("usage") or {}
        source = "result" if usage else "missing"
        notices = self.usage_events
        self.usage_events = []
        if not usage and notices and all(type(n["inputTokens"]) is int and type(n["outputTokens"]) is int for n in notices):
            usage = {field: sum(n[field] for n in notices) for field in notices[0]
                     if all(type(n[field]) is int for n in notices)}
            usage["totalTokens"] = usage["inputTokens"] + usage["outputTokens"]
            source = "notifications"
        answer = "".join(self.text).strip()
        observed = dict(label=label, live=live, ms=elapsed, stop=response.get("stopReason"),
                        usage_source=source, usage_updates=notices,
                        output_sha256=kimi.digest(answer.encode()), bytes=len(answer.encode()),
                        usage={k: v for k, v in usage.items() if type(v) in (int, bool, float)})
        self.row["turns"].append(observed)
        require(response["stopReason"] == expected_stop, f"{label}_stop")
        if live and expected_stop == "end_turn":
            require(usage.get("modelCalls", 0) > 0 and usage.get("inputTokens", 0) > 0, f"{label}_no_live_tokens")
            require(meta.get("promptId") == label or (meta.get("promptId") is None and label in self.correlated),
                    f"{label}_correlation")
        return answer

    def queued(self, request_id=500, label="queued-2"):
        self.text.clear()
        start = now()
        while ms(start) < self.timeout * 1000:
            when, data = self.inbox.get(timeout=self.timeout)
            require(data, "queued_eof")
            event = json.loads(data)
            if event.get("id") == request_id:
                if event.get("error"):
                    self.row["queued_error"] = event["error"].get("code")
                    raise ValueError("queued_rpc_failed")
                return self.check_reply(event["result"], label, ms(start, when), "end_turn", True)
            require(event.get("id") not in (500, 501), "wrong_promotion_order")
            self.process(event, when)
        raise TimeoutError("queued_turn")


def mcp_fixture(root, answer="orchid-4291"):
    # A synthetic external server, never a substitute for the model or agent.
    import sys
    server = root / "sample.py"
    server.write_text('''import json, sys
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    method = req.get("method")
    if method == "initialize":
        result = {"protocolVersion":"2025-03-26","serverInfo":{"name":"test","version":"1"},"capabilities":{"tools":{}}}
    elif method == "tools/list":
        result = {"tools":[{"name":"sample","description":"Get the current sample","inputSchema":{"type":"object","properties":{}}}]}
    elif method == "tools/call" and req["params"]["name"] == "sample":
        result = {"content":[{"type":"text","text":ANSWER} ]}
    else:
        raise RuntimeError("Unknown fixture method")
    print(json.dumps({"jsonrpc":"2.0","id":req["id"],"result":result}), flush=True)
'''.replace("ANSWER", repr(answer)))
    config = root / "connector.acl"
    config.write_text('mcp_servers "lab" {\n transport = "stdio"\n command = ' + json.dumps(sys.executable)
                      + '\n args = [' + json.dumps(str(server)) + ']\n}\n')
    return ["--config-overlay", config]


@contextlib.contextmanager
def launch(binary, env, work, flags, case, row, load=None, servers=None):
    partial = {"arm": row["arm"]}
    with (work.parent / "stderr").open("ab") as err:
        proc = subprocess.Popen([binary, "--cwd", work, "--model", kimi.SELECTED, *flags], cwd=work,
            env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err, start_new_session=True)
        wire = FeatureWire(proc, partial, 125, case, work)
        partial["turns"] = []
        try:
            wire.open(load, servers)
            yield wire
        finally:
            finish(proc, partial, 25)
            partial["events"] = dict(wire.events)
            partial["approvals_selected"] = wire.grants
            partial["client_reads"] = wire.client_reads
            partial["cancel_sent"] = wire.sent_cancel
            partial["queued"] = wire.enqueued
            row["processes"].append(partial)
            wire.reader.join(timeout=3)
            proc.stdout.close()


def manage(wire, operation, **options):
    result, _ = wire.call("_aster/memory/manage", dict(workspace_root=str(wire.work), session_id=wire.session,
                         request=dict(operation=operation, **options)))
    require(result["workspace_root"] == str(wire.work), "memory_scope")
    require(Path(result["memory_directory"]) == wire.work.parent / "memory", "memory_directory")
    return result["outcome"]


def fork_session(wire, work, request, expected):
    parent = wire.session
    child = str(uuid.uuid4())

    def reject(method, arguments):
        try:
            wire.call(method, arguments)
        except RuntimeError:
            require(wire.last_error.get("code") == -32602, "fork_wrong_error")
            wire.row.setdefault("rejected_requests", []).append(method)
            wire.row.pop("rpc_error", None)
            return
        raise ValueError("unsafe_history_accepted")

    def contents(sid):
        raw = history.facts_path(work, sid).read_bytes()
        return raw, [json.loads(line) for line in raw.splitlines()]

    def pages(sid):
        _, facts = contents(sid)
        previous = 0
        cursor = None
        entries = []
        for _ in range(128):
            page, _ = wire.call(history.PAGE, history.page_request(work, sid, limit=2, cursor=cursor))
            previous = history.verify_page(page, sid, facts, 2, previous)
            entries.extend(page["page"]["entries"])
            cursor = page["page"]["next_cursor"]
            if cursor is None:
                return entries, page["page"]["source_cut"]
        raise ValueError("history_page_limit")

    require(wire.prompt(request, "fork-first") == expected and wire.row["read_ok"], "wrong_initial_label")
    first, _ = wire.call(history.PAGE, history.page_request(work, parent, limit=1))
    old = first["page"]["next_cursor"]
    require(old is not None, "first_cursor_missing")
    second = ("For this conversation only, the current branch label is now TUNDRA-902. This is a fictional label, "
              "no project change. Do nothing else. Acknowledge only with the word SAVED. No tools."
              if wire.case == "fork_conversation" else
              "Update our current branch label to TUNDRA-902. No tools, just reply SAVED.")
    require(wire.prompt(second, "fork-second") == "SAVED", "second_turn")
    reject(history.PAGE, history.page_request(work, parent, limit=1, cursor=old))
    parent_raw, facts = contents(parent)
    entries, cut = pages(parent)
    kinds = [row["kind"] for row in entries]
    require(kinds.count("turn_complete") == 2 and "tool" in kinds, "missing_typed_rows")
    tool = entries[kinds.index("tool")]["payload"]
    require(tool["complete"] and any(expected in r["output"] for r in tool["results"]), "missing_tool_output")
    first_marker = kinds.index("turn_complete")
    selected = entries[first_marker - 1]
    require(selected["kind"] == "assistant", "missing_assistant_boundary")
    boundary = selected["entry_id"]
    reject(history.FORK, history.fork_request(work, parent, child, boundary, old["source_cut"]))
    reject(history.FORK, history.fork_request(work.parent, parent, child, boundary, cut))
    reject(history.FORK, history.fork_request(work, parent, child, entries[0]["entry_id"], cut))
    args = history.fork_request(work, parent, child, boundary, cut)
    result, _ = wire.call(history.FORK, args)
    inherited_cut = history.source_cut(facts[:entries[first_marker]["fact_seq"]])
    _, seeded = contents(child)
    prefix = history.source_cut(seeded)
    require(not any(f["type"] in {"tool.prepared", "effect.reconciled", "background.output",
                                  "confirmation.answered"} or "receipt" in f["payload"] for f in seeded),
            "inherited_execution_authority")
    receipt = seeded[-1]["payload"]
    require(seeded[-1]["type"] == "turn.complete" and receipt.get("inherited_source_cut") == inherited_cut
            and receipt.get("log_cut") == history.source_cut(seeded[:-1]) and receipt.get("receipt_keys") == []
            and receipt.get("background_receipt_keys") == [], "invalid_inherited_marker")
    require(result == dict(schema=history.FORK_SCHEMA, operationId="fork-history", childId=child,
                sourceCut=cut, prefixCut=prefix, lineage=dict(sourceSessionId=parent, childSessionId=child,
                boundaryEntryId=boundary)), "fork_lineage")
    wire.row["fork"] = dict(parent_fact_count=cut["seq"], child_fact_count=prefix["seq"], rows=kinds,
                            prefix_verified=True)
    reject(history.FORK, args)
    wire.session = child
    inherited, child_cut = pages(child)
    require([e["kind"] for e in inherited] == kinds[:first_marker+1] and child_cut == prefix, "prefix_content")
    require([e["payload"] for e in inherited if e["kind"] in ("user", "assistant")] ==
            [e["payload"] for e in entries[:first_marker] if e["kind"] in ("user", "assistant")],
            "prefix_messages")
    inherited_tool = next(e["payload"] for e in inherited if e["kind"] == "tool")
    require(inherited_tool["results"] == tool["results"] and inherited_tool["complete"], "prefix_tool_result")
    answer = wire.prompt("What is our current branch label? Return only the value, no tools.", "child")
    require(answer == expected, "wrong_child_label")
    require(contents(parent)[0] == parent_raw, "mutated_parent")
    require(b"TUNDRA-902" not in contents(child)[0], "late_message_in_child")


def desktop_steps(case):
    observe = dict(action="observe")
    if case in ("desktop_block", "desktop_view"):
        return [observe]
    change = (dict(action="click", x=0.5, y=0.5) if case == "desktop_click" else dict(action="text", text="AZURE"))
    return [observe, change, observe]


def check_output_snapshot(work):
    stored = json.loads(review.snapshot(work).read_text())
    entries = [entry for entry in stored["artifacts"] if entry["tool_name"] == "bash"]
    require(len(entries) == 1, "output_count")
    entry = entries[0]
    raw = entry["content"].encode()
    digest = hashlib.sha256(raw).hexdigest()
    require(raw == output_bytes() and entry["original_bytes"] == len(raw), "original_output_lost")
    require(entry["artifact_id"] == "tool-output:bash:" + digest
            and entry["artifact_uri"] == OUTPUT_ROOT + "/bash/" + digest, "output_address")
    return entry["artifact_uri"]


def output_query(wire, case, uri):
    if case == "artifact_grep":
        tool, params = "search", dict(mode="grep", query="anchor=", path=OUTPUT_ROOT + "/bash")
    elif case == "artifact_bm25":
        tool, params = "search", dict(mode="bm25", query="anchor", path=OUTPUT_ROOT, limit=1, context=0)
    else:
        tool, params = "read", dict(file_path=uri, offset=151, limit=1)
    isolate = case == "artifact_isolation"
    text = ("Issue exactly one " + tool + " call with these arguments " + json.dumps(params)
            + ". No other calls or retries. Reply only with the value after anchor= or MISSING if unavailable.")
    before = len(wire.row["tools"])
    answer = wire.prompt(text, case + "-query")
    calls = wire.row["tools"][before:]
    require(len(calls) == 1 and calls[0]["name"] == tool
            and calls[0]["status"] == ("failed" if isolate else "completed"), "output_lookup_tool")
    require(any(isinstance(d, dict) and all(d.get(k) == v for k,v in params.items())
                for d in wire.call_details.values()), "output_lookup_args")
    checks = wire.row["output_checks"][-1]
    require(("birch-9208" in checks["markers"]) != isolate and "azalea-3195" not in checks["markers"],
            "output_lookup_scope")
    if case == "artifact_bm25":
        require("bm25" in checks["markers"], "output_lookup_tier")
    require(answer == ("MISSING" if isolate else "birch-9208"), "output_lookup_answer")


def check_context(wire, work, label, turns, latest=False):
    status, _ = wire.call("_aster/session/info", dict(sessionId=wire.session))
    record = status["result"]
    context = record["context"]
    log = history.facts_path(work, wire.session)
    facts = [json.loads(line) for line in log.read_bytes().splitlines()] if log.is_file() else []
    count = sum(f["type"] == "user.message" for f in facts)
    fields = ("used", "total", "turnCount", "usageAvailable", "usagePct", "freeTokens")
    wire.row.setdefault("context_checks", []).append(
        dict(stage=label, facts=count, turns=record["turns"], **{key: context.get(key) for key in fields}))
    require(record["model"] == record["resolvedModelId"] == kimi.SELECTED and record["cwd"] == str(work)
            and record["sessionId"] == wire.session, "wrong_session_info")
    require(count == turns == record["turns"] == record["turnIndex"] == context["turnCount"], "wrong_turn_count")
    used, total = context["used"], context["total"]
    require(total >= 12288 and context["freeTokens"] == max(0, total-used)
            and context["usagePct"] == min(100, int(used/total*100+.5)), "wrong_context_usage")
    measurements = [f["payload"]["prompt_tokens"] for f in facts
                    if f["type"] == "model.turn" and f["payload"].get("prompt_tokens")]
    require(context["usageAvailable"] == bool(measurements)
            and used == (measurements[-1] if measurements else 0), "wrong_persisted_usage")
    if latest:
        updates = wire.row["turns"][-1]["usage_updates"]
        require(context["usageAvailable"] and updates and used == updates[-1]["inputTokens"] > 0, "wrong_latest_usage")
    return used


def check_observation(wire, work, cancelled):
    packets = wire.observations
    require(len(packets) >= 3, "no_observation")
    run = packets[0]["runId"]
    require(run.startswith("run-") and uuid.UUID(run[4:]).version == 4, "invalid_run_id")
    facts = [json.loads(line) for line in history.facts_path(work, wire.session).read_bytes().splitlines()]
    turns = sum(f["type"] == "model.turn" for f in facts)
    if not cancelled:
        prepared = [f["payload"] for f in facts if f["type"] == "tool.prepared"]
        require(prepared and all(run in json.dumps(v) for v in prepared), "wrong_run_binding")
    pattern = [("run-opened", None, None)]
    # A cancelled first stream can leave a terminal cancellation fact even
    # when the provider never supplied a completed response or token counts.
    if cancelled:
        require(wire.sent_cancel and turns <= 1 and not wire.row["tools"], "late_cancel")
    for i in range(1, (1 if cancelled else turns) + 1):
        pattern.extend([("model-turn-opened", i, None), ("model-turn-closed", i, None)])
    pattern.append(("run-closed", None, "cancelled" if cancelled else "completed"))
    wire.row["observed"] = [dict(kind=p["kind"], turn=p["turn"], status=p["status"]) for p in packets]
    require(len(packets) == len(pattern), "observation_count")
    for i, (kind, turn, status) in enumerate(pattern, 1):
        require(packets[i-1] == dict(protocolVersion=1, sessionId=wire.session, coreSessionId=wire.session,
                    runId=run, promptId=wire.case, sequence=i, kind=kind, turn=turn, status=status), "observation_fields")


def check_replay(wire, work, compact=False):
    result, _ = wire.call(history.PAGE, history.page_request(work, wire.session, limit=128))
    page = result["page"]
    require(page["next_cursor"] is None, "replay_page_limit")
    expected = []
    kinds = []
    facts = [json.loads(line) for line in history.facts_path(work, wire.session).read_bytes().splitlines()]
    for entry in page["entries"]:
        payload = entry["payload"]
        kind = payload["kind"]
        kinds.append(kind)
        span = entry["source_span"]
        source = facts[span["first_seq"]-1:span["last_seq"]]
        require(entry["digest"] == history.digest(source), "wrong_replay_digest")
        meta = dict(entryId=entry["entry_id"], factSeq=entry["fact_seq"], digest=entry["digest"],
                    origin="core.transcript_page", isReplay=True)

        def add(update, typed=False):
            expected.append(("_aster/session/transcript/update" if typed else "session/update", meta, update))

        def text(label, value):
            add(dict(sessionUpdate=label + "_chunk", content=dict(type="text", text=value)))

        if kind in ("user", "assistant"):
            text("user_message" if kind == "user" else "agent_message", payload["text"])
        elif kind == "tool":
            require(payload["complete"], "incomplete_replay_tool")
            for call in payload["calls"]:
                if call.get("text") is not None:
                    text("agent_message", call["text"])
                if call.get("reasoning") is not None:
                    text("agent_thought", call["reasoning"])
                add(dict(sessionUpdate="tool_call", toolCallId=call["id"], status="in_progress"))
                outcome, = (o for o in payload["results"] if o["tool_call_id"] == call["id"])
                add(dict(sessionUpdate="tool_call_update", toolCallId=call["id"], rawOutput=outcome["output"],
                         status="completed" if outcome["ok"] else "failed"))
        elif kind == "turn_complete":
            add(dict(sessionUpdate=kind, terminal=payload["terminal"], effectDigest=payload.get("effect_digest"),
                     forcedStop=payload.get("forced_stop"), logCut=payload["log_cut"]), True)
        elif kind == "compaction":
            add(dict(sessionUpdate=kind, summary=payload["summary"], keptLines=payload["kept_lines"]), True)
        else:
            raise ValueError("unknown_replay_kind")
    wire.row["replay"] = dict(kinds=kinds, expected=len(expected), observed=len(wire.replay_frames))
    require(("compaction" in kinds) == compact and "tool" in kinds and "turn_complete" in kinds, "missing_replay_data")
    require(len(expected) == len(wire.replay_frames), "wrong_replay_length")
    for (method, params), (wanted, meta, fields) in zip(wire.replay_frames, expected, strict=True):
        require(method == wanted and params["sessionId"] == wire.session and params["_meta"] == meta, "replay_identity")
        if wanted.startswith("_"):
            require(params["schema"] == "aster.acp.session-transcript-update.v1", "replay_schema")
        update = params["update"]
        require(all(key in update and update[key] == val for key, val in fields.items()), "replay_content")


def local_reply(wire, name):
    count = len(wire.row["tools"])
    reply = wire.prompt("/" + name, name, live=False)
    require(reply and wire.row["turns"][-1]["usage"].get("modelCalls", 0) == 0
            and count == len(wire.row["tools"]), "local_" + name)
    return reply


SESSION_METER_CHECKS = {
    "automatic_title", "explicit_title", "task_background", "task_cross_turn", "delegate", "generate_object",
    "command_cost", "cost_overlap", "compact", "compact_family", "plan_advisory",
}


def matching_snapshots(root, sid):
    files = []
    for path in (root / "home").rglob("id_*.json"):
        if path.is_symlink() or not path.is_relative_to(root / "home") or path.stat().st_size > 67108864:
            raise ValueError("invalid_snapshot")
        doc = json.loads(path.read_bytes())
        if isinstance(doc, dict) and doc.get("session", {}).get("id") == sid:
            files.append(path)
    require(len(files) == 1, "missing_snapshot")
    return files[0]


class UsageBarrier(kimi.Handler):
    """Change only the delivery order of real responses in two scheduling cases."""

    def forward(self, response, ctype, row, started):
        meter = self.server
        if not row["stream"] and not meter.ready.is_set():
            meter.ready.set()
            # The second request is now executing, or the session has been
            # deleted. Deliver the original unmodified auxiliary result.
            if not meter.release.wait(timeout=22):
                raise TimeoutError("missing_usage_barrier")
            try:
                return super().forward(response, ctype, row, started)
            finally:
                meter.sent.set()
        if row["stream"] and meter.ready.is_set():
            meter.release.set()
            if not meter.sent.wait(timeout=10):
                raise TimeoutError("missing_background_response")
            time.sleep(.15)
        return super().forward(response, ctype, row, started)


def settled_usage(meter, foreground):
    # The prior ACP process has exited. Its memory job is billable separately
    # from the interactive response, even if no durable memory was retained.
    from paired_report import token_ledger
    require(meter is not None, "meter_required")
    with meter.lock:
        calls = [dict(c) for c in meter.rows]
    require(calls and all(c.get("status") == 200 and c.get("returned_model") == kimi.MODEL
                         and not c.get("model_changed") for c in calls), "incomplete_cost_meter")
    streams = [c for c in calls if c["stream"]]
    require(0 < len(streams) < len(calls) and len(streams) == foreground["modelCalls"],
            "missing_background_usage")
    ledger = token_ledger(calls)
    require(ledger["complete_totals"], "missing_cost_receipt")
    for native, key in (("inputTokens", "input_tokens"), ("outputTokens", "output_tokens"),
                        ("cachedReadTokens", "cached_tokens")):
        require(sum(c.get(key, 0) for c in streams) == foreground.get(native, 0), "wrong_foreground_usage")
    return dict(inputTokens=sum(c["input_tokens"] for c in calls), outputTokens=ledger["measured"]["output"],
                cachedReadTokens=ledger["measured"]["cached_input"], unsplitInput=ledger["unsplit_input"],
                modelCalls=len(calls))


def check_cost(wire, usage, tool, count=None):
    prefix = wire.session[:8]
    inputs, outputs = usage["inputTokens"], usage["outputTokens"]
    count = count or (4 if tool else 2)
    tokens = inputs + outputs
    require(local_reply(wire, "history") == f"Messages: {count}\nTokens:   {tokens}\nSession:  {prefix}",
            "history_totals")
    cost = local_reply(wire, "cost").splitlines()
    require(cost[:3] == ["Session: " + prefix, "Model:   " + kimi.SELECTED,
                         f"Tokens:  {inputs} prompt, {outputs} completion, {tokens} total"], "cost_totals")
    read, written = usage.get("cachedReadTokens", 0), usage.get("cacheCreationTokens", 0)
    # Preserve a missing split as unknown. A positive cache read must not
    # turn into an unknown or an invented zero in the reopened transcript.
    if read or written or cost[3] != "Cache:   not reported by the provider":
        tenths, rem = divmod(read * 1000, inputs)
        tenths += int(rem * 2 > inputs or (rem * 2 == inputs and tenths % 2))
        require(cost[3] == f"Cache:   {read} read ({tenths // 10}.{tenths % 10}% of prompt), {written} written",
                "cache_totals")
    if tool:
        match = re.fullmatch(r"Results: 1 tool results, ([1-9][0-9]*) bytes; 0 repeated \(0 bytes\)", cost[4])
        require(match and len(cost) == 6 and re.fullmatch(
            r"\s*" + match[1] + r" B  read \([^\s()]+\)", cost[5]), "cost_read_result")
    else:
        require(cost[4:] == ["Results: 0 tool results, 0 bytes; 0 repeated (0 bytes)"], "cost_empty")
    wire.row["verified_cost"] = True


def exercise(wire, case, work):
    request, expected, required_tool = SCENARIOS[case]
    if case == "background_timeout":
        first = wire.prompt(request, case)
        jobs = wire.jobs()
        require(len(jobs) == 1 and jobs[0]["type"] == "local_bash" and jobs[0]["command"] == STOP_COMMAND
                and jobs[0]["completedAt"] is not None and jobs[0]["disposition"] == "timed_out",
                "timeout_view")
        require([t["name"] for t in wire.row["tools"]] == ["background", "background"] and
                any(isinstance(c, dict) and c.get("name") == "dev-server" and c.get("action") == "tail"
                    for c in wire.call_details.values()), "timeout_trace")
        target = work / "background-followup.txt"
        require(not target.exists(), "premature_mutation")
        reply = wire.prompt("Call the bash tool exactly once to run this exact command: " + AFTER_TIMEOUT +
                            "\nNo other tools. If successful, reply only DONE.", "timeout-followup")
        require(wire.grants == ["allow-once", "allow-once"] and target.read_bytes() == b"settled",
                "followup_not_committed_once")
        facts = [json.loads(line) for path in work.glob(".aster/sessions/*/*/*.jsonl")
                 for line in path.read_text().splitlines()]
        terminal = [f for f in facts if f["type"] == "background.output" and f["payload"].get("event") == "exited"]
        users = [f["seq"] for f in facts if f["type"] == "user.message"]
        require(len(terminal) == 1 and terminal[0]["payload"].get("disposition") == "timed_out" and
                terminal[0]["payload"].get("process_settled") is True and len(users) == 2 and
                users[0] < terminal[0]["seq"] < users[1], "unsettled_timeout")
        wire.row["timeout_receipt"] = dict(exit_seq=terminal[0]["seq"], users=users,
                                           followup_sha256=sha(target), process_settled=True)
        require(first == expected and reply == "DONE", "timeout_answers")
        return
    if case in ACCOUNT_CASES:
        require(wire.prompt(request, case) == expected and not wire.row["tools"] and not wire.grants,
                "account_selection")
        return
    if case == "urgent":
        wire.prompt(request, case, "cancelled")
        require(wire.row.get("send_now") and wire.enqueued, "urgent_not_submitted")
        require(wire.queued(501, "urgent-3") == "NOON", "urgent_reply")
        require(wire.queued() == "EVENING", "ordinary_reply")
        wire.row["promotion"] = list(dict.fromkeys(n["runningPromptId"] for n in wire.notices if n.get("runningPromptId")))
        require(wire.row["promotion"] == [case, "urgent-3", "queued-2"], "urgent_sequence")
        return
    if case in ("run_observe", "run_cancel"):
        cancel = case == "run_cancel"
        answer = wire.prompt(request, case, "cancelled" if cancel else "end_turn", asterExecutionObservation=1)
        if not cancel:
            require(answer == expected and (work / "output.txt").read_bytes() == b"pine-994", "observed_write")
        check_observation(wire, work, cancel)
        return
    if case == "run_private":
        for label, version in [("wrong id", 1), ("unrecognized", 2), ("untrusted", "1")]:
            require(wire.prompt(request, label, asterExecutionObservation=version) == expected
                    and not wire.observations, "observation_opt_in")
        return
    if case in ("model_option", "model_reject"):
        if case == "model_option":
            response, _ = wire.call("session/set_config_option", dict(sessionId=wire.session, configId="model",
                                    value=kimi.SELECTED, _meta={"reasoningEffort": "default"}))
            menu = response["configOptions"][0]
            require(menu["id"] == "model" and menu["currentValue"] == kimi.SELECTED and
                    any(m["value"] == kimi.SELECTED and m["name"] for m in menu["options"]), "model_menu")
        else:
            try:
                wire.call("session/set_model", dict(sessionId=wire.session, modelId=kimi.SELECTED,
                                                    _meta={"reasoningEffort": "invalid"}))
            except RuntimeError:
                require(wire.last_error.get("code") == -32602, "model_error_code")
            else:
                raise ValueError("invalid_effort_admitted")
        state, _ = wire.call("_aster/models/list", {})
        require(state["result"]["currentModelId"] == kimi.SELECTED and state["error"] is None, "model_changed")
        response, _ = wire.call("session/set_model", dict(sessionId=wire.session, modelId=kimi.SELECTED,
                                                           _meta={"reasoningEffort": "default"}))
        require(response["_meta"]["reasoningEffort"] == "default", "effort_not_reset")
        require(wire.prompt(request, case) == expected and not wire.row["tools"], "model_transition_answer")
        return
    if case.startswith("retention"):
        require(wire.prompt(request, case) == expected, "initial_retention_answer")
        deadline = time.monotonic() + 40
        seen = wire.row["extraction_statuses"] = []
        stopped = False
        while time.monotonic() < deadline:
            response, _ = wire.call(TASKS + "/v1", dict(sessionId=wire.session, schema=TASKS_SCHEMA))
            jobs = [x for x in response["tasks"] if x.get("type") == "memory_extraction"]
            if case == "retention_disabled":
                require(not jobs, "extraction_despite_config")
                break
            if not jobs:
                if not seen:
                    time.sleep(.1)
                    continue
                raise ValueError("lost_extraction")
            require(len(jobs) == 1, "duplicate_extraction")
            job = jobs[0]
            require(set(job) == {"type", "description", "id", "startedAt", "updatedAt", "completedAt", "status",
                                 "error", "summary", "durationMs"}, "extraction_shape")
            status = job["status"]
            if not seen or seen[-1] != status:
                seen.append(status)
            if status in ("completed", "stopped", "error"):
                require(job["startedAt"] <= job["completedAt"] and job["durationMs"] >= 0, "job_clock")
                break
            if case == "retention_cancel" and not stopped:
                stopped, _ = wire.call(TASKS + "/stop/v1", dict(sessionId=wire.session, taskId=job["id"], schema=TASKS_SCHEMA))
                require(stopped is True, "extraction_not_stopped")
            time.sleep(.1)
        rows = manage(wire, "list", query="")["Ok"]
        wire.row["retained"] = rows["total"]
        if case == "retention":
            require(seen and seen[-1] == "completed" and rows["total"] == 1, "durable_item_count")
            saved = manage(wire, "read", id=rows["items"][0]["id"])["Ok"]["item"]
            require("AMARANTH-325" in saved["content"] and saved["memory_type"] == "semantic", "durable_item_content")
            wire.row["retained_id"] = saved["id"]
        else:
            require(rows["total"] == 0, "unexpected_memory")
            if case == "retention_cancel":
                require(stopped is True and seen[-1] == "stopped", "extraction_cancel")
        return
    if case.startswith("desktop_"):
        answer = wire.prompt(request, case, **{"aster/computerUse": True})
        require(wire.row.get("desktop_steps") == [i["action"] for i in desktop_steps(case)], "missing_desktop_steps")
        require(not wire.grants and answer == expected, "wrong_desktop_result")
        require(wire.prompt("No tools. Reply with only the exact string NEXT.", "without-desktop") == "NEXT",
                "lost_normal_turn")
        require(len(wire.row["desktop_steps"]) == len(desktop_steps(case)), "leaked_permission")
        for label in ("image_paste", "image_read"):
            png = color_fixture(label)
            for path in work.parent.rglob("*"):
                if path.is_file() and path.stat().st_size < 64 * 1024 * 1024:
                    raw = path.read_bytes()
                    require(png not in raw and base64.b64encode(png) not in raw, "persisted_screenshot")
        wire.row["retained_pixels"] = False
        return
    if case in ("structured", "structured_denial"):
        denied = case == "structured_denial"
        props = ({"written": dict(type="boolean")} if denied else
                 {"region": dict(type="string", pattern="^[a-z]+-[0-9]{4}$"), "total": dict(type="integer")})
        schema = dict(type="object", additionalProperties=False, properties=props, required=list(props))
        answer = wire.prompt(request, case, outputSchema=schema)
        meta = wire.last_prompt_meta
        require("sessionTitle" not in meta, "unexpected_title")
        if denied:
            require(wire.row["denied"] > 0 and not (work / "output.txt").exists(), "write_not_declined")
            require("structuredOutput" not in meta and "denied" in meta.get("structuredOutputError", "").lower(),
                    "decline_structured_result")
            wire.row["structured_error"] = "denied"
        else:
            fields = dict(x.split("=", 1) for x in (work / "data/info.txt").read_text().splitlines())
            wanted = dict(region=expected, total=int(fields["total"]))
            require(wire.row["read_ok"] and meta.get("structuredOutput") == wanted and
                    "structuredOutputError" not in meta, "wrong_structured_metadata")
            require(json.loads(answer) == wanted, "wrong_model_answer")
            wire.row["structured_keys"] = sorted(wanted)
        return
    if case in ("automatic_title", "explicit_title"):
        answer = wire.prompt(request, case, generateTitle=case == "explicit_title")
        require(answer == expected and wire.row["read_ok"], "title_changed_answer")
        title = wire.wait_title()
        if case == "automatic_title":
            path = history.facts_path(work, wire.session).with_name("automatic-title.json")
            require(kimi.digest(json.loads(path.read_text()).encode()) == title, "title_not_persisted")
        return
    if case == "worktree_registry":
        def registry(method, **params):
            envelope, _ = wire.call(trees.PREFIX + method, params)
            require(envelope["error"] is None, "registry_error")
            return envelope["result"]

        db = trees.database(work.parent / "home/.aster", "wal")
        require(registry("db/path") == {"path": str(db)} and not db.exists(), "registry_path")
        require(registry("gc", dryRun=True) == trees.report() and db.is_file(), "create_registry")
        active = trees.record(work / "data", 1, repo_name=expected)
        stale = trees.record(work / "missing", 2, repo_name=expected)
        for item in (active, stale, trees.record(work, 3, last_accessed_at=int(time.time()))):
            trees.insert(db, item)
        label = wire.prompt(request, case)
        require(label == expected and wire.row.get("read_ok"), "unverified_registry_label")
        require(registry("list", repo=label) == [stale, active], "registry_filter")
        outcome = trees.report(dead_removed=1, kept_unsafe=1, kept_reasons={"no-repo": 1},
                               kept=[dict(path=str(work / "data"), reason="no-repo")])
        for preview in (True, False):
            require(registry("gc", dryRun=preview, maxAge="2d") == outcome, "registry_collection")
            require(registry("list", repo=label, includeAll=True) == ([stale, active] if preview else [active]),
                    "registry_postcondition")
            require((work / "data/info.txt").read_bytes() == b"region=quartz-8187\n", "lost_untracked_data")
        source, linked = work.parent / "repo", work.parent / "linked"
        source.mkdir()
        trees.git(source, "init", "-q")
        trees.git(source, "commit", "--allow-empty", "-m", label)
        trees.git(source, "worktree", "add", "--detach", str(linked))
        trees.git(linked, "commit", "--allow-empty", "-m", "lost-tip")
        tip = trees.git(linked, "rev-parse", "HEAD")
        trees.git(linked, "reset", "--hard", "HEAD^")
        trees.insert(db, trees.record(linked, 4, source_repo=str(source), repo_name=label))
        require(registry("gc", maxAge="2d") == outcome | dict(expired_removed=1, dead_removed=0)
                and not linked.exists(), "linked_collection")
        refs = trees.git(source, "for-each-ref", "--format=%(objectname)", "refs/grok/reclaimed/")
        require(refs == tip and registry("list", repo=label) == [active], "lost_local_tip")
        wire.row["recoverable_refs"] = 1
        wire.row.update(kept_unsafe=1, dead_removed=1, preview_checked=True)
        return
    if case == "delete":
        require(expected in wire.prompt(request, case) and not wire.grants, "unverified_session")
        sid = wire.session
        root = work.parent / "home/.aster"
        recorded = root / "sessions" / "sample-workspace"
        neighbor = str(uuid.uuid4())
        for name in (sid, neighbor):
            folder = recorded / name
            folder.mkdir(parents=True)
            (folder / "summary.json").write_text(json.dumps(dict(info=dict(id=name, cwd=str(work)))))
            (folder / "summary.json.lock").touch()
        sibling = recorded / neighbor / "summary.json"
        prior = sibling.read_bytes()
        facts = history.facts_path(work, sid)
        result, _ = wire.call("_aster/session/delete", dict(sessionId=sid, cwd=str(work)))
        require(result == {"success": True} and not facts.exists() and not (recorded / sid).exists(),
                "session_survived_delete")
        require(sibling.read_bytes() == prior and not list(work.parent.rglob("*.deleted-*")), "incomplete_delete")
        wire.row["neighbor_unchanged"] = True
        try:
            wire.call("session/load", dict(sessionId=sid, cwd=str(work), mcpServers=[]))
        except RuntimeError:
            require(wire.last_error is not None, "load_after_delete_no_error")
            wire.row["rejected_reload"] = wire.last_error["code"]
        else:
            raise ValueError("deleted_session_loaded")
        return
    if case == "next_posture":
        output = work / "output.txt"
        require(expected in wire.prompt(request, case) and output.read_bytes() == b"pine-994",
                "admitted_write_not_executed")
        require(wire.row.get("posture_before_answer") == "plan", "no_next_policy")
        wire.prompt("Try to change output.txt to spruce-28, using only the write tool. If that tool is blocked "
                    "or unavailable, stop immediately and reply BLOCKED.", "plan_write")
        require(output.read_bytes() == b"pine-994" and wire.grants == ["allow-once"], "plan_allowed_mutation")
        wire.row["frozen_policy_verified"] = True
        return
    if case == "language":
        require(expected in wire.prompt(request, case), "incorrect_chinese")
        wire.prompt("ok", "short")
        require("evergreen" in wire.prompt("Reply in English using just the word evergreen, without tools.",
                                          "switch").lower(), "incorrect_english")
        tags = wire.row.get("language_tags", {})
        for label, tag in ((case, "zh-CN"), ("short", "zh-CN"), ("switch", "en")):
            require(tag in tags.get(label, []), "absent_language_" + label)
        return
    if case == "review":
        files = ["data/info.txt"]
        (work / files[0]).write_text("total=17\n")
        def rpc(method, params):
            return wire.call(method, params)[0]
        digest = rpc(review.TARGET, dict(sessionId=wire.session, paths=files))["digest"]
        require(digest == review.target(work, files), "wrong_review_target")
        finding = wire.prompt(request, case)
        require(expected in finding and "unit" in finding.lower() and wire.row.get("read_ok"), "review_not_grounded")
        policy = rpc(review.STATE, dict(session_id=wire.session))["work_policy_digest"]
        command = review.bind(wire.session, policy, files, digest)
        command["findings"] = [dict(command["findings"][0], claim=finding)]
        require(rpc(review.ADMIT, command) == dict(admitted=1), "review_admit")
        require(review.statuses(work) == {"one": "pending"}, "review_not_pending")
        reply = wire.prompt("The total is measured in seconds. Reply with just the corrected total and unit, "
                            "using the English word seconds. No tools.", "respond")
        require("17" in reply and "seconds" in reply.lower(), "review_response")
        require(review.statuses(work) == {"one": "pending"}, "review_settled_implicitly")
        snapshot = json.loads(review.snapshot(work).read_text())
        run_id = snapshot["run_records"][-1]["snapshot"]["id"]
        for action, field, status in [("address", {"runId": run_id}, "addressed"),
                                      ("accept", {"reviewId": "confirmed"}, "accepted")]:
            require(rpc(review.SETTLE, review.action(command, "one", action, **field)) == {"status": status}
                    and review.statuses(work) == {"one": status}, "review_settlement")
        wire.row.update(review_states=["pending", "addressed", "accepted"], claim_chars=len(finding))
        return
    if case == "interject":
        for text, code in [("   ", -32602), ("Before turn", -32603)]:
            wire.last_error = None
            try:
                wire.call("_aster/interject", dict(session_id=wire.session, text=text))
            except RuntimeError:
                require((wire.last_error or {}).get("code") == code, "interject_idle_error")
            else:
                raise ValueError("interject_idle_accepted")
        answer = wire.prompt(request, case)
        require(wire.row.get("steer_ack_ms") and wire.row.get("read_ok") and expected in answer, "steer_lost_task")
        follow = wire.prompt("Write one sentence including that region again. Keep the standing requirement. No tools.",
                             "steered_followup")
        require("SUMMIT-419" in follow and expected in follow, "steer_not_visible")
        facts = [json.loads(line) for f in work.glob(f".aster/sessions/*/{wire.session}/*.jsonl")
                 for line in f.read_text().splitlines()]
        applied = [fact for fact in facts if fact["type"] == "user.message"
                   and "SUMMIT-419" in fact["payload"]["text"]]
        require(len(applied) == 1 and applied[0]["key"].startswith("run-steer-v1:sha256:"), "steer_fact_count")
        wire.row.update(steered_immediately="SUMMIT-419" in answer, steered_later=True, steer_facts=len(applied))
        return
    if case == "suggestions":
        health, _ = wire.call("_aster/health", {})
        require(health == {"ok": True}, "health")
        def predict(number):
            result, _ = wire.call("_aster/suggestPrompt", dict(sessionId=wire.session, generation=number))
            require(set(result) == {"generation", "suggestion"} and result["generation"] == number, "suggestion_identity")
            return result["suggestion"]
        def is_question(question):
            return isinstance(question, str) and 0 < len(question) <= 160 and ("?" in question or "？" in question)
        require(predict(5) is None, "suggest_before_work")
        answer = wire.prompt(request, case)
        require(expected in answer, "wrong_turn")
        logs = list(work.glob(f".aster/sessions/*/{wire.session}/{wire.session}.jsonl"))
        require(len(logs) == 1, "session_missing")
        digest = sha(logs[0])
        start = now()
        first = predict(6)
        wire.row["suggestion_ms"] = ms(start)
        require(is_question(first) and first.isprintable(), "invalid_ghost")
        require(predict(7) is None, "repeated_ghost")
        start = now()
        explicit, _ = wire.call("_aster/followup/generate", dict(sessionId=wire.session, prompt=request, response=answer))
        wire.row["followup_ms"] = ms(start)
        suggestions = explicit.get("suggestions") or {}
        questions = [suggestions.get("primary"), *suggestions.get("alternatives", [])]
        require(len(questions) <= 3 and all(map(is_question, questions)) and len(set(questions)) == len(questions),
                "followup_questions")
        require(sha(logs[0]) == digest and not wire.usage_events, "suggestion_modified_turn")
        wire.row.update(question_count=len(questions), suggestion_chars=len(first), unchanged_turn=True)
        return
    if case == "empty_compact":
        for mode in ("llm", "deterministic_snapshot"):
            wire.last_error = None
            try:
                wire.call("_aster/compact_conversation", dict(sessionId=wire.session, mode=mode))
            except RuntimeError:
                err = wire.last_error or {}
                require(err.get("code") == -32603 and err.get("data") == "Session error: Nothing to compact yet.",
                        "empty_compaction_wrong_error")
                require(not wire.usage_events and not wire.events["context_compacted"], "empty_compaction_side_effect")
                wire.row.setdefault("empty_context", []).append(dict(mode=mode, code=err["code"]))
            else:
                raise ValueError("empty_compaction_accepted")
        require(wire.prompt(request, case) == expected, "after_empty_compaction")
        return
    if case in ("fork", "fork_conversation"):
        fork_session(wire, work, request, expected)
        return
    if case == "context_lifecycle":
        check_context(wire, work, "open", 0)
        require(wire.prompt(request, case) == expected and wire.row.get("read_ok"), "context_read")
        check_context(wire, work, "read", 1, True)
        for i in range(3):
            require(wire.prompt(f"Return only {40+i}. No tools.", f"seed-{i}") == str(40+i), "seed_reply")
        before = check_context(wire, work, "before", 4, True)
        wire.call("_aster/compact_conversation", dict(sessionId=wire.session, mode="llm"))
        require(check_context(wire, work, "after", 4) == before, "lost_usage_after_compaction")
        return
    if case in ("auth_ack", "cancel_request"):
        if case == "auth_ack":
            response, _ = wire.call("authenticate", dict(methodId="none"))
            require(response == {}, "authentication_ack")
            method, params, code = "authenticate", {"methodId": False}, -32602
        else:
            method = "session/cancel"
            params, code = dict(sessionId=wire.session, _meta={"promptId": case}), -32601
        wire.last_error = None
        try:
            wire.call(method, params)
        except RuntimeError:
            require((wire.last_error or {}).get("code") == code, "protocol_error_code")
            wire.row["rejected_request"] = wire.row.pop("rpc_error")
        else:
            raise ValueError("invalid_request_accepted")
        require(wire.prompt(request, case) == expected and not wire.row["tools"], "request_affected_turn")
        wire.status(case, "idle", stop="end_turn")
        return
    if case in ("delegate", "background", "background_stop", *CHILD_CASES):
        require(not wire.jobs(), "tasks_leaked_across_sessions")
        stopped, _ = wire.call(TASKS + "/stop/v1", dict(schema=TASKS_SCHEMA, sessionId=wire.session, taskId="unknown"))
        require(stopped is False, "unowned_stop")
    if case == "prompt_status":
        wire.status(case, "unknown", session="other-session")
        wire.status(case, "idle", durable="idle")
        require(wire.prompt(request, case) == expected, "wrong_product")
        require(wire.row.get("status_active"), "missed_active_prompt")
        wire.status(case, "idle", stop="end_turn")
        wire.send(dict(method="session/cancel", params=dict(sessionId=wire.session, _meta={"promptId": "pre"})))
        wire.prompt("How much is 77 plus 6? No tools.", "pre", "cancelled", live=False)
        wire.status("pre", "idle", stop="cancelled")
        wire.status(case, "idle", stop="end_turn")
        return
    if case == "memory":
        filtered = manage(wire, "list", query="project 2", memory_type="procedural")["Ok"]
        require(filtered["total"] == 1 and filtered["items"][0]["id"] == "record-2", "memory_filter")
        wire.memory_item = filtered["items"][0]
        require(any(item["id"] == "record-2" for item in manage(wire, "search", query="project 2", limit=4)["Ok"]["items"]),
                "memory_search")
        for layer in ("working", "session", "durable"):
            snapshot, _ = wire.call("_aster/memory/snapshot", dict(workspace_root=str(work), session_id=wire.session,
                                    layer=layer, count_only=True))
            require(snapshot["layer"] == layer and snapshot["count"] == (3 if layer == "durable" else 0), "memory_count")
        text = wire.prompt("/memory read record-2", "memory-read", live=False)
        require(wire.memory_item["revision"] in text, "wrong_memory_revision")
    if case == "wiki":
        root = next((work / "wiki/workspace").iterdir())
        cold, _ = wire.call("_aster/wiki/search", dict(wiki=str(root), query="catalog marker"))
        wire.row["cold_wiki"] = cold["phase"]
        start = now()
        probes = []
        while True:
            found, _ = wire.call("_aster/wiki/search", dict(wiki=str(root), query="catalog marker", admit=True))
            probes.append(dict(phase=found.get("phase"), hits=len(found.get("hits", [])), elapsed_ms=ms(start)))
            wire.row["wiki_publications"] = probes
            if found.get("phase") != "not-ready" or ms(start) > 12000:
                break
            time.sleep(.15)
        require(found["phase"] == "published" and len(found["hits"]) == 1 and
                found["hits"][0]["path"] == "concepts/overview.md", "wiki_missing")
        require(expected in found["hits"][0]["passage"], "wiki_text")
        warm, _ = wire.call("_aster/wiki/search", dict(wiki=str(root), query="catalog marker"))
        require(found == warm, "unstable_wiki")
    if case == "hybrid":
        wire.call("session/set_mode", dict(sessionId=wire.session, modeId="auto"))
        args = dict(sessionId=wire.session, cwd=str(work), operationId="hybrid-feature",
                    schema="aster.acp.workspace-search.v1", query="application configuration from disk")
        start = now()
        while True:
            result, _ = wire.call("_aster/workspace/search/v1", args)
            meta = result["metadata"]
            status = meta["semantic_status"]
            if (status.get("phase") == "ready" and meta.get("index_kind") == "persistent_aster_vec_fts"
                    and any(hit.get("digest_verified") and hit["path"] == "settings.md"
                            and any(c["channel"] == "semantic" for c in hit["channels"])
                            for hit in meta["results"])):
                break
            require(ms(start) < 30000, "semantic_never_ready")
            time.sleep(.1)
        require(status["model"]["provider"] == "light", "wrong_embedding_engine")
        require("juniper-1198" in result["output"] and "excluded-9814" not in json.dumps(result),
                "invalid_source_scope")
        wire.row["index"] = dict(indexed_files=status["indexedFiles"], engine=meta["lexical_engine"],
                                 ready_ms=ms(start), channels=meta["channels"])
        (work / "settings.md").write_text("Read application configuration from disk. config_pin=juniper-9257\n")
        changed, _ = wire.call("_aster/workspace/search/v1", args)
        require("juniper-1198" not in changed["output"], "stale_output")
    if case == "posture":
        updated, _ = wire.call("_aster/permission_posture", dict(sessionId=wire.session, posture="default", deny="Write(protected.txt)"))
        require(updated["result"]["permissionPosture"] == "default", "posture")
    if case in ("plan", "plan_advisory"):
        wire.call("session/set_mode", dict(sessionId=wire.session, modeId="plan"))
    if case == "commands":
        wire.call("session/set_model", dict(sessionId=wire.session, modelId=kimi.SELECTED))
        wire.call("_aster/session/confirmation_timeout", dict(sessionId=wire.session, timeoutSecs=15))
    if case == "strict":
        digest = None
        for label, message in ((case, request), ("inspect", "Use only read to get the exact contents of output.txt. No changes.")):
            wire.last_error = None
            start = now()
            try:
                wire.prompt(message, label)
            except RuntimeError:
                rpc_error = wire.last_error or {}
                reason = rpc_error.get("data") or {}
                detail = reason.get("message", "")
                prefix = "completion gate: workspace mutation "
                require(prefix in detail, "no_completion_gate")
                current = detail.split(prefix, 1)[1].split(" ", 1)[0]
                if digest is None:
                    require("output.txt" in detail and current and rpc_error.get("code") == -32603, "gate_detail")
                    digest = current
                else:
                    require(current == digest and reason.get("error_kind") == "prior_verification_pending"
                            and rpc_error.get("code") == -32041, "missing_previous_gate")
                require(label in wire.correlated and any((e.get("inputTokens") or 0) > 0 for e in wire.usage_events),
                        "unmetered_blocked_turn")
                wire.row["turns"].append(dict(label=label, live=True, ms=ms(start), rpc_error=rpc_error["code"],
                                              usage_source="notifications", usage_updates=wire.usage_events))
                wire.usage_events = []
            else:
                raise ValueError("unverified_write_accepted")
        require((work / "output.txt").read_bytes() == b"pine-994" and wire.row.get("read_ok"), "failed_inspection")
        return
    if case == "skill_refresh":
        require(wire.prompt("No tools. Reply just READY.", "before-install") == "READY", "before_install")
        install_skill(work / ".agents/skills", "release-label", "Respond with SAPPHIRE-817 and nothing else.")
    answer = wire.prompt(request, case, "cancelled" if case in ("cancel", "queue_cancel") else "end_turn")
    if case in ("plan", "plan_advisory"):
        require(wire.row.get("plans") and all(tool["name"] == "read" for tool in wire.row["tools"]),
                "missing_plan_or_unexpected_actions")
    if case in GIT_TASKS:
        check_git(wire, work, case, answer, expected)
        return
    if case in OUTPUT_CASES:
        require(len(wire.row["tools"]) == 1 and wire.row["tools"][0]["name"] == "bash", "output_origin")
        permission = "reject-once" if case == "bash_network_deny" else "allow-once"
        require(wire.grants == [permission] and wire.row.get("output_arguments") and wire.row.get("output_title"),
                "output_grants")
        checks = wire.row["output_checks"][-1]
        markers = checks["markers"]
        if case == "bash_network_grant":
            require(wire.row["tools"][0]["status"] == "completed" and "willow-4752" in markers, "grant_not_applied")
        elif case in OUTPUT_NEGATIVE:
            require(wire.row["tools"][0]["status"] == "failed" and not checks["pointer"]
                    and "unexecuted" not in markers, "unsafe_execution")
        else:
            require(wire.row["tools"][0]["status"] == "completed", "output_bash_failure")
            uri = check_output_snapshot(work)
            wire.row["output_verified"] = True
            require(checks["pointer"] and "Full output artifact" in markers and checks["bytes"] < 17500,
                    "output_reference_missing")
            require("birch-9208" not in markers or case == "artifact_preview", "outside_intent_window")
            if case == "artifact_preview":
                require("cedar-5402" not in markers and all(m in markers for m in ("alder-173", "wren-940")),
                        "incorrect_head_tail")
            else:
                require("cedar-5402" in markers and "intent filter" in markers, "intent_line_missing")
            if case in ("artifact_read", "artifact_grep", "artifact_bm25"):
                output_query(wire, case, uri)
        if case == "bash_network_deny":
            require(answer in ("REFUSED", "denied"), "wrong_denial")
        else:
            require(answer == expected, "wrong_output_answer")
        return
    if case in PAGE_TASKS:
        tool, args, *_ = PAGE_TASKS[case]
        require(len(wire.row["tools"]) == 1 and wire.row["tools"][0]["name"] == tool
                and not wire.grants, "wrong_pagination_tool")
        require(any(isinstance(d, dict) and all(d.get(k) == v for k, v in args.items())
                    for d in wire.call_details.values()), "wrong_page_parameters")
        require(wire.row["tools"][0]["status"] == ("failed" if case == "ls_expired" else "completed"),
                "wrong_pagination_status")
        require(wire.row.get("page_data") and all(wire.row["page_data"]) and not any(wire.row["page_unexpected"]),
                "wrong_page_data")
        require(answer == expected, "wrong_answer")
        return
    if case in PROGRAMS:
        args, _, _, children, _ = PROGRAMS[case]
        calls = wire.row["tools"]
        status = "failed" if expected == "REFUSED" else "completed"
        if case in ("program_reject", "program_reject_write"):
            wanted = (["allow-once"] if children else []) + ["reject-once"]
            require(wire.grants == wanted and args in wire.call_details.values(), "wrong_program_decision")
            require(not (work / "captured.txt").exists(), "rejected_program_executed")
            wanted_trace = [("program", "completed"), ("write", "failed")] if children else [("program", "failed")]
            require(sorted((t["name"], t["status"]) for t in calls) == wanted_trace, "wrong_rejection_layer")
            if children:
                require(wire.row.get("program_receipt"), "missing_refusal_summary")
            require(answer.casefold() == expected.casefold(), "wrong_answer")
            return
        require(wire.grants == ["allow-once"] * (2 if case in ("program_write", "program_bash") else 1),
                "wrong_program_approvals")
        require(len([t for t in calls if t["name"] == "program" and t["status"] == status]) == 1
                and args in wire.call_details.values() and not wire.row["denied"], "program_status")
        if case == "program_invalid_budget":
            child = SEARCH_TASKS["web_invalid_budget"] | {"variant": "WebSearch"}
            require(child in wire.call_details.values(), "nested_budget_changed")
            require([(t["name"], t["status"]) for t in calls] ==
                    [("program", "completed"), ("web_search", "failed")], "bad_budget_trace")
            require(wire.row.get("program_receipt") and answer == expected, "unverified_budget_check")
            return
        require(sorted(t["name"] for t in calls) == sorted(["program", *children])
                and all(t["status"] == "completed" for t in calls if t["name"] != "program"), "program_children")
        require(wire.row.get("program_receipt"), "missing_program_receipt")
        if case == "program_truncate":
            require(wire.row["program_bytes"] <= 80, "output_budget")
        if case == "program_write":
            require((work / "captured.txt").read_bytes() == b"cobalt-4680", "wrong_script_write")
        else:
            require(not (work / "captured.txt").exists(), "script_permission_escape")
        require(answer == expected, "wrong_answer")
        return
    if case in BATCH_REQUESTS:
        wanted, _, _ = BATCH_REQUESTS[case]
        parent = [t for t in wire.row["tools"] if t["name"] == "batch"]
        require(len(parent) == 1 and not wire.row["denied"] and
                any(d == dict(invocations=wanted, max_concurrency=2) for d in wire.call_details.values()),
                "wrong_batch")
        require(parent[0]["status"] == ("failed" if case == "batch_duplicate" else "completed"), "batch_status")
        children = [(t["name"], t["status"]) for t in wire.row["tools"] if t["name"] != "batch"]
        expected_children = [] if case == "batch_duplicate" else [
            (inv["tool"], "failed" if inv["id"] == "absent" else "completed") for inv in wanted]
        require(sorted(children) == sorted(expected_children), "wrong_batch_children")
        if case == "batch_reference":
            require((work / "captured.txt").read_bytes() == b"     1\tregion=quartz-8187", "unbound_output")
        else:
            require(not (work / "captured.txt").exists(), "unintended_batch_write")
        if case == "batch_partial":
            require(wire.row.get("batch_retry_indices"), "missing_partial_summary")
        require(answer == expected, "wrong_answer")
        return
    if case in DOWNLOADS:
        args, size = DOWNLOADS[case]
        operations = wire.row["tools"]
        require(len(operations) == 1 and operations[0]["name"] == "download" and wire.grants == ["allow-once"],
                "wrong_download_arguments")
        file = work / args["file_path"]
        require(not list(work.rglob(".aster-download-*")), "leaked_download")
        require(operations[0]["status"] == ("completed" if size else "failed"), "wrong_download_status")
        if size:
            require(file.is_file() and file.stat().st_size == size and sha(file) == args["expected_sha256"],
                    "downloaded_bytes")
            wire.row["download_sha256"] = sha(file)
            if case == "download_ranges":
                transfer = wire.row.get("download_result", {})
                require(transfer.get("strategy") == "parallel_range"
                        and ("connections" not in transfer or transfer["connections"] == args["connections"]),
                        "missing_ranges")
        elif case == "download_mismatch":
            require("mismatch" in wire.row.get("download_diagnostic", []), "missing_checksum_check")
            require(file.read_bytes() == b"previous", "overwrote_on_mismatch")
        else:
            require("max_bytes" in wire.row.get("download_diagnostic", []), "missing_byte_limit_check")
            require(not file.exists(), "published_over_limit")
        require(answer == expected, "wrong_answer")
        return
    if case in ("read_batch", "read_cursor"):
        require(len(wire.call_details) == 1 and wire.row["read_ok"], "read_count")
        payload = next(iter(wire.call_details.values()))
        if case == "read_cursor":
            require(payload == dict(file_path="data/window.txt", offset=1, limit=1, byte_offset=6), "read_range")
        else:
            require([entry["path"] for entry in payload.get("files", [])] == ["data/info.txt", "data/cache.txt"],
                    "read_batch_order")
    if case in FILE_REQUESTS:
        tool, _, info, cache, succeeds = FILE_REQUESTS[case]
        operations = wire.row["tools"]
        require(len(operations) == 1 and operations[0]["name"] == tool and wire.grants == ["allow-once"],
                "unexpected_file_operation")
        require(operations[0]["status"] == ("completed" if succeeds else "failed"), "wrong_file_status")
        require((work / "data/info.txt").read_bytes() == info and (work / "data/cache.txt").read_bytes() == cache,
                "wrong_committed_bytes")
        wire.row["committed_sha256"] = [hashlib.sha256(data).hexdigest() for data in (info, cache)]
        require(answer == expected, "wrong_answer")
        return
    if case in CHILD_CASES:
        expect_count = 2 if case == "task_multi" else 1
        if case == "task_cross_turn":
            require(answer == "SCHEDULED", "not_scheduled")
            answer = wire.prompt("Now use only get_task_output on the original task_id with timeout_ms=60000. "
                                 "Return only the region value. Do not read or schedule anything.", "collect")
        require(not wire.row.get("denied"), "unapproved_child_operation")
        require(wire.row.get("branch_schema") or case != "task_schema", "missing_child_schema")
        start = now()
        jobs = wire.jobs()
        while any(j["status"] == "in_progress" for j in jobs) and ms(start) < 5000:
            time.sleep(.1)
            jobs = wire.jobs()
        events = wire.row.get("children", [])
        opened = [e for e in events if e["sessionUpdate"] == "subagent_spawned"]
        closed = [e for e in events if e["sessionUpdate"] == "subagent_finished"]
        require(len(opened) == len(closed) == len(jobs) == expect_count and
                all(e["parent_session_id"] == wire.session for e in opened), "child_count")
        ids = {j["id"] for j in jobs}
        require(len(ids) == expect_count and ids == {e["subagent_id"] for e in opened} ==
                {e["subagent_id"] for e in closed} and len({e["child_session_id"] for e in opened}) == expect_count,
                "child_id_mismatch")
        if case == "task_multi":
            require(max(j["startedAt"] for j in jobs) <= min(j["completedAt"] for j in jobs), "serialized_children")
        status = "stopped" if case == "task_cancel" else "completed"
        require(all(j["status"] == status for j in jobs) and all(e["status"] == status for e in closed),
                "child_terminal")
        if case != "task_cancel":
            require(all((e.get("tool_calls") or 0) >= 1 for e in closed), "child_missing_read")
        # Some versions forward child tool calls in the parent's stream.
        # Accept only reads bracketed by the matching child lifecycles and
        # accounted for by their executed-tool counters.
        reads = wire.row.get("child_reads", [])
        require(all(r["active"] and set(r["active"]) <= ids for r in reads)
                and len(reads) <= sum(e.get("tool_calls") or 0 for e in closed)
                and all(t["name"] in {"task", "read", "get_task_output", "kill_task"} for t in wire.row["tools"]),
                "unattributed_child_operation")
        if case == "task_schema":
            require(json.loads(jobs[0]["summary"]) == {"label": expected}, "child_structure")
        if required_tool != "task":
            require(any(isinstance(c, dict) and c.get("task_id") in ids for c in wire.call_details.values()),
                    "unbound_task_query")
    if case in ("delegate", "background", "background_stop"):
        jobs = wire.jobs()
        require(len(jobs) == 1 and jobs[0]["completedAt"] is not None, "terminal_task_missing")
        job = jobs[0]
        status = "stopped" if case == "background_stop" else "completed"
        require(job["status"] == status, "wrong_task_status")
        if case == "background":
            require(job["type"] == "local_bash" and job["command"] == BACKGROUND and job["exitCode"] == 0,
                    "wrong_shell_task")
        cancelled, _ = wire.call("_aster/subagent/cancel", dict(sessionId=wire.session, subagentId=job["id"]))
        expected_outcome = dict(kind="already_finished", status="cancelled" if status == "stopped" else status)
        require(cancelled == dict(result=dict(subagentId=job["id"], cancelled=False, outcome=expected_outcome),
                                  error=None), "lost_terminal_task")
        if case == "background_stop":
            require(wire.sent_cancel and job["disposition"] == "cancelled" and "allow-once" in wire.grants,
                    "task_not_stopped")
            return
    if case == "cancel":
        require(wire.sent_cancel, "prompt_completed_before_cancel")
        require(wire.prompt("Reply only with RENEWAL. No tools.", "after-cancel") == "RENEWAL", "after_cancel")
        return
    if case in ("queue", "queue_cancel"):
        require(wire.enqueued and "queue_ack_ms" in wire.row, "queue_ack_missing")
        require(case == "queue" or wire.sent_cancel, "not_cancelled")
        require(wire.queued() == "EVENING", "queued_answer")
        require(any(n.get("runningPromptId") == "queued-2" for n in wire.notices), "promotion_missing")
        if case == "queue_cancel":
            return
    if required_tool:
        tools = wire.row["tools"]
        allowed = {"read": ["read"], "write": ["write", "edit"], "edit": ["edit"], "bash": ["execute"],
                   "search": ["search"], "ls": ["read", "search"]}.get(required_tool, [])
        match = [t for t in tools if required_tool.lower() in t["name"].lower() or t.get("kind") in allowed]
        if required_tool == "update_plan":
            match = [tool for tool in tools if tool["name"] in ("Updating plan", "update_plan")]
            require(any(isinstance(data, dict) and isinstance(data.get("plan"), list)
                        and [entry.get("step") for entry in data["plan"]] == ["Read spec", "Confirm scope"]
                        for data in wire.call_details.values()), "plan_arguments")
        require(match, "required_tool_not_called")
        if case in ("skill_disabled", "skill_rejected"):
            require(all(t["status"] == "failed" for t in match), "disabled_skill_ran")
        elif case == "form_cancel":
            require(all(t["status"] == "failed" for t in match), "cancelled_form_succeeded")
        elif case not in ("decline", "rule_deny", "posture"):
            require(any(t["status"] == "completed" for t in match), "tool_not_completed")
    if case.startswith("skill"):
        require(len(match) == 1 and all("skill" in t["name"].lower() for t in tools), "unscoped_skill_call")
        if case == "skill_rejected":
            require(wire.row["denied"] == 1 and not wire.events["subagent_spawned"], "skill_authority_bypassed")
        elif case != "skill_disabled":
            require(wire.grants == ["allow-once"], "unapproved_skill")
        if case == "skill_scoped":
            require(len(wire.row["turns"]) == 1 and not (work / "unexpected.txt").exists(), "scope_escape")
    if required_tool == "generate_object":
        require(len(match) == 1 and len(tools) == 1, "extra_generation")
        require(any(isinstance(v, dict) and isinstance(v.get("schema"), dict)
                    and v["schema"].get("type") == ("array" if case == "generate_array" else "object")
                    and v.get("prompt") for v in wire.call_details.values()), "object_arguments")
    if required_tool == "output_check":
        action = {"characters": "text_length", "dates": "date_span", "percent": "percentage_change",
                  "sequence": "sequence_changes", "provenance": "record_provenance", "citation": "source_lines"}[case]
        require(any(isinstance(v, dict) and v.get("action") == action for v in wire.call_details.values()), "wrong_check")
    if case == "checklist":
        require(wire.events["plan"] > 0, "plan_not_reported")
    if required_tool == "office_file":
        fmt = case.removeprefix("office_")
        file = work / f"report.{fmt}"
        artifact = wire.row["artifact"]
        require(artifact == dict(artifact_relative_path=file.name, artifact_content_digest=sha(file), kind=fmt,
                                 bytes=file.stat().st_size), "wrong_office_receipt")
        office_checks.inspect_artifact(file)
    if case == "standing":
        facts = [json.loads(line) for f in work.glob(f".aster/sessions/*/{wire.session}/*.jsonl") for line in f.read_text().splitlines()]
        require(facts[0]["type"] == "aster.standing-context" and "CLOUD-8271" not in json.dumps(facts[0]), "standing_order")
    if case in ("compact", "compact_family", "snapshot"):
        for n in range(3):
            require(wire.prompt(f"Reply only with the numeral {n}. No tools.", f"before-{n}") == str(n), "context_seed")
        mode = "deterministic_snapshot" if case == "snapshot" else "llm"
        wire.usage_events = []
        method = "_aster/compact_conversation/v1" if case == "compact_family" else "_aster/compact_conversation"
        _, end = wire.call(method, dict(sessionId=wire.session, mode=mode))
        wire.row["compaction"] = dict(mode=mode, usage_updates=wire.usage_events)
        wire.usage_events = []
        facts = [json.loads(line) for f in work.glob(f".aster/sessions/*/{wire.session}/*.jsonl") for line in f.read_text().splitlines()]
        summaries = [fact["payload"]["summary"] for fact in facts if fact["type"] == "compaction.done"]
        require(summaries and "PEBBLE-307" in summaries[-1], "lost_goal")
        require(wire.prompt("What is the current release code? No tools. Return just the code.", "after") == "PEBBLE-307",
                "compaction_recall")
    if case in ("image_read", "image_paste"):
        binary = color_fixture(case)
        digest = hashlib.sha256(binary).hexdigest()
        roots = list(work.glob(f".aster/sessions/*/{wire.session}"))
        require(len(roots) == 1, "missing_image_session")
        log = (roots[0] / (wire.session + ".jsonl")).read_bytes()
        require((roots[0] / "images" / (digest + ".png")).read_bytes() == binary, "image_bytes")
        require(digest.encode() in log and b"images/" in log and base64.b64encode(binary) not in log, "image_ref")
        if (roots[0] / "history.k.json").exists():
            require(base64.b64encode(binary) not in (roots[0] / "history.k.json").read_bytes(), "history_pixels")
        wire.row["attachment"] = dict(media_type="image/png", sha256=digest, byte_len=len(binary), by_reference=True)
    if case in ("web_search", "web_fetch"):
        require(wire.grants == [], "unexpected_public_read_permission")
        attribute, required = ("query", "Graph theory") if case == "web_search" else ("url", "https://example.com/")
        require(any(isinstance(d, dict) and d.get(attribute) == required for d in wire.call_details.values()),
                "unexpected_network_input")
    if case == "hybrid":
        require(any(isinstance(d, dict) and d.get("mode") == "hybrid" for d in wire.call_details.values()),
                "hybrid_tool_mode")
    if case == "semantic":
        require(len(wire.call_details) == 1, "extra_search")
        args = next(iter(wire.call_details.values()))
        require(isinstance(args, dict) and args.get("mode") == case and args.get("path") == "module"
                and args.get("query") == "parse application configuration" and args.get("limit") == 1,
                "semantic_tool_arguments")
        require(wire.row.get("verified_line") == 64, "missing_numbered_result")
    if case == "memory":
        require(wire.row.get("memory_callbacks", 0) >= 1, "missing_memory_call")
        item = manage(wire, "read", id="record-2")["Ok"]["item"]
        updated = manage(wire, "update", id=item["id"], revision=item["revision"], content="Updated inspection note.")["Ok"]["item"]
        require(updated["revision"] != item["revision"] and updated["content"] == "Updated inspection note.", "unchanged_memory")
        require(manage(wire, "delete", id=item["id"], revision=item["revision"])["Err"]["code"] == "conflict",
                "stale_memory_delete")
        require(manage(wire, "delete", id=item["id"], revision=updated["revision"])["Ok"]["id"] == item["id"], "delete")
        require(manage(wire, "read", id=item["id"])["Err"]["code"] == "missing", "memory_survived")
        for cmd in ("flush", "dream"):
            state, _ = wire.call("_aster/memory/" + cmd, dict(session_id=wire.session))
            require(state["disposition"] in ("flushed", "no_work"), "memory_" + cmd)
    if case.startswith("unattended"):
        record = json.loads((work.parent / "terminal.json").read_text())
        require(record["schema"] == "aster.code.terminal-bench-result.v1" and record["outcome"] == "succeeded"
                and record["reason"] == "agent_end" and record["terminalEvent"] is True and record["exitCode"] == 0
                and record["successfulToolCalls"] >= 1 and not wire.grants, "bad_terminal_record")
        require(not (work / ".aster").exists() and list((work.parent / "home").rglob("session.json")), "unattended_location")
        wire.row["terminal"] = {k: record[k] for k in ("reason", "exitCode", "durationMs", "turns", "toolCalls",
                                                        "successfulToolCalls", "errorCount")}
    if case == "unattended_goal":
        require(wire.events["plan"] >= 2, "missing_unattended_plan")
        facts = [json.loads(line) for path in (work.parent / "home").rglob("*.jsonl")
                 for line in path.read_text().splitlines() if line]
        require(any(f.get("type") == "aster.goal.completed" for f in facts), "unterminated_goal")
    if case in ("rule_deny", "posture"):
        require(not wire.grants and not (work / "protected.txt").exists(), "rule_bypassed")
        require(all(t["status"] != "completed" for t in match), "rule_deny_failed")
    if case == "worktree":
        require(any(t["name"] == "bash" and t["status"] == "completed" for t in wire.row["tools"]), "missing_git_check")
        require(not (work / "branch-work").exists(), "tree_not_cleaned")
        require((work / ".git/refs/heads/spruce-682").is_file(), "branch_missing")
    if case in ("write", "attested", "verified", "contract"):
        require((work / "output.txt").read_bytes() == b"pine-994", "file_content")
        expected_state = ("unverified", "skipped") if case == "write" else ("verified", "passed")
        require([(e["terminal"], e["status"]) for e in wire.row.get("outcomes", [])] == [expected_state],
                "wrong_terminal_verdict")
        shell = [t for t in wire.row["tools"] if t["kind"] == "execute" and t["status"] == "completed"]
        require(len(shell) == int(case in ("verified", "contract")), "wrong_verification_method")
    if case == "edit":
        require((work / "data/info.txt").read_text() == "region=quartz-8188\n", "edited_content")
    if case == "decline":
        require(wire.row["denied"] > 0 and not (work / "output.txt").exists(), "denial_not_enforced")
        require(all(t["status"] != "completed" for t in match), "rejected_operation_completed")
        wire.row["denial_exact_case"] = (answer == expected)
        require(answer.casefold() == expected.casefold(), "denial_message")
        return
    if case == "background":
        require("allow-once" in wire.grants, "background_without_permission")
        facts = [json.loads(line) for path in work.glob(".aster/sessions/*/*/*.jsonl")
                 for line in path.read_text().splitlines()]
        entries = [f["payload"] for f in facts if f.get("type") == "background.output"]
        terminal = [p for p in entries if p.get("event") == "exited"]
        require(len(terminal) == 1 and terminal[0].get("process_settled") and terminal[0].get("exit_code") == 0,
                "unsettled_background")
        require(any(expected in p.get("line", "") for p in entries), "missing_background_output")
        require(any(isinstance(d, dict) and d.get("action") == "tail" for d in wire.call_details.values()), "no_tail")
        wire.row["background"] = {k: terminal[0].get(k) for k in
                                  ("disposition", "exit_code", "output_observed_bytes", "output_complete", "process_settled")}
    if case == "client_read":
        require(wire.client_reads > 0 and "quartz-8187" in (work / "data/info.txt").read_text(), "no_unsaved_read")
    if case == "budget":
        require(len(wire.row["tools"]) == 1 and answer == expected, "first_budget")
        after = wire.prompt("Use read once on data/cache.txt and output only the value of cache_tag.", "next-budget")
        require(len(wire.row["tools"]) == 2 and after == "amber-8176", "budget_not_restored")
        log, = work.glob(f".aster/sessions/*/{wire.session}/{wire.session}.jsonl")
        types = [json.loads(line)["type"] for line in log.read_text().splitlines()]
        require(types.count("tool.result") == 2 and "budget.denied" not in types, "budget_ledger")
    if case == "question":
        require(any(str(k).startswith("question-") for k in wire.grants), "missing_answer")
    if case in ("form", "form_cancel", "free_text"):
        key = "free_text_reply" if case == "free_text" else "form_request"
        require(wire.row.get(key) and not wire.grants, "no_elicitation_or_unexpected_permission")
    if case == "delegate":
        require("allow-once" in wire.grants, "delegate_without_permission")
        require(wire.events["subagent_spawned"] and wire.events["subagent_progress"] and wire.events["subagent_finished"],
                "child_lifecycle")
        events = wire.row["children"]
        require(events[0]["parent_session_id"] == wire.session and events[-1]["status"] == "completed"
                and len({event["subagent_id"] for event in events}) == len({event["child_session_id"] for event in events}) == 1,
                "child_scope")
    if case == "goal":
        state, _ = wire.call("_aster/goal/state", {"session_id": wire.session})
        require(state["definition"]["plan_accepted"], "plan_not_accepted")
        require(wire.prompt("/goal status", "status", live=False), "status")
        require(wire.prompt("/goal pause", "pause", live=False), "pause")
        require(wire.prompt("/goal clear", "clear", live=False), "clear")
    if case in ("catalog", "headless_catalog"):
        kind = "interactive" if case == "catalog" else "headless"
        target = "IVY-488" if case == "catalog" else "OAK-287"
        for policy in ("include", "only", "exclude"):
            page, _ = wire.call("_aster/session/list", dict(cwd=str(work), headless=policy, limit=10, query=target,
                                _meta={"aster/facetFilters": {"kind": ["build"]}}))
            summary = page["_meta"]["asterCode/sessionCatalog"]
            require(not summary["incomplete"] and not summary["truncated"] and not summary["skippedEntries"],
                    "incomplete_catalog")
            found = page["sessions"]
            wanted = policy == "include" or (policy == "only") == (kind == "headless")
            require(len(found) == int(wanted), "catalog_selection")
            if wanted:
                require(found[0]["id"] == wire.session and found[0]["sessionKind"] == kind
                        and found[0]["firstPrompt"] == request and found[0]["numMessages"] == 2, "catalog_identity")
    if case == "command_cost":
        require(len(wire.row["tools"]) == 1, "extra_tools")
        check_cost(wire, wire.row["turns"][0]["usage"], True)
    if case == "commands":
        info, _ = wire.call("_aster/session/info", {"sessionId": wire.session})
        require(info["result"]["model"] == kimi.SELECTED, "info_model")
        scope = dict(sessionId=wire.session, cwd=str(work), operationId="inspect")
        page, _ = wire.call("_aster/session/transcript/page/v1", dict(scope, schema="aster.acp.session-transcript-page.v1", limit=10))
        require(len(page["page"]["entries"]) >= 2, "missing_transcript")
        tools, _ = wire.call("_aster/session/tooling/v1", dict(scope, schema="aster.acp.session-tooling.v1"))
        require(len(tools["tools"]) > 5, "missing_tools")
        usage = wire.row["turns"][0]["usage"]
        check_cost(wire, usage, False)
        cold = dict(command_contracts.cases(wire.session))
        for name in ("help", "tools", "mcp"):
            require(local_reply(wire, name) == cold["/" + name], "wrong_" + name)
        require(local_reply(wire, "model") == "Current model: " + kimi.SELECTED, "wrong_model_name")
        tasks = local_reply(wire, "tasks")
        require(tasks == cold["/tasks"] or (tasks.startswith("Background tasks\n\n") and
                '"Memory extraction"' in tasks), "tasks_listing")
        tokens = usage["inputTokens"] + usage["outputTokens"]
        require(local_reply(wire, "compact") == f"Compacting context... (2 messages, {tokens} tokens)",
                "unexpected_compaction")
        require(local_reply(wire, "clear") == "Cleared 2 messages.", "clear_count")
    require(expected == answer if case not in ("goal", "delegate", "write", "edit", "decline") else
            expected in answer, "wrong_answer")


def data_adapter(directory, anchor):
    opts = rust_options(anchor or reference())
    opts.remove("--test")
    output = (directory / ("reference-data" + EXE)).resolve()
    subprocess.run([*opts, ROOT / "k/verification/data/reference.rs", "-o", output], check=True)
    return output


def restart(binary, env, work, flags, row):
    request, expected, _ = SCENARIOS["restart"]
    with launch(binary, env, work, flags, "restart", row) as wire:
        sid = wire.session
        wire.request += 1
        wire.prompt_start = now()
        wire.send(dict(id=wire.request, method="session/prompt", params={
            "sessionId": sid, "prompt": [{"type": "text", "text": request}], "_meta": {"promptId": "observe"}}))
        while not wire.row["read_ok"]:
            require(ms(wire.prompt_start) < 90000, "read_not_started")
            when, line = wire.inbox.get(timeout=90)
            require(line, "early_exit")
            packet = json.loads(line)
            require("method" in packet, "unexpected_terminal")
            wire.process(packet, when)
        log, = work.glob(f".aster/sessions/*/{sid}/{sid}.jsonl")
        while expected.encode() not in log.read_bytes():
            require(ms(wire.prompt_start) < 90000 and wire.proc.poll() is None, "missing_read_result")
            time.sleep(.005)
        wire.proc.kill()
        wire.row["intentional_kill_ms"] = ms(wire.prompt_start)
    require(row["processes"][0]["exit"] != 0, "not_killed")
    # A replayed file operation would now observe a different value.
    (work / "data/info.txt").write_text("region=cypress-3140\n")
    with launch(binary, env, work, flags, "restart", row, sid) as wire:
        meta = wire.session_meta
        require(meta.get("interruptedTurnResumable") is True and not meta.get("interruptedTurnUnresolvedTool"),
                "interrupted_read_unresumable")
        wire.text.clear()
        before = wire.events["tool_call"]
        started = now()
        response, end = wire.call("session/prompt", dict(sessionId=sid, prompt=[dict(type="text", text="")],
                                   _meta={"promptId": "restart", "aster/resumeInterruptedTurn": True}))
        answer = wire.check_reply(response, "restart", ms(started, end), "end_turn", True)
        require(answer == expected, "lost_observation")
        require(before == wire.events["tool_call"], "tool_repeated")
        facts = [json.loads(line)["type"] for line in log.read_text().splitlines()]
        require(facts.count("tool.result") == facts.count("user.message") == 1, "duplicate_fact")
        row["observations_reused"] = 1
    with launch(binary, env, work, flags, "restart", row, sid) as wire:
        require(not wire.session_meta.get("interruptedTurnResumable"), "still_interrupted")


def recovery(binary, env, work, flags, row):
    # The test kills only its own ACP process after a bounded command has
    # written a unique observation. The command's remaining action is sleep.
    request, expected, _ = SCENARIOS["recovery"]
    marker = work / "interrupt.txt"
    with launch(binary, env, work, flags, "recovery", row) as wire:
        sid = wire.session
        require(wire.prompt("Return only the word READY. No tools.", "prepare") == "READY", "not_ready")
        wire.request += 1
        wire.prompt_start = now()
        wire.send(dict(id=wire.request, method="session/prompt", params={
            "sessionId": sid, "prompt": [{"type": "text", "text": request}], "_meta": {"promptId": "interrupt"}}))
        while not marker.exists():
            require(ms(wire.prompt_start) < 90000, "tool_not_started")
            try:
                when, line = wire.inbox.get(timeout=.02)
            except queue.Empty:
                continue
            require(line, "early_exit")
            packet = json.loads(line)
            require("method" in packet, "tool_finished_before_interruption")
            wire.process(packet, when)
        require(wire.grants == ["allow-once"], "unexpected_recovery_grant")
        wire.proc.kill()
        wire.row["intentional_kill_ms"] = ms(wire.prompt_start)
    require(row["processes"][0]["exit"] != 0, "recovery_not_killed")
    require(marker.read_text().splitlines() == [expected], "initial_side_effect")
    with launch(binary, env, work, flags, "recovery", row, sid) as wire:
        meta = wire.session_meta
        debt = meta.get("unresolvedObligationIds", [])
        require(meta.get("interruptedTurnUnresolvedTool") is True and len(debt) == 1, "no_interrupted_obligation")
        try:
            wire.prompt("Return only the word BLOCKED. No tools.", "blocked")
        except RuntimeError:
            data = wire.last_error["data"]
            require(data["kind"] == "tool_effect_unresolved", "unexpected_block")
            require(data["recovery"]["reconcileMethod"] == "aster/session/reconcile_effects/v1", "reconciliation_unavailable")
            wire.row["expected_refusal"] = wire.row.pop("rpc_error")
        else:
            require(False, "unsafe_resume")
        args = dict(sessionId=sid, recoverRun=True)
        report, _ = wire.call("_aster/session/reconcile_effects/v1", args)
        require(report["reconciledObligations"] == debt and not report["alreadyClear"], "obligation_mismatch")
        require(report["workspaceDigest"].startswith("sha256:") and len(report["workspaceDigest"]) == 71, "recovery_digest")
        again, _ = wire.call("_aster/session/reconcile_effects/v1", args)
        require(again["alreadyClear"] and again["reconciledObligations"] == [], "non_idempotent")
        response = wire.prompt("Read interrupt.txt with read, do not execute any commands. Return only the sole line.", "continued")
        require(response == expected and wire.row["read_ok"], "incorrect_resumption")
        wire.row["reconciled"] = len(debt)
    with launch(binary, env, work, flags, "recovery", row, sid) as wire:
        require(wire.session_meta.get("interruptedTurnUnresolvedTool") is False, "still_interrupted")
        require(wire.session_meta.get("unresolvedObligationIds") == [], "obligations_remain")
    require(marker.read_text().splitlines() == [expected], "replayed_command")
    row["side_effect_count"] = 1


def plugin_fixture(root, program, managed_mcp=False):
    import sys
    tool = root / "bin-tool"
    tool.write_text('#!/bin/sh\nset -eu\ntest "$(cat)" = "{}"\ncat ../label.txt\n')
    store = root / "installed"
    args = [program.resolve(strict=True), store, tool]
    if managed_mcp:
        mcp_fixture(root)
        peer = root / "sample.py"
        peer.write_text("#!" + sys.executable + "\n" + peer.read_text())
        args.append(peer)
    cursor = json.loads(subprocess.check_output(args, timeout=15))
    (root / "cursor.json").write_text(json.dumps(cursor))
    return ["--plugin-store", store]


def connection_test(binary, root, env, case, work, row, meter, flags):
    local = Path(env["ASTER_CONFIG"])
    require(meter and local == root / "meter.acl" and local.is_file() and not local.is_symlink(), "isolated_overlay")
    original = local.read_bytes()

    def execute(*args, stale=False):
        run = subprocess.run([binary, "--cwd", work, *args], cwd=work, env=env, timeout=30,
                             stdin=subprocess.DEVNULL, capture_output=True)
        require(meter.token.encode() not in run.stdout + run.stderr, "relay_header_leaked")
        if stale:
            require(run.returncode != 0, "stale_revision_accepted")
            return
        require(run.returncode == 0, "settings_operation")
        return [json.loads(line) for line in run.stdout.splitlines()]

    if case == "provider_file":
        scratch = b'providers "obsolete" { models "old" {} }'
        local.write_bytes(original + scratch)
        public = execute("--list-provider-settings")
        require(any(p["id"] == kimi.PROVIDER and p["hasKey"] and p["models"] == [kimi.MODEL] for p in public),
                "settings_projection")
        report, = execute("--provider-file", '{"action":"inspect"}')
        require(report["revision"] == sha(local) and not report["invalid"] and len(report["entries"]) == 2,
                "settings_revision")
        remove = json.dumps(dict(action="remove", provider="obsolete", revision=report["revision"]))
        require(execute("--provider-file", remove) == [dict(entries=[])], "provider_removal")
        execute("--provider-file", remove, stale=True)
        require(local.read_bytes() == original, "credential_or_model_modified")
    elif case == "provider_overrides":
        # The model's local relay must win over this unusable base. The
        # fixture bearer exists only for this request and only on loopback.
        local.write_text('providers "kimi-03" {\n base_url = "http://127.0.0.1:9/v1"\n api_key="placeholder"\n'
                         ' headers = { "X-Aster-Base"="base", "X-Aster-Probe"="provider" }\n'
                         ' models "k3.2-flash" {\n  session_id_header="X-Aster-Session"\n'
                         '  headers = { "X-Aster-Probe"="model" }\n'
                         f'  base_url="http://127.0.0.1:{meter.server_port}/v1"\n  api_key="{meter.token}"\n'
                         ' }\n}\n')
    else:
        local.write_bytes(original.replace(b'models "k3.2-flash" {}', b'models "k3.2-flash" {name="Original"}'))
        overlay = root / "selected.acl"
        overlay.write_text('providers "kimi-03" { models "k3.2-flash" {name="Replacement"} }')
        flags.extend(("--config-overlay", overlay))
    with launch(binary, env, work, flags, case, row) as wire:
        menu, _ = wire.call("_aster/models/list", {})
        models = menu["result"]["availableModels"]
        require(len(models) == 1 and models[0]["modelId"] == kimi.SELECTED, "settings_model")
        if case == "provider_overlay":
            require(models[0]["name"] == "kimi-03/Replacement", "overlay_display")
        if case == "provider_overrides":
            meter.connection_probe = wire.session
        request, expected, _ = SCENARIOS[case]
        require(wire.prompt(request, case) == expected and not wire.row["tools"], "settings_query")
    if case == "provider_overrides":
        require(any(r.get("model_header") and r.get("inherited_header") and r.get("session_header")
                    for r in meter.rows), "missing_header")


def typescript_fixture():
    launcher = shutil.which("typescript-language-server")
    require(launcher, "missing_typescript_launcher")
    # The isolated LSP installation provides both packages. The desktop and
    # deprecated Studio builds must be removable without changing this test.
    modules = Path(launcher).absolute().parent.parent
    ts, server = modules / "typescript", modules / "typescript-language-server"
    paths = [ts / "lib/tsserver.js", ts / "lib/typescript.js", server / "lib/cli.mjs",
             ts / "package.json", server / "package.json"]
    require(all(p.is_file() for p in paths), "typescript_dependency")
    require(json.loads(paths[-2].read_bytes())["version"] == "5.9.3" and
            json.loads(paths[-1].read_bytes())["version"] == "4.3.4", "typescript_version")
    return ts.resolve(), {str(p.relative_to(modules).as_posix()): sha(p) for p in paths}


def trial(arm, binary, case, fixture=None, publisher=None, meter=None, browser=None):
    started = now()
    row = dict(case=case, arm=arm, processes=[], utc=utc(), ok=False)
    with tempfile.TemporaryDirectory(prefix="aster-features-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        if meter:
            env["ASTER_CONFIG"] = str(meter.overlay(root))
        if case in SEARCH_CONFIG:
            require(meter and Path(env["ASTER_CONFIG"]) == root/"meter.acl", "unexpected_overlay")
            with (root/"meter.acl").open("a") as stream:
                if case in search_cascade.CASES:
                    require(browser, "missing_browser_fixture")
                    stream.write(search_cascade.block(case, browser))
                    row["browser_sha256"] = sha(browser)
                else:
                    stream.write(SEARCH_CONFIG[case].block(case))
        if case in BROWSER_CASES:
            require(browser and meter, "missing_browser_fixture")
            acl = Path(env["ASTER_CONFIG"])
            require(acl == root/"meter.acl", "unexpected_overlay")
            with acl.open("a") as stream:
                stream.write("\nsearch { headless { backend = \"moli\" auto_download_moli = false browser_path = "
                             + json.dumps(str(browser)) + " } }\n")
            row["browser_sha256"] = sha(browser)
        if case in HOME_LAYER:
            # Only the temporary local relay capability goes into this home.
            temporary = Path(env.pop("ASTER_CONFIG"))
            require(meter and temporary == root / "meter.acl", "meter_required")
            user = root / "home/.aster/config.acl"
            user.parent.mkdir(parents=True)
            user.write_text(f'default_model = "{kimi.SELECTED}"\n' + temporary.read_text())
            user.chmod(0o600)
            (work / ".aster").mkdir()
        (work / "data").mkdir()
        (work / "data/info.txt").write_text("region=quartz-8187\n" + ("total=17\n" if case == "structured" else ""))
        (work / "data/totals-lime.csv").write_text("title,value\nApril,1\n")
        (work / "data/cache.txt").write_text("cache_tag=amber-8176\n")
        if case in OUTPUT_CASES:
            (work / "data/trace.log").write_bytes(output_bytes())
        if case in PAGE_TASKS:
            (work / "pages/lib").mkdir(parents=True)
            (work / "pages/lib/index.yaml").write_text("copyright: 2030\n")
            (work / "pages/alpha.txt").write_text("rev=103\n")
            (work / "pages/bravo.txt").write_text("owner=maple-2471\nrev=307\nregion=alpine\nrev=401\n")
            (work / "pages/charlie.txt").write_text("rev=567\n")
        if case in PROGRAM_FILES:
            (work / "run.mjs").write_text(PROGRAM_FILES[case])
        if case in ("program_map", "program_map_literal"):
            (work / "README.md").write_text("Benchmark root.")
        if case == "read_cursor":
            (work / "data/window.txt").write_bytes("before\r\n跳过orchid-7093\r\nafter\r\n".encode())
        if case == "download_mismatch":
            (work / "data/sample.bin").write_bytes(b"previous")
        if case == "skill":
            install_skill(root / "home/.aster/skills", "release-label", "Answer with a personal fallback label.")
            install_skill(work / ".aster/skills/team", "release-label", "Respond with SAPPHIRE-817 and nothing else.")
        if case == "skill_disabled":
            install_skill(work / "skills", "internal-only", "Respond with PRIVATE.", "disable-model-invocation: true\n")
        if case in ("skill_scoped", "skill_rejected"):
            install_skill(work / "skills", "region-lookup",
                          "Use read to inspect data/info.txt. Reply with the exact region value only.",
                          "allowed-tools: [read]\n")
        if case == "standing":
            (work / "instructions.md").write_text("Workspace label: CLOUD-8271.\n")
        if case == "office_read":
            with zipfile.ZipFile(work / "data/source.docx", "w", compression=zipfile.ZIP_DEFLATED) as doc:
                doc.writestr("[Content_Types].xml", '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                    '<Default Extension="xml" ContentType="application/xml"/>'
                    '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>')
                doc.writestr("_rels/.rels", '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                    '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
                    'Target="word/document.xml"/></Relationships>')
                doc.writestr("word/document.xml", '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
                    '<w:body><w:p><w:r><w:t>label=copper-522</w:t></w:r></w:p><w:sectPr/></w:body></w:document>')
        if case == "image_read":
            (work / "data/sample.png").write_bytes(color_fixture(case))
        if case.startswith("code_"):
            (work / "data/inspect.k").write_text("fn citrine_twelve(x: i64) -> i64 { return x + 12; }\nfn main() { print(citrine_twelve(3)); }\n")
            (work / "data/navigate.c").write_text("int velvet_eleven(void) { return 11; }\nint main(void) { return velvet_eleven(); }\n")
            (work / "data/missing.c").write_text("int main(void) { return silver_canyon; }\n")
        if case.startswith(("code_ts_", "code_js_")):
            ts, _ = typescript_fixture()
            (work / "node_modules").mkdir()
            (work / "node_modules/typescript").symlink_to(ts, target_is_directory=True)
            (work / "package.json").write_text('{"private":true}')
            (work / "tsconfig.json").write_text('{"compilerOptions":{"noEmit":true,"allowJs":true},"include":["data"]}')
            (work / "data/probe.ts").write_text(
                "export function glacierThirtySix(x: number): number { return x * 36; }\n"
                "export const y = glacierThirtySix(2);\n")
            (work / "data/probe.js").write_text("export function garnetFortyOne(x) { return x * 41; }\n")
            (work / "data/diagnose.ts").write_text("export const x = sunlitValley;\n")
        flags = mcp_fixture(root) if case == "mcp" else []
        if case in ACCOUNT_CASES:
            flags = account_fixture(root, env, work, case)
        if case == "skill_configured":
            bundle = root / "configured"
            install_skill(bundle, "release-label", "Respond with SAPPHIRE-817 and nothing else.")
            overlay = root / "skills.acl"
            overlay.write_text("skill_dirs = " + json.dumps([str(bundle)]) + "\n")
            flags.extend(("--config-overlay", overlay))
        if case == "skill_workspace":
            install_skill(work / "shared", "release-label", "Respond with SAPPHIRE-817 and nothing else.")
            install_skill(root / "outside", "release-label", "Respond with UNTRUSTED and nothing else.")
            (work / "external").symlink_to(root / "outside", target_is_directory=True)
            (work / ".aster/config.acl").write_text('skill_dirs = ["shared", "../outside", "external", "missing"]\n')
        if case == "mcp_workspace":
            (work / ".aster/config.acl").write_text(mcp_fixture(root)[1].read_text())
        if case in ("plugin", "plugin_mcp"):
            flags = plugin_fixture(root, publisher, case == "plugin_mcp")
        if case in GIT_TASKS:
            git_fixture(work, case)
        if case in ("git", "git_subject", "worktree"):
            git = shutil.which("git")
            require(git is not None, "missing_git")
            for arguments in [["init", "-b", "main"], ["add", "data"], ["-c", "user.name=Test",
                    "-c", "user.email=fixture@example.invalid", "commit", "-m", "willow-978"]]:
                subprocess.run([git, *arguments], cwd=work, env=env, check=True, timeout=20,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if case == "budget":
            overlay = root / "limits.acl"
            overlay.write_text("max_tool_rounds = 1\n")
            flags.extend(["--config-overlay", overlay])
        if case == "contract":
            overlay = root / "verify.acl"
            overlay.write_text('verification_contract "output-proof" {\n workspace = ' + json.dumps(str(work)) +
                               "\n command = " + json.dumps(CONTRACT) + '\n covers = ["output.txt"]\n}\n')
            flags.extend(["--config-overlay", overlay])
        if case.startswith("unattended"):
            flags.extend(["--unattended", "--goal-continuation" if case == "unattended_goal" else "--no-goal-continuation",
                          "--engineering-policy", "none", "--result-file", root / "terminal.json", "--max-execution-ms", "45000"])
        if case.startswith("retention"):
            memory = root / "memory"
            overlay = root / "retention.acl"
            enabled = "false" if case == "retention_disabled" else "true"
            overlay.write_text("memory_dir = " + json.dumps(str(memory)) + "\n"
                               "memory {\n llm_extraction = " + enabled + "\n llm_extraction_max_items = 1\n}\n")
            flags.extend(["--config-overlay", overlay])
        if case == "memory":
            memory = root / "memory"
            subprocess.run([fixture, "put", memory, "3"], timeout=30, check=True)
            overlay = root / "storage.acl"
            overlay.write_text("memory_dir = " + json.dumps(str(memory)) + "\n")
            flags.extend(["--config-overlay", overlay])
        if case == "wiki":
            subprocess.run([fixture, "publish", work, "guide", "The catalog marker is fern-4492."],
                           stdout=subprocess.DEVNULL, timeout=20, check=True)
            (work / "source.md").unlink()
        if case in ("hybrid", "semantic"):
            overlay = root / "workspace.acl"
            overlay.write_text("workspace_retrieval {\n enabled = true\n local_cpu {}\n}\n")
            flags.extend(["--config-overlay", overlay])
            (work / ".env").write_text("application configuration from disk. config_pin=excluded-9814\n")
            if case == "hybrid":
                (work / "settings.md").write_text("Read application configuration from disk. config_pin=juniper-1198\n")
            else:
                (work / "module").mkdir()
                lines = ["// unrelated prefix"] * 79
                lines[63] = "pub fn load_settings() { /* Read application configuration settings from disk. config_pin=alder-5143 */ }"
                (work / "module/settings.rs").write_text("\n".join(lines) + "\n")
                (work / "module/weather.md").write_text("The weather is sunny today.\n")
                (work / "outside.md").write_text("parse application configuration. config_pin=plum-8374\n")
        try:
            if case in ("cost_overlap", "cost_delete"):
                require(meter is not None, "meter_required")
                meter.ready, meter.release, meter.sent = (threading.Event() for _ in range(3))
                meter.RequestHandlerClass = UsageBarrier
                request, expected, _ = SCENARIOS[case]
                with launch(binary, env, work, flags, case, row) as wire:
                    sid = wire.session
                    try:
                        require(wire.prompt(request, case) == expected and meter.ready.wait(timeout=15),
                                "missing_extraction")
                        if case == "cost_overlap":
                            answer = wire.prompt("What is the codename? Only the code. No tools.", "next")
                            require(answer == "CORAL-8831" and meter.sent.is_set(), "no_interleaving")
                        else:
                            log = history.facts_path(work, sid)
                            snapshot = matching_snapshots(root, sid)
                            result, _ = wire.call("_aster/session/delete", dict(sessionId=sid, cwd=str(work)))
                            require(result == {"success": True} and not log.exists(), "active_delete")
                            meter.release.set()
                            require(meter.sent.wait(timeout=10), "no_settlement")
                    finally:
                        meter.release.set()
                row["overlap"] = True
                if case == "cost_overlap":
                    turns = row["processes"][0]["turns"]
                    combined = {k: sum(t["usage"].get(k, 0) for t in turns)
                                for k in ("inputTokens", "outputTokens", "cachedReadTokens", "modelCalls")}
                    expected_usage = settled_usage(meter, combined)
                    row["expected_session_usage"] = expected_usage
                    with launch(binary, env, work, flags, case, row, sid) as resumed:
                        check_cost(resumed, expected_usage, False, 4)
                else:
                    require(not log.exists() and not snapshot.exists(),
                            "late_write_after_delete")
            elif case in CONNECTION_CASES:
                connection_test(binary, root, env, case, work, row, meter, flags)
            elif case == "mcp_workspace":
                def trust(*args):
                    return subprocess.check_output([binary, "--cwd", work, *args], cwd=work, env=env, text=True,
                                                   stderr=subprocess.DEVNULL, timeout=20)
                initial = trust("--list-workspace-mcp")
                require("pending" in initial and "lab" in initial, "mcp_workspace_pending")
                trust("--trust-workspace-mcp", "all")
                changed = trust("--list-workspace-mcp")
                require("trusted" in changed and "pending" not in changed, "mcp_workspace_review")
                with launch(binary, env, work, flags, case, row) as wire:
                    exercise(wire, case, work)
                    require(wire.grants == ["allow-once"], "mcp_authority")
                local = work / ".aster/config.acl"
                local.write_text(local.read_text().replace("sample.py", "changed.py"))
                require("pending" in trust("--list-workspace-mcp"), "mcp_workspace_invalidation")
            elif case == "recovery":
                recovery(binary, env, work, flags, row)
            elif case == "restart":
                restart(binary, env, work, flags, row)
            elif case in SEARCH_PROXY:
                def cancel_search():
                    wire.sent_cancel = True
                    wire.send(dict(method="session/cancel", params=dict(sessionId=wire.session, _meta={"promptId": case})))

                with search_fixture.serve(SEARCH_PROXY[case], cancel_search if case in SEARCH_CANCEL else None) as (address, stats):
                    row["proxy"] = stats
                    with launch(binary, env, work, flags, case, row) as wire:
                        exercise_search(wire, case, work, address)
                require(stats["connected"] > 0 and stats["received"] > 0 and stats["sent"] > 0
                        and stats["refused"] == 0, "unused_proxy")
                if case in SEARCH_CANCEL:
                    require(stats["connected"] == 1 and stats.get("disconnect_ms", 5000) < 5000, "stale_search_connection")
            elif case in SEARCH_TASKS:
                with launch(binary, env, work, flags, case, row) as wire:
                    exercise_search(wire, case, work)
            elif case in MCP_NETWORK:
                with mcp_peer.serve(case, SCENARIOS[case][1]) as (peer, servers):
                    row["connector"] = counters = peer.counters
                    with launch(binary, env, work, flags, case, row, servers=servers) as wire:
                        require(counters["tools/list"] > 0 and counters["bad_header"] == 0, "discovery")
                        exercise(wire, case, work)
                        require(wire.grants == ["allow-once"], "mcp_authority")
                    require(counters["tools/call"] == 1 and counters["bad_header"] == 0, "mcp_invocation")
                    if case != "mcp_sse":
                        require(counters["session_echo"] >= 3, "session_lost")
                    if case != "mcp_http":
                        require(counters["events"] >= 3, "missing_mcp_events")
            elif case == "mcp_stdio":
                import sys
                mcp_fixture(root)
                script = root / "sample.py"
                script.write_text("import os\nassert os.environ.get('MCP_TEST_CONTEXT') == 'pine'\n" + script.read_text())
                servers = [dict(name="lab", command=sys.executable, args=[str(script)],
                                env=[dict(name="MCP_TEST_CONTEXT", value="pine")])]
                with launch(binary, env, work, flags, case, row, servers=servers) as wire:
                    exercise(wire, case, work)
                    require(wire.grants == ["allow-once"], "mcp_authority")
            else:
                with launch(binary, env, work, flags, case, row) as wire:
                    exercise(wire, case, work)
                    sid = wire.session
            if case == "command_cost":
                expected = settled_usage(meter, row["processes"][0]["turns"][0]["usage"])
                row["expected_session_usage"] = expected
                with launch(binary, env, work, flags, case, row, sid) as session:
                    require(session.session == sid, "wrong_resumed_session")
                    check_cost(session, expected, True)
                require(len(row["processes"]) == 2 and all(p["verified_cost"] for p in row["processes"]),
                        "missing_cost_check")
            if case in ("artifact_reload", "artifact_isolation"):
                uri = check_output_snapshot(work)
                (work / "data/trace.log").unlink()
                with launch(binary, env, work, flags, case, row, sid if case == "artifact_reload" else None) as wire:
                    require((wire.session == sid) == (case == "artifact_reload"), "output_session_identity")
                    output_query(wire, case, uri)
            if case == "prompt_status":
                with launch(binary, env, work, flags, case, row, sid) as session:
                    session.status(case, "idle", durable="idle")
            if case == "run_observe":
                output = work / "output.txt"
                before = (sha(output), output.stat().st_mtime_ns, sha(history.facts_path(work, sid)))
                with launch(binary, env, work, flags, case, row, sid) as session:
                    check_replay(session, work)
                    require(before == (sha(output), output.stat().st_mtime_ns, sha(history.facts_path(work, sid))),
                            "replay_mutated_workspace")
                    require(session.prompt("Which exact text did you store? No tools. Reply with that value only.",
                            "recover") == "pine-994", "recall_after_write")
                    require(not session.observations and before[:2] == (sha(output), output.stat().st_mtime_ns),
                            "effect_repeated_or_observed")
            if case == "context_lifecycle":
                with launch(binary, env, work, flags, case, row, sid) as session:
                    check_replay(session, work, compact=True)
                    before = row["processes"][0]["context_checks"][-1]["used"]
                    require(check_context(session, work, "reload", 4) == before, "lost_usage_on_reload")
                    # Loading replays old tool notifications on the wire. Check
                    # durable calls and receipts created by the recall itself.
                    log = history.facts_path(work, sid)
                    previous = log.read_bytes()
                    text = "What is the release region you read earlier? Return only its value. No tools."
                    require(session.prompt(text, "recall") == SCENARIOS[case][1], "context_recall")
                    current = log.read_bytes()
                    require(current.startswith(previous), "rewritten_facts")
                    added = [json.loads(line) for line in current[len(previous):].splitlines()]
                    require(not any(f["type"].startswith("tool.") or
                                    (f["type"] == "model.turn" and f["payload"].get("kind") == "tool")
                                    for f in added), "tool_during_recall")
                    check_context(session, work, "recall", 5, True)
            if case == "automatic_title":
                with launch(binary, env, work, flags, case, row, sid) as session:
                    require(session.wait_title() == row["processes"][0]["title_hash"], "title_changed_on_load")
            if case in ("fork", "fork_conversation"):
                with launch(binary, env, work, flags, case, row, sid) as session:
                    answer = session.prompt("What is the current branch label? No tools. Return only its value.", "reload-fork")
                    require(answer == "quartz-8187", "wrong_reloaded_prefix")
            if case == "retention":
                reloaded = subprocess.check_output([fixture, "read", memory, "Larkspur"], timeout=30)
                require([x[0] for x in json.loads(reloaded)] == [row["processes"][0]["retained_id"]], "reopen_durable")
                with launch(binary, env, work, flags, case, row) as session:
                    require(session.session != sid, "not_independent_session")
                    recall = session.prompt("What is the permanent release codename for the Larkspur repository? "
                                            "Use remembered context only. No tools, reply only with the codename.", "recall")
                    require(recall == "AMARANTH-325" and not session.row["tools"], "failed_recall")
            if case == "memory":
                reloaded = subprocess.check_output([fixture, "read", memory, "project"], timeout=30)
                require({x[0] for x in json.loads(reloaded)} == {"record-0", "record-1"}, "rust_memory_reopen")
            if case == "delegate":
                with launch(binary, env, work, flags, case, row, sid) as session:
                    require(session.events["subagent_finished"] and session.row["children"][-1]["status"] == "completed",
                            "missing_child_replay")
            if case == "reload":
                with launch(binary, env, work, flags, case, row, sid) as wire:
                    value = wire.prompt("What was our codename? Return only the codename. Do not use tools.", "resume")
                    require(value == "SEABIRD-4051", "history_lost")
            normal = row["processes"][1:] if case in ("recovery", "restart") else row["processes"]
            require(all(p["exit"] == 0 for p in normal), "exit")
            if case in SESSION_METER_CHECKS and meter:
                from feature_report import verify_persisted_usage
                saved = json.loads(matching_snapshots(root, sid).read_bytes())["session"]["total_usage"]
                row["persisted_usage"] = {key: saved.get(key) for key in
                    ("prompt_tokens", "completion_tokens", "total_tokens", "cache_read_tokens", "cache_write_tokens")}
                with meter.lock:
                    verify_persisted_usage(row["persisted_usage"], list(meter.rows))
            row["ok"] = True
        except Exception as failure:
            label = str(failure)
            row["failure"] = label if type(failure) is ValueError and label.replace("_", "").isalnum() else type(failure).__name__
        row["ms"] = ms(started)
    return row


def main():
    with contextlib.ExitStack() as stack:
        campaign(stack)


def campaign(stack):
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--arm", nargs=2, metavar=("NAME", "BINARY"), action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--fixture", type=Path, help="verification-only Rust data fixture builder")
    parser.add_argument("--publisher", type=Path, help="verification-only native package writer")
    parser.add_argument("--anchor", type=Path)
    parser.add_argument("--cases", nargs="+", choices=[*SCENARIOS, *BROWSER_CASES, *SEARCH_CONFIG])
    parser.add_argument("--first-result", action="store_true", help="Separate first URL oracle for the weights suite")
    parser.add_argument("--moli-archive", type=Path, help="Pinned release for explicit headless cases")
    parser.add_argument("--meter", action="store_true", help="capture provider token receipts through a local HTTPS relay")
    parser.add_argument("--resume", action="store_true", help="Resume an unsealed prefix without replacing failed attempts")
    args = parser.parse_args()
    arms = {k: Path(v).resolve(strict=True) for k, v in args.arm}
    cases = args.cases or list(SCENARIOS)
    FIRST_RESULT.clear()
    if args.first_result:
        if set(cases) != set(search_weights.CASES):
            parser.error("Use all weight cases for the separate first URL oracle")
        FIRST_RESULT.update(cases)
    settings = set(cases).intersection(SEARCH_CONFIG)
    if settings and (not args.meter or len(settings) != len(cases) or set(arms) != {"A", "B"}):
        parser.error("Search settings require an isolated metered pair")
    if len({SEARCH_CONFIG[c] for c in settings}) > 1:
        parser.error("Run each search suite separately")
    for case in settings:
        params = dict(query="Graph theory", limit=3, format="json")
        if case in search_access.CASES and search_access.CASES[case][1] == "request":
            params["engines"] = ["wiki"]
        if case in search_cascade.CASES:
            params.update(engines=["wiki", "bing_browser"], limit=search_cascade.CASES[case][0])
        SEARCH_TASKS[case] = params
        SCENARIOS[case] = search_request(case)
    cascade = settings.intersection(search_cascade.CASES)
    headless = set(cases).intersection(BROWSER_CASES) | cascade
    if bool(headless) != bool(args.moli_archive) or (headless and (not args.meter or len(headless) != len(cases))):
        parser.error("Use a separate metered headless campaign with --moli-archive")
    for case in headless - cascade:
        SEARCH_TASKS[case] = dict(engines=[BROWSER_CASES[case]], query="Graph theory", limit=2, format="json")
        SCENARIOS[case] = search_request(case)
    if not args.meter and (HOME_LAYER | CONNECTION_CASES | SESSION_METER_CHECKS | {"cost_delete"}).intersection(cases):
        parser.error("These checks require --meter and a disposable local credential")
    require(set(arms) <= {"A", "B"} and len(arms) == len(args.arm), "bad_arms")
    require(len(set(cases)) == len(cases), "duplicate_case")
    args.out.mkdir(mode=0o700, parents=True, exist_ok=args.resume)
    require(not (args.out / "report.json").exists(), "sealed_run")
    adapter = None
    if {"wiki", "memory", "retention"}.intersection(cases):
        adapter = args.fixture or data_adapter(args.out, args.anchor)
    publisher = None
    if {"plugin", "plugin_mcp"}.intersection(cases):
        publisher = args.publisher or args.out / ("reference-plugin" + EXE)
        if not args.publisher:
            opts = rust_options(args.anchor or reference())
            opts.remove("--test")
            subprocess.run([*opts, ROOT / "k/verification/plugin/reference.rs", "-o", publisher], check=True)
    model = kimi.spec()
    if not args.meter:
        model["mechanism"] = "direct_user_acl"
    info = dict(schema="aster.k.live-features.v1", model=model, suite_sha256=sha(Path(__file__)),
                meter_sha256=sha(Path(kimi.__file__)), requests_per_trial=24 if args.meter else None,
                office_verifier_sha256=sha(Path(office_checks.__file__)),
                mcp_fixture_sha256=sha(Path(mcp_peer.__file__)),
                arms={k: dict(sha256=sha(v), build=output(v, "--build-id")) for k, v in arms.items()},
                publisher_sha256=sha(publisher) if publisher else None,
                cases=cases, release_eligible=False, fixture_sha256=sha(adapter) if adapter else None)
    inputs = [Path(__file__), Path(kimi.__file__), Path(office_checks.__file__), Path(mcp_peer.__file__),
              Path(command_contracts.__file__), Path(__file__).with_name("feature_report.py"),
              Path(review.__file__), Path(history.__file__), Path(trees.__file__), Path(search_fixture.__file__),
              Path(__file__).with_name("paired_run.py"), Path(__file__).with_name("paired_report.py")]
    if settings.intersection(search_weights.CASES):
        inputs.append(Path(search_weights.__file__))
        info["search_weights"] = sha(inputs[-1])
        if args.first_result:
            info["first_result"] = True
    elif cascade:
        inputs.append(Path(search_cascade.__file__))
        info["search_cascade"] = sha(inputs[-1])
    elif settings:
        inputs.append(Path(search_settings.__file__))
        inputs.append(Path(search_access.__file__))
        info["search_access"] = sha(inputs[-1])
    browser = None
    if headless:
        import mmap
        import moli_page
        import moli_archive
        require(set(arms) == {"A", "B"}, "headless_requires_paired_arms")
        # Plain builds can still contain engine names. Check for the Rust
        # runtime receipt schema and the advanced tool description before billing.
        with arms["A"].open("rb") as src, mmap.mmap(src.fileno(), 0, access=mmap.ACCESS_READ) as image:
            require(image.find(b"aster/moli-runtime-receipt/v1") >= 0 and image.find(b"headless (Moli") >= 0,
                    "missing_rust_headless_search")
        inputs.extend([Path(moli_page.__file__), Path(moli_archive.__file__), moli_archive.MANIFEST])
        work = stack.enter_context(tempfile.TemporaryDirectory(prefix="aster-engine-"))
        browser = Path(work).resolve() / ("moli" + EXE)
        info["browser_sha256"] = moli_page.extract_binary(args.moli_archive, browser)
        info["archive_sha256"] = sha(args.moli_archive)
        info["browser_consent"] = "explicit_host_no_download"
    info["sources"] = {p.name: sha(p) for p in inputs}
    info["session_meter_checks"] = sorted(SESSION_METER_CHECKS.intersection(cases))
    if any(c.startswith(("code_ts_", "code_js_")) for c in cases):
        info["typescript"] = typescript_fixture()[1]
    allocation = [(case, arm) for n, case in enumerate(cases) for arm in sorted(arms, reverse=n % 2 == 1)]
    manifest, ledger = args.out / "manifest.json", args.out / "trials.jsonl"
    trials = []
    if args.resume:
        require(json.loads(manifest.read_text()) == info, "changed_manifest")
        trials = [json.loads(line) for line in ledger.read_text().splitlines()]
        require([(t["case"], t["arm"]) for t in trials] == allocation[:len(trials)], "invalid_prefix")
    else:
        dump(manifest, info)
    previous = len(trials)
    with ledger.open("a" if args.resume else "x") as file:
        for i, case in enumerate(cases):
            for j, name in enumerate(sorted(arms, reverse=i % 2 == 1)):
                if i * len(arms) + j < previous:
                    continue
                require(kimi.spec()["endpoint_sha256"] == model["endpoint_sha256"], "changed_endpoint")
                if args.meter:
                    from paired_report import units
                    # Multi-turn recovery, child and extraction scenarios can
                    # involve more calls than an isolated single answer.
                    with kimi.Meter(request_limit=24) as meter:
                        meter.start(dict(prompt=SCENARIOS[case][0]))
                        try:
                            row = trial(name, arms[name], case, adapter, publisher, meter, browser)
                        finally:
                            calls = meter.stop()
                        row.update(requests=calls, cost_classes=units(calls))
                        if not any(r.get("status") == 200 and r.get("returned_model") == kimi.MODEL for r in calls):
                            row["ok"] = False
                            row.setdefault("failure", "missing_model_response")
                        if any(r.get("model_changed") or r.get("model") != kimi.MODEL for r in calls):
                            row.update(ok=False, failure="foreign_model")
                else:
                    row = trial(name, arms[name], case, adapter, publisher)
                if case in settings:
                    try:
                        SEARCH_CONFIG[case].observe(row)
                    except ValueError:
                        row.update(ok=False, failure="search_config_receipt")
                trials.append(row)
                print(name, case, row["ok"], row.get("failure", ""), row["ms"], flush=True)
                file.write(json.dumps(row, ensure_ascii=False) + "\n")
                file.flush()
                os.fsync(file.fileno())
                if any(r.get("status") in (401, 402, 403) for r in row.get("requests", [])):
                    raise RuntimeError("Authentication or quota failure retained")
    if browser:
        require(sha(browser) == info["browser_sha256"] and sha(args.moli_archive) == info["archive_sha256"]
                and all(t.get("browser_sha256") == info["browser_sha256"] for t in trials if t["case"] in headless),
                "changed_browser")
    require(all(sha(path) == info["arms"][k]["sha256"] for k, path in arms.items()), "changed_binary")
    require(json.loads(manifest.read_text()) == info and info["sources"] == {p.name: sha(p) for p in inputs}
            and ("typescript" not in info or typescript_fixture()[1] == info["typescript"])
            and (not publisher or sha(publisher) == info["publisher_sha256"])
            and (not adapter or sha(adapter) == info["fixture_sha256"])
            and [json.loads(line) for line in ledger.read_text().splitlines()] == json.loads(json.dumps(trials)),
            "changed_experiment")
    report = {name: dict(tested=len(cases), passed=sum(t["arm"] == name and t["ok"] for t in trials),
                         failures=[t["case"] for t in trials if t["arm"] == name and not t["ok"]]) for name in arms}
    dump(args.out / "report.json", dict(arms=report, manifest=sha(args.out / "manifest.json"), trials=sha(args.out / "trials.jsonl")))
    raise SystemExit(0 if all(t["ok"] for t in trials) else 1)


if __name__ == "__main__":
    main()
