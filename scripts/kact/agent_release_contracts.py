"""Compare admission, canonical ACL, publication and compatibility using the linked Core."""
import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

from candidate import dump, select_modules, source_identity
from contracts import rust_options
from toolchain import EXE, ROOT, TARGET, install, sha


FIXTURE = ROOT / "crates/code/fixtures/agent-release-contract/.aster/asset.acl"
IDENTITY = "sha256:4ca219aca2d3890e2cfe7325ccaba35bceaf9fd31ab21bb6621b9a33ddf877ac"
INVALID, VALID, UNSUPPORTED = 0, 1, 2


def digest(text):
    return "sha256:" + sha256(text.encode()).hexdigest()


def publication(seed):
    return dict(artifact=digest("image" + seed), references=[
        dict(kind="source", uri="https://example.test/code/" + seed, digest=digest("source" + seed)),
        dict(kind="builder", uri="urn:aster:builder:" + seed, digest=digest("build" + seed))])


def cases():
    original = FIXTURE.read_text()

    def change(old, new):
        if old not in original:
            raise ValueError("The fixture no longer matches the mutation")
        return original.replace(old, new, 1)

    yield "original", dict(source=original), VALID
    for name, result, before, after in [
            ("protocol", UNSUPPORTED, "agent.v1", "agent.v2"),
            ("name", UNSUPPORTED, "runtime.service", "runtime.other"),
            ("alias", VALID, "schema =", '"schema":'),
            ("comment", VALID, "agent_release {", "# header\nagent_release { // source"),
            ("quotes", VALID, '"http"', "'http'"),
            ("args", VALID, '"code", "harness"', '"code"\n "harness"'),
            ("exponent", VALID, "8080", "8.08e3"),
            ("level", VALID, "level = 1", "level = 1.000"),
            ("env", VALID, "  storage {", '  inference { endpoint_env_prefix = "MODEL_HOST_" }\n  storage {'),
            ("storage", VALID, 'workspace = "ephemeral"', 'workspace = "read_only"'),
            ("persistent", VALID, 'persistent_data = "none"', 'persistent_data = "external"'),
            ("version", INVALID, "agent.v1", "agent.v01"),
            ("contract", INVALID, "release.v1", "release.v9"),
            ("mime", INVALID, "v1+json", "v1+zip"),
            ("command", INVALID, "/usr/bin/aster", "/bin/sh"),
            ("interpreted", INVALID, "/usr/bin/aster", r"/usr/bin/\u0061ster"),
            ("arg", INVALID, "--manifest", "--ignored"),
            ("arity", INVALID, '"code",', '"code", "extra",'),
            ("unknown", INVALID, "  artifact {", '  artifact { other = "value"'),
            ("attribute-last-valid", VALID, "  artifact {", '  artifact { media_type = "bogus"'),
            ("attribute-last-invalid", INVALID, "v1+json\"", 'v1+json" media_type = "bogus"'),
            ("contract-overwrite", VALID, "  schema =", '  schema = "bad" schema ='),
            ("protocol-overwrite", INVALID, "agent.v1\"", 'agent.v1" protocol = "bad"'),
            ("collision", INVALID, "workspace.local", "runtime.service"),
            ("authority", INVALID, "secrets.external", "secret.other"),
            ("env-key", INVALID, "PROVIDER_API_KEY", "9_KEY"),
            ("malformed", INVALID, "runtime.service", "runtime..service"),
            ("traversal", INVALID, "/run/secrets/signing-key", "/run/secrets/../key"),
            ("mount", INVALID, "/run/secrets/signing-key", "/run/other/path"),
            ("destination", INVALID, 'target = "file"\n    destination = "/run/secrets/signing-key"',
             'target = "environment"\n    destination = "PROVIDER_API_KEY"'),
            ("health", INVALID, "/health/ready", "/health/live"),
            ("path", INVALID, "/health/ready", "/a//b"),
            ("transport", INVALID, '"http"', '"https"'),
            ("bad-cache", INVALID, 'cache = "ephemeral"', 'cache = "external"'),
            ("float", INVALID, "8080", "8080.5"),
            ("source", INVALID, "provenance \"source\"", "provenance \"builder\""),
            ("overflow", INVALID, 'level = 1', 'level = 9999999999999999999999999999'),
            ("double-root", INVALID, "agent_release {", "agent_release { }\nagent_release {"),
            ("bad-prefix", INVALID, "  storage {", '  inference { endpoint_env_prefix = "Invalid_" }\n  storage {')]:
        yield name, dict(source=change(before, after)), result
    for field, maximum, sample in (("port", 65535, 8080), ("level", 65535, 1),
                                   ("shutdown_grace_seconds", 3600, 30)):
        for n in (-1, 0, 1, 2, maximum-1, maximum, maximum+1):
            result = INVALID if n < 1 or n > maximum else UNSUPPORTED if field == "level" and n > 1 else VALID
            yield field + str(n), dict(source=change(f"{field} = {sample}", f"{field} = {n}")), result
    for i, uri in enumerate(("http://example.test", "urn:", "invalid", "https://example.test/#frag",
                             "https://example.test/?x=1", "https://a:p@example.test", "urn:a b",
                             "https://example.test:70000", "https://", "urn:" + "a"*2045)):
        yield "uri" + str(i), dict(source=change("urn:aster:builder:github-actions", uri)), INVALID
    for i in (65535, 65536, 65537):
        yield "limit" + str(i), dict(source=original.ljust(i)), INVALID if i > 65536 else VALID
    for n in range(80):
        # Vary a real value so the cache cannot collapse the admitted entries.
        seed = f"r{n:02d}"
        source = change("8080", str(1000+n))
        binding = publication(seed)
        if n % 2:
            binding["references"].reverse()
        yield "base." + seed, dict(source=source), VALID
        yield "bind." + seed, dict(source=source, bind=binding), VALID
        bad = json.loads(json.dumps(binding))
        if n % 5 == 0:
            bad["references"].pop()
        elif n % 5 == 1:
            bad["references"][1] = bad["references"][0]
        elif n % 5 == 2:
            bad["references"][0]["kind"] = "other"
        elif n % 5 == 3:
            bad["artifact"] = "sha256:" + "A"*64
        else:
            bad["references"][1]["uri"] = "https://example.test/?token=fixture"
        yield "invalid." + seed, dict(source=source, bind=bad), INVALID


