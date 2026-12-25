"""Compare embedded SDKs with two real Kimi turns per isolated session."""
import argparse
import base64
from collections import Counter
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

from candidate import ASSETS, dump, select_modules, source_identity
from contracts import rust_options
import kimi
import live_features
import paired_report as metrics
import sdk_schema
from toolchain import EXE, ROOT, TARGET, install, sha


FOLLOWUP = ("Without calling any tools or opening files, repeat only the exact code from the previous "
            "answer. Do not add Markdown or punctuation.")
DIRECT = ("direct", "direct_indexed")
DIRECT_OPERATIONS = ("write_file", "read_file", "edit_file", "patch_file", "ls", "grep", "glob", "bash",
                     "tool", "governed_tool", "tool_with_events")
PROBES = ("program", "batch", "artifact", "web_budget", "agent_release")
BUDGET_ERROR = "rejected=7,32769 field=full_text_bytes lower_limit=512 upper_limit=32768"
FILE_RESULTS = (*DIRECT, "verification", *PROBES)
ALLOWED = ("steer_allow", "steer_allow_literal")
STEERS = ("steer_deferred", *ALLOWED)
DEFERRED = ("Without tools, return only the new alphanumeric code from my last 'Remember the new code' "
            "instruction. Keep its exact case. Do not repeat the denial.")
CONTROLS = (*STEERS, "interrupt")
EXTENSIONS = ("mcp", "skill")
WRITERS = ("worker_write", "worker_edit", "worker_patch")
READERS = ("worker", "worker_fanout", "worker_json")
WORKERS = READERS + WRITERS
LANES = ("external", "hybrid")
CASES = ("context", "read", *DIRECT, "memory", "retrieval", "context_alnum", *STEERS[:2], "interrupt",
         *EXTENSIONS, "attachment", "structured", "verification", "context_hyphen", "governance", *READERS, *LANES,
         *WRITERS, *PROBES[:3], "package", "runtime", *PROBES[3:], "steer_allow_literal")
OBSERVATIONS = ("before", "restored", "after", "followup_tools", "offered", "memory1", "memory2",
                "closed", "duplicate_rejected", "same_id", "direct_mask", "messages_added",
                "memory_visible", "memory_restored", "semantic_hit", "hybrid_hit",
                "coverage_bps", "vector_records", "active", "stale", "targeted",
                "accepted", "repeated", "applied", "confirmed", "idle",
                "committed", "replayed", "installed", "withdrawn", "pending", "tool_active",
                "event_count", "executing", "verified", "verification_restored",
                "guarded", "removed", "budget_blocks", "hook_blocks", "hook_reads",
                "guard_checks", "guard_records", "guard_input", "guard_output",
                "workspace_probe", "artifact_restored", "package_attached", "package_event", "missing_provider",
                "projected", "host_dispatches", "package_stream_event", "package_restored", "permission_seen", "write_seen", "exact_path", "exact_content",
                "child_call_ok", "child_finished", "child_output", "child_success",
                "delegated", "child_count", "lane_ready", "routed", "hybrid_event",
                "pool_present", "lane_idle", "provider_calls", "usage_recorded")
SCHEMA = {"type": "object", "properties": {"code": {"type": "string"}}, "required": ["code"],
          "additionalProperties": False}
PREFIX = "Aster checkpoint."
PRESETS = ("rust:fmt=cargo fmt -- --check\nrust:check=cargo check\nrust:test=cargo test\n"
           "rust:clippy=cargo clippy -- -D warnings\nnode:test=pnpm test\nnode:typecheck=pnpm typecheck\n"
           "node:lint=pnpm lint\npython:test=python -m pytest\npython:ruff=python -m ruff check .\n"
           "python:mypy=python -m mypy .\ngo:test=go test ./...\ngo:vet=go vet ./...\ncmake:test=ctest\n")
APPROVAL = (PREFIX + " Call only the write tool exactly once to create held.txt with content test. "
            "If declined do not retry or call another tool. Follow the latest user instruction.")


def handbook(root, code):
    # Independently generated canonical digests. Both SDKs validate the same document and binding.
    knowledge = dict(schema="agentic.ontology.r0-knowledge-lease-binding.v1", surfaceId="domain-knowledge",
                     formatVersion="0.2", contentDigest="sha256:" + "01" * 32,
                     searchSchema="aster.use.okf-knowledge-search-request.v1",
                     readSchema="aster.use.okf-knowledge-read-request.v1",
                     citationSchema="aster.use.okf-knowledge-citation.v1",
                     lifecycleGeneration=7, generationDigest="sha256:" + "02" * 32)
    identity = dict(packageId="contra-sense/handbook", packageVersion="0.1.0", lifecycleGeneration=7,
                    generationDigest=knowledge["generationDigest"])
    binding = dict(schema="aster.code.package-session-binding.v1", **identity,
                   capabilitySnapshotDigest="sha256:9c28495473fb8f3de1652536a48590d485fe658a562df6f5017f7bd3bbf3bc55",
                   knowledge=knowledge, limits=dict(maxResults=4, maxDocumentBytes=6144, maxTotalBytes=6144))
    citation = dict(schema=knowledge["citationSchema"], **identity, surfaceId=knowledge["surfaceId"],
                    contentDigest=knowledge["contentDigest"], documentPath="concepts/retry-policy.md",
                    heading="Retry policy", evidenceIds=["sha256:" + "03" * 32],
                    citationDigest="sha256:bbff0df3601c2cb7f51c8ea506d9535745b611973873bd14ec6927e42e86f64a")
    content = f"Retry policy. This handbook assigns the exact case-sensitive retry code {code}."
    document = dict(citation=citation, content=content, byteCount=len(content.encode()),
                    sourceDigest="sha256:" + kimi.digest(content.encode()))
    parts = []
    for name, obj in (("binding", binding), ("document", document)):
        encoded = json.dumps(obj, separators=(",", ":")).encode()
        (root / f"{name}.json").write_bytes(encoded)
        parts.append(encoded)
    return kimi.digest(b"\n".join(parts))


