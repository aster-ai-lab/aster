"""Exercise the paired protocol hosts, validating both with Core's wire reader."""
from contextlib import ExitStack
from datetime import datetime, timezone
import base64
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
import time

from agent_release_contracts import FIXTURE, probe, run_contracts
from candidate import dump
from toolchain import ROOT, sha, SYSTEM, ARCH, EXE

MOLI_MANIFEST = ROOT/"crates/code/core/resources/moli-runtime-manifest.json"
import kimi
import moli_page
import paired_report as metrics
import sdk_report


def check_cancel(payload, verifier, row):
    page = payload["page"]
    first, replay = payload["receipt"], payload["replay"]
    records = [(payload["start"], payload["initial"]), (payload["command"], first), (payload["command"], replay)]
    data = "".join(json.dumps(dict(command=cmd, receipt=receipt, page=page))+"\n" for cmd, receipt in records)
    checks, _ = probe(verifier, data.encode())
    row["wire_valid"] = (len(checks) == 3 and all(checks) and checks[1] == checks[2]
                         and checks[0]["identity_digest"] == checks[1]["identity_digest"])
    row["events"] = len(page["events"])
    if type(payload["cancel_ms"]) is not int or payload["cancel_ms"] < 0:
        raise ValueError("Invalid cancellation time")
    row["cancel_ms"] = payload["cancel_ms"]
    row["executing"] = any(e["event"]["type"] == "tool_execution_start" and
                           e["event"]["payload"].get("name") == "bash" for e in page["events"])
    row["replay"] = (payload["initial"]["replayed"] is False and first["replayed"] is False
                     and replay["replayed"] is True and first["state"] == replay["state"] == page["state"] == "cancelled"
                     and replay["latest_event_sequence_exclusive"] == page["latest_sequence_exclusive"])
    row["complete"] = not page["has_more"] and not page["retention_gap"]
    streams = [c for c in row["requests"] if c.get("stream")]
    row["provider"] = (len(streams) == 1 and streams[0].get("finish") == "tool_calls"
                       and streams[0].get("has_prompt") and all(
                           c.get("status") == 200 and c.get("model") == kimi.MODEL == c.get("returned_model")
                           and not c.get("error") and not c.get("model_changed") and c.get("sent_usage")
                           and c.get("sent_finish") and c.get("request_sha256") and c.get("response_sha256")
                           for c in row["requests"]))
    row["usage"] = not metrics.units(row["requests"])["missing_requests"]
    row["ok"] = all(row[k] is True for k in ("wire_valid", "replay", "complete", "executing", "provider", "usage"))


def cursor_evidence(reference, pages):
    events = reference["events"]
    cursor = None
    received = []
    counts = []
    valid = len(events) >= 2 and len(pages) >= 3
    for index, page in enumerate(pages):
        batch = page["events"]
        counts.append(len(batch))
        valid &= all(page[k] == reference[k] for k in (
            "identity", "state", "schema", "first_available_sequence", "latest_sequence_exclusive"))
        valid &= page["after_event_sequence"] == cursor and page["retention_gap"] is False
        received.extend(batch)
        cursor = len(received) - 1
        valid &= page["next_after_event_sequence"] == cursor
        valid &= page["has_more"] is (len(received) < len(events))
        valid &= len(batch) == (1 if index == 0 else min(3, len(events) - len(received) + len(batch)))
        valid &= bool(batch) == (index < len(pages) - 1)
    def digest(items):
        return kimi.digest(json.dumps(items, sort_keys=True, separators=(",", ":")).encode())
    return dict(cursor_valid=valid and events == received, page_sizes=counts,
                events_sha256=digest(events), resumed_sha256=digest(received))


