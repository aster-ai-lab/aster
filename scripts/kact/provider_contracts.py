"""Synthetic Desktop Settings operations. The host ACL is always a temporary file."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile

from candidate import dump
from toolchain import sha


MARKERS = ("fixture-credential-84", "header-secret-84", "environment-value-83")
INSPECT = {"action": "inspect"}
SEED = '''# before { "providers" }
default_model = "one/org/m"
providers "one" { api_key = env("TEST_LOCAL_REFERENCE")
 models "org/m" { wrong = "}" } models "keep" {} }
providers "bad" { protocol = "unknown" }
providers "two" { api_key = "fixture-credential-84" models "org/m" {} }
'''
SETTINGS = '''default_model = "orphan/model"
providers "anthropic" {
  protocol = "openai"
  base_url = "http://127.0.0.1:9/v1/"
  api_key = "fixture-credential-84"
  headers = { "X-Sample" = "header-secret-84" }
  session_id_header = "X-Detail"
  models "keep" {}
}
providers "p" {
  protocol = "claude" models "a" { apiKey = env("TEST_LOCAL_REFERENCE") } models "b" {}
}
providers "custom" { baseUrl = "https://example.invalid/anthropic/v1" models "model" {} }
providers "cursor" { models "hidden" {} }
providers "codex" { models "hidden" {} }
providers "unsafe" { base_url = "https://example.invalid/?token=fixture-credential-84" }
providers "auth" { base_url = "https://a:fixture-credential-84@example.invalid" }
providers "fragment" { base_url = "https://example.invalid/#fixture-credential-84" }
'''


def invoke(binary, path, work, env, action, flags=()):
    if path.is_relative_to(work):
        raise ValueError("This suite never edits a workspace ACL")
    args = ["--list-provider-settings"] if action is None else ["--provider-file", json.dumps(action, ensure_ascii=False)]
    run = subprocess.run([binary, "--config", path, "--cwd", work, *flags, *args], cwd=work, env=env,
                         stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
    if any(secret.encode() in run.stdout for secret in MARKERS):
        return dict(ok=False, leaked=True)
    if run.returncode:
        return dict(ok=False)
    entries = [json.loads(line) for line in run.stdout.splitlines()]
    for entry in entries:
        if "path" in entry:
            if entry["path"] != str(path):
                raise ValueError("Unexpected path")
            entry["path"] = "$acl"
    return dict(ok=True, result=entries)


def fingerprint(raw):
    return sha256(raw).hexdigest()


def cases(binary, root):
    work = root / "workspace"
    user = root / "home"
    for d in (work, user):
        d.mkdir()
    env = {k: os.environ[k] for k in ("PATH", "SystemRoot", "WINDIR", "COMSPEC") if k in os.environ}
    env.update(HOME=str(user), USERPROFILE=str(user), ASTER_HOME=str(user / ".aster"), ASTER_LOG_FILE="0",
               ASTER_STATE_HOME=str(user / "state"), TEST_LOCAL_REFERENCE=MARKERS[2], LANG="en_US.UTF-8")
    (work / ".aster").mkdir()
    (work / ".aster/config.acl").write_text('providers "untrusted" { models "external" {} }')
    path = user / "测试 settings.acl"

    def test(name, request, expected, *, before=None, after=None, flags=()):
        if before is not None:
            path.write_bytes(before)
        old = path.read_bytes() if path.is_file() else None
        try:
            result = invoke(binary, path, work, env, request, flags)
            actual = path.read_bytes() if path.is_file() else None
            observed = None if actual is None else fingerprint(actual)
            unchanged = actual == (old if after is None else after)
            private = after is None or os.name == "nt" or stat.S_IMODE(path.stat().st_mode) == 0o600
            ok = unchanged and private and "leaked" not in result and expected(result)
            return dict(name=name, passed=bool(ok), digest=observed, response=result, private=private, bytes_ok=unchanged)
        except Exception as exc:
            return dict(name=name, passed=False, exception=type(exc).__name__)

    def denied(row):
        return not row["ok"]

    def empty(row):
        return row == dict(ok=True, result=[dict(entries=[])])

    def inspected(raw):
        return lambda row: row["ok"] and row["result"][0]["revision"] == fingerprint(raw)

    def remove(content, name, **kw):
        return dict(action="remove", revision=fingerprint(content), provider=name, **kw)

    yield test("no_side_effect_on_missing_file", INSPECT, empty)
    seed = SEED.encode()
    yield test("inspect_recoverable", INSPECT, lambda row: inspected(seed)(row) and
               row["result"][0]["entries"][0]["invalidModels"] == ["org/m"] and
               row["result"][0]["entries"][1]["invalid"] and not row["result"][0]["invalid"], before=seed)
    remove_nested = remove(seed, "one", model="org/m")
    edited = seed.replace(b'default_model = "one/org/m"', b'').replace(b'models "org/m" { wrong = "}" }', b'')
    yield test("unknown_fields", remove_nested | {"extra": 1}, denied)
    yield test("conflicting_actions", remove_nested, denied, flags=("--list-provider-settings",))
    yield test("missing_model", remove(seed, "one", model="missing"), denied)
    yield test("bad_type", remove(seed, "one", model=22), denied)
    yield test("wrong_revision", remove_nested | dict(revision="0" * 64), denied)
    yield test("preserve_comments_and_env", remove_nested, empty, after=edited)
    yield test("stale_revision", remove_nested, denied)
    yield test("remove_invalid", remove(edited, "bad"), empty,
               after=edited.replace(b'providers "bad" { protocol = "unknown" }', b''))
    for missing, text in enumerate(('providers "one" { models "m" { }', 'default_model = ["broken"',
                                    '# { comment\nproviders "one" { models "foo" {}', 'providers "one" { } }')):
        raw = text.encode()
        yield test(f"syntax_{missing}", INSPECT, lambda row: row["ok"] and
                   row["result"][0]["line"] == (2 if missing == 2 else 1) and
                   row["result"][0]["column"] > 0 and "revision" not in row["result"][0], before=raw)
        yield test(f"cannot_edit_syntax_{missing}", remove(raw, "one"), denied)
    for name, raw, kw in [
            ("provider", b'providers "one" {} providers "one" {}', {}),
            ("model", b'providers "one" { models "m" {} models "m" {} }', {"model": "m"}),
            ("default", b'default_model="one/m"\ndefault_model="one/m"\nproviders "one" {}', {})]:
        yield test("ambiguous_" + name, remove(raw, "one", **kw), denied, before=raw)
    last = b'providers "one" {}'
    yield test("last_entry", remove(last, "one"), empty, before=last, after=b"# Aster\n")
    large = b'#' + b'x' * (1024 * 1024)
    yield test("limit", INSPECT, denied, before=large)
    yield test("too_large_edit", remove(large, "one"), denied)
    for sep in ("\n", "\r\n"):
        for label in ("one", "示例", 'build"quote'):
            for front in (False, True):
                prefix = f"splice_{len(sep)}_{label}_{int(front)}"
                current = "default_model = " + json.dumps(label + "/vendor/text", ensure_ascii=False)
                entry = 'providers ' + json.dumps(label, ensure_ascii=False) + ' { models "vendor/text" {} }'
                lines = ["# unaffected", current, entry] if front else ["# unaffected", entry, current]
                raw = (sep.join(lines) + sep + "# tail").encode()
                proposed = raw.replace(current.encode(), b"").replace(entry.encode(), b"")
                yield test(prefix, remove(raw, label), empty, before=raw, after=proposed)
    settings = SETTINGS.encode()
    yield test("public_projection", None, lambda row: row["ok"] and
               [(p["id"], p["protocol"]) for p in row["result"]] ==
               [("anthropic", "openai"), ("p", "anthropic"), ("custom", "anthropic")] and
               row["result"][0]["hasHeaders"] and row["result"][0]["hasKey"] and
               row["result"][0]["sessionHeader"] == "X-Detail", before=settings)
    yield test("model_credentials", INSPECT, lambda row: inspected(settings)(row)
               and row["result"][0]["entries"][1]["missing"] == ["b"])
    overlay = user / "overlay.acl"
    overlay.write_text('providers "p" { apiKey="fixture-credential-84" models "new" {} }')
    yield test("provider_merge", None, lambda row: row["ok"] and row["result"][1]["models"] == ["a", "b", "new"]
               and row["result"][1]["hasKey"], flags=("--config-overlay", overlay))
    path.unlink()
    target = user / "actual.acl"
    target.write_bytes(seed)
    path.symlink_to(target)
    yield test("link_read", INSPECT, denied)
    yield test("link_edit", remove_nested, denied)
    yield test("link_catalog", None, denied)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--arm", nargs=2, action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    arms = {a: Path(p).resolve(strict=True) for a, p in args.arm}
    hashes = {a: sha(p) for a, p in arms.items()}
    if len(set(hashes.values())) != len(args.arm) or not set(arms) <= {"A", "B"}:
        parser.error("Duplicate arm or binary")
    results = {}
    for arm, binary in arms.items():
        with tempfile.TemporaryDirectory(prefix="aster-settings-") as tmp:
            results[arm] = {row["name"]: row for row in cases(binary, Path(tmp).resolve())}
        if sha(binary) != hashes[arm]:
            raise ValueError("Binary changed")
        dump(args.out / f"{arm}.json", results[arm])
    failures = {a: [k for k, v in data.items() if not v["passed"]] for a, data in results.items()}
    differences = [k for k, v in results["A"].items() if v != results["B"].get(k)] if len(results) == 2 else []
    report = dict(count=len(next(iter(results.values()))), binaries=hashes, suite=sha(Path(__file__)),
                  failures=failures, differences=differences, model=False, release_eligible=False)
    dump(args.out / "summary.json", report)
    print(report["count"], failures, differences)
    if any(failures.values()) or differences:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