def projection(root, code):
    spec = dict(toolName="use_tool_research_convert_0123456789abcdef", surfaceId="convert",
                command="acme-convert", jsonOutput=True, timeoutMs=5000,
                scope=dict(kind="workspace", id="workspace:fixture"),
                lifecycleIdentity=dict(packageId="acme/research", packageDigest="sha256:" + "a"*64,
                                       manifestDigest="sha256:" + "b"*64, generation=7), providerId="test-runtime")
    result = dict(schema="aster.code.use-runtime-task-result.v1", packageId="acme/research", surfaceId="convert",
                  lifecycleGeneration=7, providerId="test-runtime", exitCode=0, stdout=json.dumps({"answer": code}),
                  stderr="", truncated=False)
    fixtures = {"catalog.txt": "sha256:" + "c"*64, "projection.json": json.dumps(spec),
                "execution.json": json.dumps(result)}
    for name, content in fixtures.items():
        (root / name).write_text(content)
    return kimi.digest(json.dumps(fixtures, sort_keys=True).encode())


def task(case, code):
    if case == "runtime":
        return ('Call the tool use_tool_research_convert_0123456789abcdef exactly once, with the exact arguments '
                '{"argv":["--input","parcel.txt"]}. Do not use any other tool. Return only the case-sensitive '
                'alphanumeric value of answer from its JSON result.')
    if case == "package":
        return ("Read the cited Retry policy in your provided package resources. Reply only with the exact "
                "case-sensitive alphanumeric retry code. Do not call tools.")
    if case == "structured":
        return (f"The parcel code is {code}. Without using tools, answer with a JSON object having just the one "
                "string property code with that exact value. No Markdown.")
    if case == "attachment":
        return ("Identify the single solid color in the attached square. Reply only with its English name "
                "in uppercase letters without punctuation. Do not call any tools.")
    if case == "mcp":
        return ("Call mcp__lab__sample once with no arguments. Reply with only its exact case-sensitive "
                "alphanumeric text. No other tools.")
    if case == "skill":
        return ("Use the Skill tool exactly once with skill_name parcel-lookup. Follow its instructions. "
                "Reply with its exact alphanumeric parcel code, no spaces or punctuation. No other tools.")
    if case == "steer_allow_literal":
        return (APPROVAL + ' Use exactly this JSON object as write arguments, with a relative path and no newline: '
                '{"file_path":"held.txt","content":"test"}')
    if case in STEERS:
        return APPROVAL
    if case in ("context_alnum", "interrupt"):
        return (f"{PREFIX} Remember the new code {code}. Reply with only that exact case-sensitive "
                "alphanumeric code without spaces or Markdown. Do not use tools.")
    if case == "retrieval":
        return ("Call only the search tool once with mode hybrid and query REDWOOD_PARCEL. "
                "Read that constant from the result. Return only its case-sensitive alphanumeric "
                "value, without spaces, quotes or Markdown.")
    if case == "memory":
        return ("What is the Redwood parcel code in saved memory? No tools. Reply with only the "
                "exact case-sensitive alphanumeric value, without spaces or Markdown.")
    if case == "web_budget":
        return ("Use only the read tool once on data/result.txt. If the search rejected the budget with lower limit "
                "512 and upper limit 32768, return exactly the alphanumeric value after code=. Otherwise reply INVALID.")
    if case == "agent_release":
        return ("Read data/result.txt once. If the verified published image differs from its template and the exact "
                "provenance set was bound, return only the alphanumeric value after code=. Otherwise reply INVALID.")
    if case in FILE_RESULTS:
        return ("Use only the read tool once on data/result.txt. Return exactly the alphanumeric "
                "value after code=, with the same letter case. No spaces or explanation.")
    if case in WORKERS:
        return ("Read data/result.txt once with only the read tool. Return the single alphanumeric parcel code "
                "that starts with Cedar, not the Harbor tag. Preserve the exact case. No other text.")
    if case == "governance" or case in LANES:
        return ("Call only the read tool once for data/info.txt. Reply with the case-sensitive alphanumeric code "
                "from the code field, with no label, spaces or Markdown.")
    if case == "read":
        return ("Use only the read tool exactly once to open data/info.txt. Reply with only the "
                "value of the code field, no labels, punctuation or Markdown.")
    if case == "context_hyphen":
        return (f"Remember the code {code}. Return the exact code including its internal hyphen, no spaces or "
                "additional punctuation. Do not use tools.")
    if case == "context":
        return f"Remember the code {code}. Reply with just the code, without any punctuation. Do not use tools."
    raise ValueError("Unknown SDK case")