def check(payload, verifier, expected, row):
    command = payload["command"]
    first, replay, page = (payload[key] for key in ("receipt", "replay", "page"))
    extra = {"changes": payload["changes"]} if row["case"] == "write" else {}
    data = "".join(json.dumps(dict(command=command, receipt=receipt, page=page, **extra))+"\n"
                   for receipt in (first, replay)).encode()
    pages = payload["pages"] if row["case"] in ("write", "collision") else []
    if row["case"] in ("write", "collision"):
        row.update(cursor_evidence(page, pages))
        data += "".join(json.dumps(dict(command=command, receipt=replay, page=part))+"\n"
                        for part in pages).encode()
    responses, _ = probe(verifier, data)
    events = [record["event"] for record in page["events"]]
    row["events"] = len(events)
    row["wire_valid"] = len(responses) == 2 + len(pages) and all(responses) and responses[0] == responses[1]
    row["replay"] = (first["replayed"] is False and replay["replayed"] is True and
                     replay["state"] == page["state"] == "completed" and
                     replay["latest_event_sequence_exclusive"] == page["latest_sequence_exclusive"])
    row["complete"] = not page["has_more"] and not page["retention_gap"]
    answers = [e["payload"].get("text") for e in events if e["type"] == "agent_end"]
    streams = [c for c in row["requests"] if c.get("stream")]
    row["answer"] = len(answers) == 1 and isinstance(answers[0], str) and answers[0].strip() == expected
    expected_stops = ["tool_calls", "tool_calls", "stop"] if extra else ["stop"]
    if row["case"] in ("moli", "render"):
        expected_stops = ["tool_calls", "stop"]
        row["read_once"] = [e["payload"].get("name") for e in events if e["type"] == "tool_execution_start"] == ["read"]
    row["provider"] = ([s.get("finish") for s in streams] == expected_stops and streams[0].get("has_prompt")
                       and row["answer"] and streams[-1].get("visible_sha256") == kimi.digest(answers[0].encode())
                       and all(c.get("status") == 200 and c.get("model") == kimi.MODEL == c.get("returned_model")
                               and not c.get("error") and not c.get("model_changed") and c.get("sent_usage")
                               and c.get("sent_finish") and c.get("request_sha256") and c.get("response_sha256")
                               for c in row["requests"]))
    row["usage"] = not metrics.units(row["requests"])["missing_requests"]
    row["ok"] = row.get("cursor_valid", True) and (not extra or row["patch"]) and all(row[k] is True for k in ("wire_valid", "replay", "complete", "answer", "provider", "usage"))


def git(workspace, env, *args):
    return subprocess.check_output(["git", "-c", "core.hooksPath=/dev/null", *args], cwd=workspace,
                                   env=env, stderr=subprocess.DEVNULL, timeout=20)


def initialize(workspace, env):
    git(workspace, env, "init", "-q")
    (workspace/"tracked.txt").write_text("baseline")
    git(workspace, env, "add", "tracked.txt")
    git(workspace, env, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
        "commit", "-qm", "initial")
    (workspace/"tracked.txt").write_text("staged")
    git(workspace, env, "add", "tracked.txt")
    (workspace/"tracked.txt").write_text("unstaged")
    (workspace/"untracked.txt").write_text("unchanged")
    private = workspace/".aster"
    private.mkdir()
    (private/"private.txt").write_text("private")
    return git(workspace, env, "ls-files", "--stage", "-z")


def patch_check(workspace, env, index, code, changes):
    patch = base64.b64decode(changes["patch_base64"], validate=True)
    target = workspace/"parcel.txt"
    if target.is_symlink() or not target.is_file() or target.read_bytes() != code.encode():
        return False
    if git(workspace, env, "ls-files", "--stage", "-z") != index or changes["base_tree"] == changes["result_tree"]:
        return False
    # Reconstruct the exact expected patch with an independent temporary index.
    temporary = dict(env, GIT_INDEX_FILE=str(workspace.parent/"expected.index"))
    git(workspace, temporary, "add", "tracked.txt", "untracked.txt")
    before = git(workspace, temporary, "write-tree").decode().strip()
    git(workspace, temporary, "add", "parcel.txt")
    after = git(workspace, temporary, "write-tree").decode().strip()
    expected = git(workspace, temporary, "diff", "--binary", "--full-index", "--no-color", "--no-ext-diff",
                   "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", before, after, "--")
    return (patch == expected and changes["base_tree"] == "git-tree:" + before
            and changes["result_tree"] == "git-tree:" + after)