def probe(binary, data):
    start = time.perf_counter_ns()
    result = subprocess.run([binary], input=data, capture_output=True, check=True, timeout=120)
    elapsed = (time.perf_counter_ns() - start) / 1e6
    return [json.loads(line) for line in result.stdout.splitlines()], elapsed


def grade(value):
    if value is None:
        return INVALID
    if (not isinstance(value, dict) or set(value) != {"identity", "canonical", "verified"}
            or type(value["verified"]) is not bool or not value["canonical"].endswith("\n")
            or value["identity"] != digest(value["canonical"])):
        return -1
    return VALID if value["verified"] else UNSUPPORTED


def compare(binaries, out):
    inputs = list(cases())
    data = "".join(json.dumps(row, sort_keys=True) + "\n" for _, row, _ in inputs).encode()
    checked = {arm: probe(binary, data) for arm, binary in binaries.items()}
    records = []
    for (case, _, expected), a, b in zip(inputs, checked["A"][0], checked["B"][0], strict=True):
        success = a == b and grade(a) == expected and grade(b) == expected
        if case == "original":
            success = success and a.get("identity") == IDENTITY
        records.append(dict(case=case, expected=expected, A=grade(a), B=grade(b), same=a == b, ok=success,
                            identities=[(v or {}).get("identity") for v in (a, b)]))
    by_arm = {arm: dict(ms=ms, passed=sum(r[arm] == r["expected"] for r in records))
              for arm, (_, ms) in checked.items()}
    failed = [r["case"] for r in records if not r["ok"]]
    result = dict(schema="aster.k.release-parity.v1", total=len(inputs), groups=dict(Counter(e for _, _, e in inputs)),
                  passed=len(records)-len(failed), failed=failed, arms=by_arm, release_eligible=False,
                  binaries={arm: sha(binary) for arm, binary in binaries.items()},
                  inputs_sha256=sha256(data).hexdigest(), fixture_sha256=sha(FIXTURE))
    if out:
        dump(out/"trials.json", records)
        result["trials_sha256"] = sha(out/"trials.json")
    print("Agent release", len(inputs), "cases", by_arm, "failed", failed[:30], flush=True)
    return result

def run_contracts(suite, driver, compare_cases, fixtures, *, live=False, probe_name="live", argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--anchor", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args(argv)
    anchor = args.anchor.resolve(strict=True)
    out = args.out.resolve()
    out.mkdir(parents=True)
    compiler = install()
    inputs, digest_k = source_identity()
    entry = Path("verification")/suite/(probe_name+".k" if live else "main.k")
    scripts = (Path(__file__), *fixtures, driver, ROOT/"k"/entry, ROOT/"k"/entry.with_name(probe_name+".rs" if live else "reference.rs"))
    pinned = {p: sha(p) for p in scripts}
    dependencies = {"aster_core", "serde_json"}
    if live:
        dependencies.add("tokio")
    if suite == "protocol" and live and anchor.suffix == ".rlib":
        dependencies.add("aster_search")
    options = rust_options(anchor, dependencies=dependencies)
    options.remove("--test")
    libraries = {opt.split("=", 1)[0]: sha(Path(opt.split("=", 1)[1]))
                 for i, opt in enumerate(options) if i and options[i-1] == "--extern"}
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        work = Path(tmp)
        for name, checksum in inputs.items():
            if not name.startswith("k/"):
                continue
            target = work/name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT/name, target)
            if sha(target) != checksum:
                raise ValueError("Product changed during copy")
        for folder, ext in (("verification", "*.k"), ("tests", "*.k"), ("packages", ".gitignore")):
            for origin in (ROOT/"k"/folder).rglob(ext):
                file = work/origin.relative_to(ROOT)
                file.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(origin, file)
        lock = select_modules(compiler, work/"k", TARGET, False)
        binaries = {key: work/(suite+"-"+key+EXE) for key in "AB"}
        subprocess.run([*options, scripts[-1], "-o", binaries["A"]], check=True, cwd=ROOT)
        if live:
            binaries["validator"] = work/("validator"+EXE)
            subprocess.run([*options, ROOT/"k"/entry.with_name("reference.rs"), "-o", binaries["validator"]],
                           check=True, cwd=ROOT)
        subprocess.run([compiler, "build", entry, "--debug", "-o", binaries["B"]],
                       check=True, cwd=work/"k")
        if sha(work/"k"/entry) != pinned[scripts[-2]]:
            raise ValueError("Contract test changed during copy")
        report = compare_cases(binaries, out)
    if any(sha(file) != expected for file, expected in pinned.items()):
        raise ValueError("Contract verification inputs changed")
    dump(out/"report.json", dict(**report, k_sources=digest_k, target=TARGET, target_lock=lock,
                                compiler=sha(compiler), anchor=sha(anchor), libraries=libraries,
                                drivers={file.relative_to(ROOT).as_posix(): value for file, value in pinned.items()}))
    raise SystemExit(int(bool(report["failed"])))


if __name__ == "__main__":
    run_contracts("release", Path(__file__), compare, [FIXTURE])