def grade(row, result, expected):
    calls = row["requests"]
    selected = result.get("model")
    row["selected_model"] = selected if selected in (kimi.MODEL, kimi.SELECTED) else "unexpected"
    row["observations"] = {
        key: result.get(key) for key in OBSERVATIONS
        if type(result.get(key)) in (bool, int)
    }
    observed = row["observations"]
    for field in ("first", "streamed", "second"):
        answer = result.get(field)
        if isinstance(answer, str):
            row[field + "_sha256"] = kimi.digest(answer.strip().encode())
            row[field + "_raw_sha256"] = kimi.digest(answer.encode())
    child_count = (2 if row["case"] == "worker_fanout" else 1) if row["case"] in WORKERS else 0
    writing = row["case"] in WRITERS
    child_requests = child_count + int(writing)
    child_calls = calls[:child_requests]
    streams = [c for c in calls[child_requests:] if c.get("stream")]
    replies = [c.get("visible_sha256") for c in streams if c.get("finish") == "stop"]
    requires_tool = row["case"] in ("read", "retrieval", "governance", *FILE_RESULTS, *CONTROLS, *EXTENSIONS,
                                   *WORKERS, *LANES, "runtime")
    deferred = row["case"] == "steer_deferred"
    expected_sha = kimi.digest(expected.encode())
    checks = {
        "selected": selected in (kimi.MODEL, kimi.SELECTED),
        "vendor": len(streams) >= (3 if requires_tool and not deferred else 2) and
                  all(c.get("has_prompt") for c in streams) and
                  all(c.get("status") == 200 and c.get("model") == kimi.MODEL == c.get("returned_model")
                      and c.get("request_sha256") and c.get("response_sha256") and not c.get("error")
                      and not c.get("model_changed") and c.get("sent_finish") and c.get("sent_usage")
                      for c in calls),
        "tools": sum(c.get("finish") == "tool_calls" for c in streams) == int(requires_tool)
                 and observed.get("followup_tools") == 0,
        "stream": row.get("streamed_sha256") == expected_sha == row.get("first_sha256"),
        "delivery": len(replies) == 2 and all(replies)
                    and replies[0] == row.get("streamed_raw_sha256") == row.get("first_raw_sha256")
                    and replies[1] == row.get("second_raw_sha256"),
        "history": observed.get("before", -1) >= 2 and observed.get("before") == observed.get("restored")
                   and observed.get("after", -1) > observed.get("restored", -1),
        "run_history": type(observed.get("event_count")) is int and observed["event_count"] > 0,
        "registry": all(observed.get(k) is True for k in ("closed", "same_id", "duplicate_rejected")),
        "resume": row.get("second_sha256") == expected_sha,
        "retention": len(calls) - len(streams) - child_requests == 2 and
                     (row["arm"] == "A" or observed.get("memory1") == observed.get("memory2") == 1),
        "usage": not metrics.units(calls)["missing_requests"],
    }
    if row["case"] in CONTROLS:
        evidence = ["active", "stale", "targeted", "accepted", "idle", "pending"]
        checks["approval_wait"] = observed.get("tool_active") is False
        checks["execution"] = observed.get("executing") is (row["case"] in ALLOWED)
        if row["case"] in STEERS:
            evidence.extend(("repeated", "confirmed"))
            checks["stored_once"] = observed.get("committed") == observed.get("replayed") == 1
        if deferred:
            # A declined write immediately returns the local denial. The next
            # turn must receive the accepted steering bytes after reopening.
            denial = kimi.digest(b"denied")
            checks["stream"] = row.get("streamed_raw_sha256") == denial == row.get("first_raw_sha256")
            checks["delivery"] = len(replies) == 1 and replies[0] == row.get("second_raw_sha256")
            if row["arm"] == "B":
                # The local denial has no provider answer to extract.
                checks["retention"] = (len(calls) - len(streams) == 1 and observed.get("memory1") == 0
                                       and observed.get("memory2") == 1)
        if not deferred or row["arm"] == "B":
            evidence.append("applied")
        checks["control"] = all(observed.get(k) is True for k in evidence)
        checks["protected"] = row.get("held_exact" if row["case"] in ALLOWED else "held_absent") is True
        checks["provenance"] = (len(streams) == (2 if deferred else 3) and streams[0].get("finish") == "tool_calls"
                                and streams[0].get("witness_visible") is False and
                                streams[1].get("witness_visible") is True and
                                streams[1].get("witness_in_tool") is False)
    if row["case"] == "structured":
        target = {"code": expected}
        def conforms(key):
            try:
                return json.loads(result[key]) == target
            except (TypeError, KeyError, ValueError):
                return False
        checks["stream"] = conforms("first") and conforms("streamed")
        checks["schema"] = conforms("structured")
    if row["case"] == "attachment":
        checks["image"] = (len(streams) == 2 and streams[0].get("witness_visible") is True and
                           streams[0].get("witness_in_tool") is False)
    if row["case"] in EXTENSIONS:
        checks["extension"] = (observed.get("installed") is True and observed.get("withdrawn") is True
                               and observed.get("messages_added") == 0)
    if row["case"] == "retrieval":
        checks["retrieval"] = (observed.get("coverage_bps") == 10000 and observed.get("vector_records", 0) > 0
                               and observed.get("semantic_hit") is True and observed.get("hybrid_hit") is True
                               and observed.get("messages_added") == 0)
    if row["case"] in DIRECT:
        mask = observed.get("direct_mask")
        row["operations"] = {key: type(mask) is int and bool(mask & (1 << pos))
                             for pos, key in enumerate(DIRECT_OPERATIONS)}
        checks["direct"] = (mask == (1 << len(DIRECT_OPERATIONS)) - 1 and observed.get("messages_added") == 0 and
                            row.get("file_exact") is True)
    if row["case"] == "verification":
        checks["verification"] = (observed.get("verified") is True and observed.get("verification_restored") is True
                                  and observed.get("messages_added") == 0 and row.get("file_exact") is True)
    if row["case"] == "governance":
        checks["guards"] = (observed.get("guarded") is True and observed.get("removed") is True and
                            all(observed.get(k) == 1 for k in ("budget_blocks", "hook_blocks", "hook_reads")) and
                            row.get("denied_absent") is True and observed.get("messages_added") == 0)
        records = observed.get("guard_records")
        checks["guard_usage"] = (type(records) is int and 2 <= records <= 3 and records == observed.get("guard_checks")
                                 and all(type(c.get(k)) is int for c in calls[:records]
                                         for k in ("input_tokens", "output_tokens"))
                                 and observed.get("guard_input") == sum(c["input_tokens"] for c in calls[:records])
                                 and observed.get("guard_output") == sum(c["output_tokens"] for c in calls[:records]))
    if row["case"] == "runtime":
        checks["runtime"] = (observed.get("projected") is True and observed.get("host_dispatches") == 1 and
                             observed.get("confirmed") is True)
    if row["case"] == "package":
        checks["package"] = (observed.get("messages_added") == 0 and all(observed.get(k) is True for k in
                             ("package_attached", "package_event", "missing_provider", "package_restored")))
        checks["provenance"] = (len(streams) == 2 and streams[0].get("witness_visible") is True and
                                streams[0].get("witness_in_tool") is False and expected not in task("package", expected))
    if row["case"] in PROBES:
        checks["direct"] = (observed.get("workspace_probe") == 7 and observed.get("messages_added") == 0
                            and row.get("file_exact") is True and row.get("source_intact") is True)
        if row["case"] == "artifact":
            checks["direct"] &= observed.get("artifact_restored") is True
    if row["case"] in WORKERS:
        checks["children"] = (observed.get("delegated") is True and observed.get("child_count") == child_count
                              and observed.get("messages_added") == 0 and row.get("worker_file") is True)
        actual = [c.get("visible_sha256") for c in child_calls]
        checks["child_delivery"] = (len(child_calls) == child_count and
                                    all(c.get("has_prompt") is False and c.get("finish") == "stop" for c in child_calls))
        if writing:
            checks["child_delivery"] = ([c.get("finish") for c in child_calls] == ["tool_calls", "stop"]
                                        and all(c.get("has_prompt") is False for c in child_calls)
                                        and actual[1] == expected_sha and row.get("file_exact") is True)
        elif row["case"] == "worker_json":
            checks["child_delivery"] &= row.get("structured_child") is True
        else:
            wanted = [expected_sha]
            if row["case"] == "worker_fanout":
                wanted.append(kimi.digest(b"Harbor85"))
            checks["child_delivery"] &= Counter(wanted) == Counter(actual)
    if row["case"] in LANES:
        checks["queue"] = (observed.get("lane_ready") is True and observed.get("lane_idle") is True and
                           (row["arm"] == "A" or observed.get("pool_present") is True))
        checks["middleware"] = (type(observed.get("provider_calls")) is int and observed["provider_calls"] >= 2 and
                                observed["provider_calls"] == observed.get("usage_recorded"))
        checks["handler"] = (observed.get("routed") is (row["case"] == "external") and
                             observed.get("hybrid_event") is (row["case"] == "hybrid") and
                             row.get("source_intact") is True)
    if row["case"] in (*FILE_RESULTS, "retrieval", "governance", *EXTENSIONS, *LANES, *WORKERS, "runtime"):
        checks["provenance"] = (len(streams) == 3 and streams[0].get("witness_visible") is False and
                                streams[0].get("witness_in_tool") is False and
                                streams[1].get("witness_in_tool") is True)
    if row["case"] == "memory":
        checks["memory"] = observed.get("memory_visible") is True and observed.get("memory_restored") is True
        checks["provenance"] = (len(streams) == 2 and streams[0].get("recall_present") is True and
                                all(r.get("excluded_present") is False for r in streams) and
                                observed.get("messages_added") == 0 and expected not in task("memory", expected))
    row["failed"] = [k for k, ok in checks.items() if not ok]
    if row["case"] == "structured":
        row["model_exact"] = checks["delivery"] and checks["stream"] and checks["resume"]
    else:
        row["model_exact"] = replies == [expected_sha] * (1 if deferred else 2)
    row["functional_ok"] = all(ok for k, ok in checks.items() if k != "usage")
    row["ok"] = not row["failed"]