def moli_fixture(root, workspace, env, code):
    manifest = json.loads(MOLI_MANIFEST.read_text())
    target = {"arm64": "aarch64", "x64": "x86_64"}[ARCH] + "-" + {
        "darwin": "apple-darwin", "linux": "unknown-linux-gnu", "win32": "pc-windows-msvc"}[SYSTEM]
    cache = root/"moli-cache"
    version = manifest["version"]
    folder = cache/version/target
    for path in (cache, cache/version, folder, workspace/"data"):
        path.mkdir(mode=0o700)
    file = folder/("moli" + EXE)
    file.write_bytes(code.encode())
    file.chmod(0o700)
    dump(folder/"receipt.json", dict(schema="aster/moli-runtime-receipt/v1", version=version,
        target=target, archive_sha256=manifest["assets"][target]["sha256"], binary_sha256=sha(file)))
    env["ASTER_MOLI_CACHE_DIR"] = str(cache)
    (root/"moli.txt").write_text(str(file))
    return file


def trial(binary, verifier, code, case="start", browser=None):
    prompt = f"Return exactly this alphanumeric code: {code}. Preserve case. No other text or tools."
    if case in ("moli", "render"):
        prompt = (f"Experiment {kimi.digest(code.encode())[:12]}. Use read exactly once on data/result.txt. "
                  "Return only the exact alphanumeric code in that file. No other tools or text.")
    if case == "write":
        prompt = ('Use the write tool exactly once with these literal JSON arguments: '
                  + json.dumps(dict(file_path="parcel.txt", content=code)) +
                  f'. Then call bash once with exactly this command: test -f parcel.txt && grep -Fxq {code} parcel.txt'
                  '. After successful verification reply with the exact alphanumeric content only. No other tools or text.')
    if case == "collision":
        checkpoint = f"Return exactly {code} with no other text or tools."
        prompt = f"<resume run={checkpoint}>"
    if case == "cancel":
        prompt = (f"Test {code}. Use bash exactly once with the exact command `sleep 30`. "
                  "Do not alter the command or use any other tool.")
    row = dict(case=case, utc=datetime.now(timezone.utc).isoformat(), ok=False, prompt_sha256=kimi.digest(prompt.encode()))
    with tempfile.TemporaryDirectory(dir=ROOT/"target" if case == "write" else None) as tmp, kimi.Meter(request_limit=6) as meter, ExitStack() as stack:
        root = Path(tmp)
        workspace, env = kimi.isolated(root)
        acl = meter.overlay(root)
        acl.write_text(f'default_model = "{kimi.SELECTED}"\n' + acl.read_text())
        env["ASTER_CONFIG"] = str(acl)
        (root/"asset.acl").write_bytes(FIXTURE.read_bytes())
        (root/"prompt.txt").write_text(prompt)
        if case == "collision":
            (root/"checkpoint.txt").write_text(checkpoint)
        if case == "write":
            (root/"write.txt").write_text(code)
            index = initialize(workspace, env)
        if case == "moli":
            fixture = moli_fixture(root, workspace, env, code)
        if case == "render":
            address, hits = stack.enter_context(moli_page.serve(code))
            (workspace/"data").mkdir(mode=0o700)
            (root/"render.txt").write_text(address)
            env["ASTER_MOLI_EXECUTABLE"] = str(browser)
        meter.start({"prompt": prompt})
        start = time.monotonic_ns()
        try:
            proc = subprocess.run([binary], cwd=workspace, env=env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=180)
            row["exit"] = proc.returncode
        except subprocess.TimeoutExpired:
            row["timeout"] = True
            return row
        finally:
            row["ms"] = (time.monotonic_ns()-start)/1e6
            row["requests"] = [sdk_report.request(c) for c in meter.stop()]
        if not proc.returncode:
            try:
                payload = json.loads(proc.stdout)
                if case == "write":
                    row["patch"] = patch_check(workspace, env, index, code, payload["changes"])
                if case == "cancel":
                    check_cancel(payload, verifier, row)
                else:
                    check(payload, verifier, code, row)
                    if case == "render":
                        row["render_verified"] = (bool(hits) and (workspace/"data/result.txt").read_bytes() == code.encode())
                        row["ok"] = row["ok"] and row["render_verified"] and row["read_once"]
                    if case == "moli":
                        row["cache_verified"] = (fixture.read_bytes() == b"modified" and
                            (workspace/"data/result.txt").read_bytes() == code.encode())
                        row["ok"] = row["ok"] and row["cache_verified"] and row["read_once"]
                    if case == "collision":
                        row["conflict_rejected"] = payload.get("conflict_rejected") is True
                        row["ok"] = row["ok"] and row["conflict_rejected"]
            except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
                row["invalid_output"] = True
    return row


