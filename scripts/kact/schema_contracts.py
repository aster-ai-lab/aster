"""Compare the compiled K validator with the pinned official validation suite."""
import argparse
from collections import Counter
import json
from pathlib import Path
import subprocess

from candidate import dump, output
from toolchain import sha

REVISION = "5010d028b8ad1ae1cce4ee85e495730cd38f374a"


def applies(spec, dialect=2020):
    if not spec:
        return True
    for constraint in spec.split(","):
        version = int(constraint.lstrip("<="))
        if constraint.startswith("<="):
            valid = dialect <= version
        elif constraint.startswith("="):
            valid = dialect == version
        else:
            valid = dialect >= version
        if dialect <= version:
            return valid
    return valid


def rows(group, key, rule=None, skip=None):
    if not applies(group.get("compatibility")):
        skip = "other_dialect"
    elif not skip and "format-assertion" in group.get("tags", []):
        skip = "optional_format_assertion"
    elif not skip and group.get("externalSchemas"):
        skip = "external_document"
    if "schema" in group:
        rule = group["schema"]
    if "tests" in group:
        for i, child in enumerate(group["tests"]):
            yield from rows(child, f"{key}/{i}", rule, skip)
    else:
        yield (key, dict(schema=rule, data=group["data"]), group["valid"], skip)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--suite", type=Path, required=True)
    p.add_argument("--binary", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    args = p.parse_args()
    commit = output("git", "-C", args.suite, "rev-parse", "HEAD")
    if commit != REVISION or output("git", "-C", args.suite, "status", "--porcelain", "--", "validation/tests"):
        raise ValueError("Expected the pinned unmodified validation suite")
    entries = []
    inputs = {}
    for file in sorted((args.suite / "validation/tests").glob("*.json")):
        entries.extend(rows(json.loads(file.read_text()), file.stem))
        inputs[file.name] = sha(file)
    if len(entries) != 2830:
        raise ValueError("Incomplete test checkout")
    skipped = Counter(skip for _, _, _, skip in entries if skip)
    eligible = [(key, case, expected) for key, case, expected, skip in entries if not skip]
    data = "".join(json.dumps(d, ensure_ascii=False, allow_nan=False) + "\n" for _, d, _ in eligible)
    result = subprocess.run([args.binary.resolve()], input=data.encode(), capture_output=True, timeout=120)
    actual = result.stdout.decode().splitlines()
    if result.returncode or len(actual) != len(eligible):
        print("exit", result.returncode, "last", len(actual), eligible[len(actual)][0] if len(actual) < len(eligible) else "")
        raise ValueError(result.stderr[-300:])
    checks = []
    for (key, _, valid), answer in zip(eligible, actual, strict=True):
        checks.append(dict(key=key, expected=valid, actual=answer, ok=answer == str(valid).lower()))
    failures = [r for r in checks if not r["ok"]]
    dump(args.out, dict(schema="aster.k.json-schema-test.v1", dialect=2020, suite=commit, inputs=inputs,
                        binary_sha256=sha(args.binary), excluded=skipped, checks=checks))
    print("draft2020-12", len(checks), "failed", len(failures), "excluded", skipped)
    print("failed by file", dict(Counter(r["key"].split("/")[0] for r in failures)))
    if failures:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