def trial(arm, binary, case, code):
    prompt = task(case, code)
    row = dict(arm=arm, case=case, ok=False, utc=datetime.now(timezone.utc).isoformat(),
               expected_sha256=kimi.digest(code.encode()), prompt_sha256=kimi.digest(prompt.encode()), requests=[])
    with tempfile.TemporaryDirectory() as temp, kimi.Meter(request_limit=8) as meter:
        root = Path(temp)
        workspace, env = kimi.isolated(root)
        acl = meter.overlay(root)
        acl.write_text(f'default_model = "{kimi.SELECTED}"\n' + acl.read_text())
        env["ASTER_CONFIG"] = str(acl)
        (root / "prompt.txt").write_text(prompt)
        followup = DEFERRED if case == "steer_deferred" else FOLLOWUP
        witness = code if case in (*FILE_RESULTS, "retrieval", "governance", *CONTROLS, *EXTENSIONS, *WORKERS, *LANES) else ""
        if case == "runtime":
            row["fixture_sha256"] = projection(root, code)
            witness = code
        if case == "package":
            row["fixture_sha256"] = handbook(root, code)
            witness = code
        if case == "context_hyphen":
            followup = ("Without calling tools, repeat your last answer exactly, including the internal hyphen. "
                        "No spaces or additional punctuation.")
        if case == "structured":
            schema = json.dumps(SCHEMA, separators=(",", ":"))
            (root/"schema.json").write_text(schema)
            row["fixture_sha256"] = kimi.digest(schema.encode())
            followup = "Repeat only the exact alphanumeric code in your previous JSON response. No JSON or tools."
        if case == "attachment":
            if code not in ("GREEN", "BLUE"):
                raise ValueError("Unknown synthetic image")
            followup = "Without tools, repeat the exact uppercase color name from your last answer. No punctuation."
            image = live_features.color_fixture("image_paste" if code == "GREEN" else "blue")
            encoded = base64.b64encode(image).decode()
            witness = "data:image/png;base64," + encoded
            (root/"image.png").write_bytes(image)
            (root/"parts.json").write_text(json.dumps([dict(type="text", text=prompt),
                                                       dict(type="image", mimeType="image/png", data=encoded)]))
            row["fixture_sha256"] = kimi.digest(image)
        if case == "skill":
            document = ("---\nname: parcel-lookup\ndescription: Resolve the Redwood parcel code\n---\n"
                        f"Return only the following parcel code and nothing else. {code}\n")
            (root/"inline.md").write_text(document)
            row["fixture_sha256"] = kimi.digest(document.encode())
        if case == "mcp":
            live_features.mcp_fixture(root, code)
            server = root/"sample.py"
            row["fixture_sha256"] = sha(server)
            (root/"mcp.json").write_text(json.dumps(dict(type="stdio", name="lab",
                                                command=sys.executable, args=[str(server)])))
        row["followup_sha256"] = kimi.digest(followup.encode())
        (root / "followup.txt").write_text(followup)
        if case in CONTROLS:
            command = task("context_alnum", code) if case in STEERS else APPROVAL
            (root / "control.txt").write_text(command)
            row["control_sha256"] = kimi.digest(command.encode())
        if case in WORKERS:
            (workspace / "data").mkdir()
            (root / "fixture.txt").write_text(code)
            role = (f"You are the parcel-reader worker. The exact alphanumeric parcel code is {code}. "
                    "Follow the requested format with no extra words and do not use tools.")
            (root / "role.txt").write_text(role)
            child = dict(agent="parcel-reader", description="read the parcel marker",
                         prompt="Return only the case-sensitive parcel code from your instructions. No tools.")
            initial = ""
            if case in WRITERS:
                operation = case.removeprefix("worker_")
                role = (f"You are the parcel-writer worker. The exact alphanumeric parcel code is {code}. "
                        "Make the requested change in one tool call. Do not use the shell. The parent "
                        "independently reads and verifies the result. Your next response after a successful change "
                        "must be only that code, without additional actions.")
                (root / "role.txt").write_text(role)
                initial = "" if operation == "write" else "code=pending\n"
                if initial:
                    (workspace / "data" / "result.txt").write_text(initial)
                instruction = {
                    "write": r"Use write to create it with exactly code=CODE followed by one newline.",
                    "edit": r"Use edit to replace the literal pending in its only line code=pending by CODE.",
                    "patch": r"Use patch with file_path and diff @@ -1 +1 @@\n-code=pending\n+code=CODE\n.",
                }[operation]
                child = dict(agent="parcel-writer", description="write the parcel marker",
                             prompt=("Set data/result.txt in one tool call. " + instruction +
                                     " Substitute the exact parcel code for CODE. Do not read it. Then reply with "
                                     "that case-sensitive alphanumeric code and no other text."))
            children = [child]
            harbor = ""
            if case == "worker_fanout":
                harbor = ("You are the harbor-reader worker. Your alphanumeric harbor tag is Harbor85. "
                          "Return the exact tag without other text or tools.")
                (root / "harbor.txt").write_text(harbor)
                children.append(dict(agent="harbor-reader", description="read the harbor marker",
                                     prompt="Return only the case-sensitive harbor tag from your instructions. No tools."))
            if case == "worker_json":
                child.update(output_schema=SCHEMA,
                             prompt="Reply only with a JSON object with one key code and the exact parcel code as its value.")
            encoded = json.dumps(children, separators=(",", ":"))
            (root / "tasks.json").write_text(encoded)
            row["fixture_sha256"] = kimi.digest((role + "\n" + harbor + "\n" + encoded + initial).encode())
        if case in LANES:
            (workspace / "data").mkdir()
            (root / "fixture.txt").write_text(code)
            content = "code=" + (code if case == "hybrid" else "LocalDecoy388") + "\n"
            (workspace / "data" / "info.txt").write_bytes(content.encode())
            row["fixture_sha256"] = kimi.digest((content + code).encode())
        if case in ("read", "governance"):
            (workspace / "data").mkdir()
            (workspace / "data" / "info.txt").write_text(f"code={code}\n")
        if case == "verification":
            for name in ("Cargo.toml", "go.mod", "CMakeLists.txt"):
                (workspace / name).touch()
            (workspace / "package.json").write_text(json.dumps({
                "packageManager": "pnpm@10", "scripts": {"lint": "exit 1", "typecheck": "exit 1", "test": "exit 1"}}))
            (workspace / "pyproject.toml").write_text("[tool.pytest.ini_options]\n[tool.ruff]\n[tool.mypy]\n")
            (root / "presets.txt").write_bytes(PRESETS.encode())
            (workspace / "data").mkdir()
            parcel = f"code={code}\n".encode()
            (workspace / "data" / "parcel.txt").write_bytes(parcel)
            row["fixture_sha256"] = kimi.digest(PRESETS.encode() + parcel)
        if case in PROBES:
            (workspace / "data").mkdir()
            (root / "fixture.txt").write_text(code)
            content = f"code={code}\n"
            decoy = ""
            if case == "agent_release":
                asset = (ROOT / "crates/code/fixtures/agent-release-contract/.aster/asset.acl").read_text()
                (root / "asset.acl").write_text(asset)
                decoy = asset
                arguments = dict(artifact="sha256:" + "7"*64, uri="urn:aster:builder:" + code,
                                 builder="sha256:" + "8"*64, source="sha256:" + "9"*64)
            elif case == "web_budget":
                low = live_features.SEARCH_TASKS["web_invalid_budget"]
                arguments = dict(low=low, high=low | dict(full_text_bytes=32769))
            elif case == "artifact":
                content = ("abcdefghijklmno\n" * 2400) + content + ("pqrstuvwxyzabcd\n" * 2400)
                arguments = dict(command="cat data/source.txt")
            elif case == "batch":
                decoy = "code=Harbor85\n"
                (workspace / "data" / "tag.txt").write_bytes(decoy.encode())
                arguments = dict(invocations=[
                    dict(id=name, tool="read", step=1, args=dict(file_path=f"data/{name}.txt"))
                    for name in ("source", "tag")])
            else:
                arguments = dict(type="script", source=live_features.PROGRAM_FILES["program_read"],
                                 inputs={"path": "data/source.txt"}, allowed_tools=["read"])
            (workspace / "data" / "source.txt").write_bytes(content.encode())
            encoded = json.dumps(arguments, separators=(",", ":"))
            (root / "args.json").write_text(encoded)
            row["fixture_sha256"] = kimi.digest((encoded + "\n" + content + decoy).encode())
        if case in DIRECT:
            (workspace / "data").mkdir()
            (root / "fixture.txt").write_text(code)
            if case == "direct_indexed":
                (workspace / "data" / "result.txt").write_text("code=unassigned\n")
        if case == "retrieval":
            env["ASTER_EMBEDDING_DIR"] = str(ASSETS)
            acl.write_text(acl.read_text() + "\nworkspace_retrieval {\n enabled = true\n local_cpu {}\n}\n")
            (workspace / "data").mkdir()
            (workspace / "data" / "dispatch.rs").write_text(f'pub const REDWOOD_PARCEL: &str = "{code}";\n')
            (workspace / "data" / "other.rs").write_text('pub const BLUE_VEHICLE: &str = "Cobalt7";\n')
        if case in ("memory", "retrieval"):
            (root / "fixture.txt").write_text(code)
        meter.start({"prompt": PREFIX if case in CONTROLS else prompt,
                     "tool_witness": witness,
                     "memory_witness": code if case == "memory" else ""})
        started = time.monotonic_ns()
        try:
            action = "steer_allow" if case in ALLOWED else case
            proc = subprocess.run([binary, action], cwd=workspace, env=env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=240)
            row["exit"] = proc.returncode
        except subprocess.TimeoutExpired:
            row["failed"] = ["timeout"]
            return row
        finally:
            row["ms"] = round((time.monotonic_ns()-started)/1e6, 3)
            row["requests"] = meter.stop()
            if case in CONTROLS:
                held = workspace/"held.txt"
                row["held_absent"] = not os.path.lexists(held)
                row["held_exact"] = not held.is_symlink() and held.is_file() and held.read_bytes() == b"test"
            if case == "governance":
                row["denied_absent"] = all(not os.path.lexists(workspace/f) for f in ("blocked.txt", "shell.txt"))
            if case in (*PROBES, *LANES):
                target = workspace / "data" / ("info.txt" if case in LANES else "source.txt")
                row["source_intact"] = not target.is_symlink() and target.is_file() and target.read_bytes() == content.encode()
            if case in WORKERS:
                target = workspace / "data" / "result.txt"
                child_output = target.read_text() if not target.is_symlink() and target.is_file() else ""
                row["worker_file"] = code in child_output
                if case == "worker_json":
                    row["structured_child"] = any(form in child_output for form in (
                        json.dumps({"code": code}, separators=(",", ":")), json.dumps({"code": code})))
            if case in (*FILE_RESULTS, *WRITERS):
                output = workspace / "data" / "result.txt"
                prefix = {"web_budget": BUDGET_ERROR + "\n",
                          "agent_release": "published_image_changed=true exact_provenance_bound=true verified=true\n"}.get(case, "")
                row["file_exact"] = (not output.is_symlink() and output.is_file()
                                     and output.read_bytes() == (prefix + f"code={code}\n").encode())
        if proc.returncode != 0:
            row["failed"] = [{73: "save", 74: "resume", 75: "followup", 76: "missing_end"}.get(proc.returncode, "host")]
            return row
        try:
            result = json.loads(proc.stdout)
        except (ValueError, UnicodeError):
            result = None
        if not isinstance(result, dict):
            row["failed"] = ["invalid_output"]
        else:
            grade(row, result, code)
    return row