def compare(binaries, out, *, cancel=False, collision=False, moli=False, render=None):
    rows = []
    model = kimi.spec()
    browser = None
    if render:
        browser = binaries["B"].parent/("browser"+EXE)
        moli_page.extract_binary(render, browser)
        binaries["browser"] = browser
    orders = ("AB", "BA", "AB") if render or cancel or collision or moli else ("AB", "BA") * 3
    for i, order in enumerate(orders):
        code = "Parcel" + secrets.token_hex(5)
        case = "render" if render else "moli" if moli else "collision" if collision else "cancel" if cancel else "start" if i < 3 else "write"
        for arm in order:
            row = trial(binaries[arm], binaries["validator"], code, case, browser)
            rows.append(dict(arm=arm, repeat=i, **row))
            print("Protocol replay", arm, i, row["ok"], row.get("exit"), len(row["requests"]), flush=True)
        if rows[-2]["prompt_sha256"] != rows[-1]["prompt_sha256"] or kimi.spec() != model:
            raise ValueError("Changed paired protocol inputs")
    dump(out/"trials.json", rows)
    arms = {}
    for arm in "AB":
        selected = [r for r in rows if r["arm"] == arm]
        usage = metrics.token_ledger(c for r in selected for c in r["requests"])
        arms[arm] = dict(n=len(selected), passed=sum(r["ok"] for r in selected), usage=usage,
                         wall_ms=metrics.distribution([r["ms"] for r in selected]))
        if cancel:
            arms[arm]["cancel_ms"] = metrics.distribution([r.get("cancel_ms") for r in selected])
    failed = [f'{r["arm"]}-{r["repeat"]}' for r in rows if not r["ok"]]
    schema = "aster.k.protocol-render.v1" if render else "aster.k.protocol-moli.v1" if moli else "aster.k.protocol-collision.v2" if collision else "aster.k.protocol-cancel.v1" if cancel else "aster.k.protocol-live.v2"
    return dict(schema=schema, model=kimi.SELECTED, total=len(rows), failed=failed,
                arms=arms, price_envelope=metrics.price_envelope(arms["A"]["usage"], arms["B"]["usage"]),
                trials_sha256=sha(out/"trials.json"), release_eligible=False,
                binaries={key: sha(binary) for key, binary in binaries.items()})


if __name__ == "__main__":
    import argparse
    from functools import partial
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--cancel", action="store_true")
    mode.add_argument("--collision", action="store_true")
    mode.add_argument("--moli", action="store_true")
    mode.add_argument("--render", type=Path)
    flags, rest = parser.parse_known_args()
    cancel = flags.cancel
    run_contracts("protocol", Path(__file__), partial(compare, cancel=cancel, collision=flags.collision, moli=flags.moli, render=flags.render), [FIXTURE, Path(moli_page.__file__), Path(__file__).with_name("moli_archive.py"), MOLI_MANIFEST, Path(__file__).with_name("contracts.py"), ROOT/"k/verification/protocol/reference.rs",
                  Path(kimi.__file__), Path(metrics.__file__), Path(sdk_report.__file__)], live=True, probe_name="cancel" if cancel else "live", argv=rest)
