"""Recheck the arm64 macOS CLI pair and its unmodified offline test outputs."""
import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "scripts" / "kact"))
from candidate import source_identity
from contracts import suite_sources
from live_cli import identity, sha


SUITES = {
    "tui_913_hermetic": (15, 0),
    "shipped_tui_e2e": (66, 2),
    "account_model_tui_e2e": (4, 0),
    "cursor_account_tui_e2e": (4, 3),
    "tui_mouse_scroll_recovery_e2e": (1, 0),
}
DEADLINE = "goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal"


def read(path):
    return json.loads(path.read_bytes())


def check_pair(pair):
    receipt = read(pair.parent / "pair.json")
    manifest_path = pair.parent / "cli-input.json"
    assert receipt["schema"] == "aster.k.cli-pair.v1"
    assert receipt["agent"] == "K" and receipt["target"] == "darwin-arm64"
    assert receipt["release_eligible"] is False
    assert receipt["input_manifest_sha256"] == sha(manifest_path)
    current = identity(pair / "aster")
    assert current["build_id"] == receipt["build_id"]
    assert current["client_sha256"] == receipt["aster"]["sha256"]
    assert current["acp_sha256"] == receipt["acp"]["sha256"]
    inputs, digest = source_identity()
    manifest = read(manifest_path)
    assert manifest["k_digest"] == digest and manifest["k_sources"] == inputs
    print("K inputs", len(inputs), digest)
    print("CLI pair", current["build_id"])
    return current


def check_results(directory, pair, current, anchor):
    def lines(name):
        return (directory / name).read_text(encoding="utf-8").splitlines()

    assert lines("switch.log") == [
        f"PASS {route} {turn}" for route in ("RKR", "KRK") for turn in range(3)
    ]
    direct = lines("btw.log")
    terminal = lines("btw-pty.log")
    assert any(line.startswith("PASS busy, threads, tool rejection, cancellation, unchanged log ") for line in direct)
    assert "PASS compact, switch, reload" in direct
    assert current["build_id"] in direct + terminal
    assert "PASS displayed side answer before main response" in terminal
    print("Switching 6/6, side questions 2 ACP groups and 1 PTY scenario")

    report = read(directory / "pty" / "report.json")
    assert report["schema"] == "aster.k.contract-comparison.v1"
    assert report["release_eligible"] is False and report["passed"] is True
    assert report["anchor_sha256"] == sha(anchor)
    arm = report["arms"]["B"]
    assert Path(arm["binary"]).samefile(pair / "aster-acp")
    assert Path(arm["client"]["path"]).samefile(pair / "aster")
    assert arm["client"]["matched"] and arm["client"]["build_id"] == current["build_id"]
    assert arm["client"]["sha256"] == current["client_sha256"]
    assert arm["sha256"] == current["acp_sha256"]
    assert set(arm["suites"]) == set(report["sources"]) == set(SUITES)
    for name, (passed, ignored) in SUITES.items():
        result = arm["suites"][name]
        harness = directory / "pty" / "B" / name
        assert result["accounted"] and result["ok"] and result["returncode"] == 0
        assert (result["passed"], result["failed"], result["ignored"]) == (passed, 0, ignored)
        assert result["log_sha256"] == sha(harness.with_suffix(".log"))
        assert result["harness_sha256"] == sha(harness)
        assert report["sources"][name] == suite_sources(name)
        print(name, "passed", passed, "ignored", ignored)

    assert arm["suites"]["shipped_tui_e2e"]["cases"][DEADLINE] == "ignored"
    goal = lines("goal.log")
    assert f"test {DEADLINE} ... ok" in goal
    assert any(line.startswith("test result: ok. 1 passed; 0 failed; 0 ignored;") for line in goal)
    print("Deadline 1/1, total 91 passed, 0 failed, 4 live tests not run")
    print("release_eligible: false")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("pair", type=Path)
    parser.add_argument("--results", type=Path)
    parser.add_argument("--anchor", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Python assertions must be enabled")
    if bool(args.results) != bool(args.anchor):
        parser.error("Supply both --results and --anchor for the final check")
    pair = args.pair.resolve(strict=True)
    current = check_pair(pair)
    if args.results:
        check_results(args.results, pair, current, args.anchor)


if __name__ == "__main__":
    main()