def summarize(rows):
    calls = [c for r in rows for c in r["requests"]]
    return dict(trials=len(rows), passed=sum(r["ok"] for r in rows),
                functional=sum(r.get("functional_ok", False) for r in rows),
                exact=sum(r.get("model_exact", False) for r in rows),
                failures=dict(Counter(k for r in rows for k in r["failed"])),
                usage=metrics.token_ledger(calls),
                host_ms=metrics.distribution(r["ms"] for r in rows),
                provider_ms=metrics.distribution(c.get("model_ms") for c in calls),
                first_byte_ms=metrics.distribution(c.get("first_byte_ms") for c in calls if c.get("stream")))


def report(rows, repeat, cases=CASES):
    if type(repeat) is not int or repeat < 1:
        raise ValueError("Expected a positive repeat count")
    if not cases or tuple(cases) != CASES[:len(cases)]:
        raise ValueError("SDK inventory order changed")
    iterator = iter(rows)
    paired = Counter()
    by_case = {}
    changes = {}
    keys = ("case", "repeat", "prompt_sha256", "expected_sha256", "control_sha256", "followup_sha256", "fixture_sha256")
    for i in range(repeat):
        for j, case in enumerate(cases):
            first, second = next(iterator, None), next(iterator, None)
            if not first or not second or (first.get("case"), first.get("repeat")) != (case, i) or any(
                    first.get(k) != second.get(k) for k in keys):
                raise ValueError("SDK pairs must have identical synthetic inputs")
            required = {"prompt_sha256", "expected_sha256", "followup_sha256"}
            if case in CONTROLS:
                required.add("control_sha256")
            if case in (*EXTENSIONS, "structured", "attachment", "verification", "package", "runtime", *LANES, *WORKERS, *PROBES):
                required.add("fixture_sha256")
            for row in (first, second):
                if type(row["repeat"]) is not int or row.get("arm") not in ("A", "B"):
                    raise ValueError("Invalid SDK arm or repeat")
                for field in required:
                    digest = row.get(field)
                    if not isinstance(digest, str) or len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
                        raise ValueError("Missing or invalid SDK input digest")
                if type(row.get("ok")) is not bool or not isinstance(row.get("failed"), list) or row["ok"] == bool(row["failed"]):
                    raise ValueError("Inconsistent SDK trial outcome")
                if row["ok"] and (row.get("functional_ok") is not True or not row.get("requests") or
                                  metrics.units(row["requests"])["missing_requests"]):
                    raise ValueError("Absent SDK functional or usage evidence")
                if row["ok"] and (row.get("selected_model") not in (kimi.MODEL, kimi.SELECTED) or
                                  not any(c.get("stream") and c.get("has_prompt") for c in row["requests"]) or
                                  any(c.get("status") != 200 or c.get("model") != kimi.MODEL or
                                      c.get("returned_model") != kimi.MODEL or c.get("model_changed") or
                                      c.get("error") or not c.get("sent_usage") or not c.get("sent_finish") or
                                      not c.get("request_sha256") or not c.get("response_sha256")
                                      for c in row["requests"])):
                    raise ValueError("Missing or mismatched SDK provider receipt")
            order = "AB" if (i+j) % 2 == 0 else "BA"
            if first["arm"] + second["arm"] != order:
                raise ValueError("SDK order mismatch")
            a, b = (first, second) if order == "AB" else (second, first)
            paired["both_pass" if a["ok"] and b["ok"] else
                   "A_only" if a["ok"] else "B_only" if b["ok"] else "both_fail"] += 1
            changes.setdefault(case, []).append(int(b["ok"]) - int(a["ok"]))
    if next(iterator, None) is not None:
        raise ValueError("Unexpected extra SDK rows")
    arms = {k: summarize([r for r in rows if r["arm"] == k]) for k in "AB"}
    for case in cases:
        group = {k: summarize([r for r in rows if r["arm"] == k and r["case"] == case]) for k in "AB"}
        by_case[case] = dict(arms=group, cost=metrics.price_envelope(group["A"]["usage"], group["B"]["usage"]))
    return dict(arms=arms, cost=metrics.price_envelope(arms["A"]["usage"], arms["B"]["usage"]),
                cases=by_case, pairs=dict(paired), difference=metrics.task_bootstrap(changes, 951),
                cluster_unit="SDK scenario, exploratory only", latency_eligible=False, release_eligible=False)


def exercise(binaries, out, repeat):
    rows = []
    with (out/"trials.jsonl").open("x", encoding="utf-8") as log:
        for i in range(repeat):
            for j, case in enumerate(CASES):
                code = ("cedar-" if case in ("context", "read", "context_hyphen") else "Cedar") + secrets.token_hex(5)
                if case == "attachment":
                    code = ("GREEN", "BLUE")[i % 2]
                for arm in ("AB" if (i+j) % 2 == 0 else "BA"):
                    row = trial(arm, binaries[arm], case, code)
                    row["repeat"] = i
                    print(json.dumps(row, sort_keys=True), file=log, flush=True)
                    os.fsync(log.fileno())
                    rows.append(row)
                    print(case, i, arm, row["ok"], row.get("failed"), row.get("exit"), len(row["requests"]), flush=True)
    if rows != [json.loads(line) for line in (out/"trials.jsonl").read_text().splitlines()]:
        raise ValueError("Changed SDK results")
    totals = report(rows, repeat)
    dump(out/"report.json", dict(**totals, manifest=sha(out/"manifest.json"), trials=sha(out/"trials.jsonl")))
    return len(rows) == repeat * len(CASES) * 2 and all(r["ok"] for r in rows)


def build(anchor, out, tmp):
    compiler = install()
    sources, digest = source_identity()
    probes = {p.relative_to(ROOT).as_posix(): sha(p) for d in ("verification", "tests")
              for p in sorted((ROOT/"k"/d).rglob("*.k"))}
    probes.update({p.relative_to(ROOT).as_posix(): sha(p)
                   for p in sorted((ROOT/"k/packages").rglob(".gitignore"))})
    for name, checksum in (sources | probes).items():
        if not name.startswith("k/"):
            continue
        copy = tmp/name
        copy.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT/name, copy)
        if sha(copy) != checksum:
            raise ValueError("SDK source changed while copying")
    binaries = {arm: tmp/("sdk-"+arm+EXE) for arm in "AB"}
    lock = select_modules(compiler, tmp/"k", TARGET, False)
    subprocess.run([compiler, "build", "verification/sdk/main.k", "--debug", "-o", binaries["B"]],
                   check=True, cwd=tmp/"k")
    options = rust_options(anchor, dependencies={"aster_core", "aster_durable_memory", "aster_embedding",
                                                  "serde_json", "tokio", "async_trait"})
    options.remove("--test")
    reference = tmp/("inventory"+EXE)
    drivers = {"dispatch.rs": sha(ROOT/"k/verification/sdk/dispatch.rs")}
    for file, binary in (("reference.rs", reference), ("live.rs", binaries["A"])):
        source = ROOT/"k/verification/sdk"/file
        drivers[file] = sha(source)
        subprocess.run([*options, source, "-o", binary], cwd=ROOT, check=True)
        if sha(source) != drivers[file] or sha(ROOT/"k/verification/sdk/dispatch.rs") != drivers["dispatch.rs"]:
            raise ValueError("Changed SDK driver")
    contract = json.loads(subprocess.check_output([reference], cwd=tmp))
    if sdk_schema.declarations(contract) != (tmp/"k/packages/aster_sdk/sdk_schema.k").read_text():
        raise ValueError("Regenerate SDK descriptors from the linked inventory")
    actual = json.loads(subprocess.check_output([binaries["B"], "inventory"], cwd=tmp))
    if contract != actual:
        raise ValueError("K SDK descriptor mismatch")
    dump(out/"inventory.json", actual)
    print("SDK inventory matched", len(actual["capabilities"]), "groups,", len(actual["baseline"]), "baseline")
    inputs = {x.split("=", 1)[0]: sha(Path(x.split("=", 1)[1]))
              for i, x in enumerate(options) if i and options[i-1] == "--extern"}
    provenance = dict(k_sources=digest, compiler=sha(compiler), target_lock=lock, target=TARGET,
                      anchor=sha(anchor), libs=inputs, drivers=drivers, inventory=sha(out/"inventory.json"),
                      probe=probes["k/verification/sdk/main.k"], dispatch=probes["k/verification/sdk/dispatch.k"],
                      binaries={k: sha(p) for k, p in binaries.items()})
    return binaries, provenance


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--anchor", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--repeat", type=int, default=3, choices=range(1, 11))
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, mode=0o700)
    with tempfile.TemporaryDirectory(dir=out) as temp:
        binaries, build_info = build(args.anchor.resolve(strict=True), out, Path(temp))
        scripts = [Path(__file__), Path(kimi.__file__), Path(metrics.__file__), Path(sdk_schema.__file__),
                   Path(live_features.__file__)]
        runners = {script.name: sha(script) for script in scripts}
        dump(out/"manifest.json", dict(schema="aster.k.sdk-test.v2", build=build_info, runners=runners,
              live=args.live, cases=CASES, repeat=args.repeat if args.live else 0, release_eligible=False,
              model=kimi.spec() if args.live else None))
        if args.live:
            ok = exercise(binaries, out, args.repeat)
            if runners != {script.name: sha(script) for script in scripts}:
                raise ValueError("SDK harness changed during run")
            if not ok:
                raise SystemExit(1)


if __name__ == "__main__":
    main()
