import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

try:
    from .release_governance import workflow_script
except ImportError:  # executed directly as `python3 tests/code_release_workflow.py`
    from release_governance import workflow_script


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
WORKFLOW = WORKFLOWS / "release-code.yml"
QUALIFY = WORKFLOWS / "qualify-code.yml"
CI = WORKFLOWS / "ci.yml"


class CodeReleaseWorkflowTest(unittest.TestCase):
    def test_core_acp_release_does_not_build_test_or_package_product_apps(self):
        text = WORKFLOW.read_text()
        self.assertIn('cargo build --locked --release --target "${{ matrix.target }}" -p aster-acp --bin aster-acp', text)
        self.assertNotIn("cargo test", text)
        self.assertNotIn("cargo fmt", text)
        # Require a package-name boundary: a bare `-p aster` substring also
        # matches `-p aster-acp` and would refuse the ACP-only release build.
        self.assertNotRegex(text, r"cargo build --locked --release -p aster(?!-acp)\b")
        self.assertNotIn("package-aster", text)
        self.assertNotIn("release-aster-desktop", text)
        self.assertNotIn("release-aster-cli", text)

    def test_only_k_standalone_archives_are_uploaded(self):
        text = WORKFLOW.read_text()
        self.assertIn("CARGO_TARGET_DIR: target/rust-reference", text)
        self.assertIn('python3 scripts/kact/release_acp.py "${{ matrix.platform }}" --output target/k-acp-release', text)
        self.assertIn('path: target/k-acp-release/aster-acp-v*', text)
        self.assertNotIn('path: aster-acp-v*', text)
        self.assertNotIn("Compress-Archive", text)
        self.assertNotIn("tar -czf", text)
        self.assertIn('tests/acp_musl.py --machine "${{ matrix.machine }}" target/k-acp-release/aster-acp', text)
        self.assertIn('echo "$zig_home" >> "$GITHUB_PATH"', text)
        qualify = QUALIFY.read_text()
        for script in ("unit.py", "formal.py", "candidate.py smoke"):
            self.assertIn("scripts/kact/" + script, qualify)

    def test_tag_publish_waits_for_qualification_and_all_cached_code_lanes(self):
        text = WORKFLOW.read_text()
        self.assertIn('tags:\n      - "aster-acp-v[0-9]+.[0-9]+.[0-9]+"', text)
        self.assertNotIn('tags:\n      - "aster-v[0-9]+.[0-9]+.[0-9]+"', text)
        self.assertIn("needs: qualified", text)
        self.assertIn("needs: build", text)
        self.assertIn("actions/workflows/qualify-code.yml/runs?head_sha=${RELEASE_SHA}&event=push&status=completed", text)
        self.assertIn(".head_branch !=", text)
        self.assertIn("if: github.ref_type == 'tag'", text)
        for platform in ["macos", "linux", "linux-musl", "linux-musl-arm64", "windows"]:
            self.assertIn(f"platform: {platform}", text)
        self.assertIn("os: ubuntu-24.04-arm", text)
        self.assertIn("Install pinned Zig musl toolchain", text)
        self.assertIn("Verify static musl ACP and native startup", text)
        self.assertIn('python3 tests/acp_musl.py --machine "${{ matrix.machine }}"', text)
        self.assertIn("shared-key: code-release-${{ matrix.platform }}", text)
        self.assertEqual(text.count("uses: Swatinem/rust-cache@"), 1)
        self.assertIn("expected 5 ACP release archives", text)
        self.assertIn("--verify-tag", text)
        self.assertIn('--notes-file "$notes"', text)
        self.assertIn('notes="crates/code/manual/RELEASE_${version}.md"', text)
        self.assertIn("--latest=false", text)
        self.assertNotIn("RELEASE_9.1.6.md", text)
        self.assertEqual(text.count("CARGO_HOME=D:\\c"), 1)

    def test_premerge_qualification_retains_coverage_and_ignores_release_tags(self):
        for workflow in [CI, QUALIFY]:
            self.assertIn('push:\n    branches: ["**"]\n  pull_request:', workflow.read_text())
        text = QUALIFY.read_text()
        self.assertIn("name: Test ACP unit and wire contracts", text)
        self.assertIn("cargo test --locked -p aster-acp --lib -- --test-threads=1", text)
        self.assertIn("cargo test --locked -p aster-acp --test acp_conformance_stdio", text)
        self.assertIn("Core/ACP portable tests (windows-latest)", text)
        self.assertIn("agent::tests::unsupported_prompt_content_fails_closed_before_a_turn", text)
        self.assertEqual(text.count("uses: Swatinem/rust-cache@"), 2)
        windows = text.split("\n  test-windows:\n", 1)[1]
        self.assertIn("runs-on: windows-latest", windows)
        self.assertIn("cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp", windows)
        self.assertIn('Join-Path $pair "aster.exe"', windows)
        self.assertIn('Join-Path $pair "aster-acp.exe"', windows)
        self.assertIn("$cliBuild -cne $acpBuild", windows)
        self.assertIn("cargo test --locked -p aster-acp --test tui_913_hermetic native_pty_lifecycle -- --test-threads=1", windows)

    def test_static_acp_is_built_and_exercised_before_release(self):
        for workflow in [WORKFLOW, CI]:
            text = workflow.read_text()
            self.assertIn("link-self-contained=no", text)
            self.assertIn("tests/acp_musl.py", text)
            self.assertIn("zig c++ -target", text)
        text = CI.read_text()
        self.assertIn("name: Static ACP (x86_64 musl)", text)
        self.assertIn("name: Test musl ACP wire conformance", text)
        self.assertIn("cargo test --locked --release --target x86_64-unknown-linux-musl -p aster-acp --test acp_conformance_stdio", text)


class QualificationGate(unittest.TestCase):
    def qualify(self, workflow, *, count=1, expected_sha=None, release_tag=None):
        script = workflow_script(workflow, "Require successful branch qualification for the tagged commit")
        qualifier = "qualify-aster-cli.yml" if workflow == "release-aster-cli.yml" else "qualify-code.yml"
        source = "a" * 40
        with tempfile.TemporaryDirectory(prefix="aster-qualifier-") as directory:
            root = Path(directory)
            commands = root / "commands"
            commands.mkdir()
            repo = root / "repo"
            repo.mkdir()
            if workflow == "release-aster-cli.yml":
                package = repo / "apps" / "aster"
                package.mkdir(parents=True)
                (package / "Cargo.toml").write_text('[package]\nname = "aster"\nversion = "0.1.6"\n')
            gh = commands / "gh"
            gh.write_text('''#!/bin/sh
set -eu
test "$1" = api
test "$2" = "$EXPECTED_URL"
printf '%s\\n' "$QUALIFIED_COUNT"
''')
            gh.chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": str(commands) + os.pathsep + env["PATH"],
                "GH_REPO": "fixture/aster", "GH_TOKEN": "test",
                "RELEASE_SHA": source,
                "RELEASE_TAG": release_tag or ("aster-cli-v0.1.6" if workflow == "release-aster-cli.yml" else "fixture-tag"),
                "QUALIFIED_COUNT": str(count),
                # Keep the gate hermetic: one attempt, no multi-minute poll loop.
                "ASTER_QUALIFY_WAIT_SECONDS": "0",
                "ASTER_QUALIFY_POLL_SECONDS": "0",
                "EXPECTED_URL": f"repos/fixture/aster/actions/workflows/{qualifier}/runs?head_sha={expected_sha or source}&event=push&status=completed&per_page=100",
            })
            return subprocess.run(["bash", "-c", script], cwd=repo, env=env, text=True, capture_output=True, timeout=10)

    def test_both_release_gates_require_a_successful_run_for_the_exact_source(self):
        for workflow in ["release-aster-cli.yml", "release-code.yml"]:
            with self.subTest(workflow=workflow):
                result = self.qualify(workflow)
                self.assertEqual(result.returncode, 0, result.stderr)
                result = self.qualify(workflow, count=0)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("no successful pre-merge", result.stderr)
                self.assertNotEqual(self.qualify(workflow, expected_sha="b" * 40).returncode, 0)

    def test_cli_tag_must_match_the_source_version_before_building(self):
        result = self.qualify("release-aster-cli.yml", release_tag="aster-cli-v0.1.7")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match CLI 0.1.6", result.stderr)


class CodePublication(unittest.TestCase):
    def publish(self, *, tag="aster-acp-v9.1.6", core="9.1.6", notes=True, wrong_asset=False):
        script = workflow_script("release-code.yml", "Publish versioned release")
        with tempfile.TemporaryDirectory(prefix="aster-release-") as directory:
            root = Path(directory)
            commands, dist = root / "commands", root / "dist"
            commands.mkdir()
            dist.mkdir()
            for package, version in [("core", core), ("acp", "9.1.6")]:
                manifest = root / "crates/code" / package / "Cargo.toml"
                manifest.parent.mkdir(parents=True)
                manifest.write_text(f'[package]\nversion = "{version}"\n')
            note = root / "crates/code/manual/RELEASE_9.1.6.md"
            note.parent.mkdir()
            if notes:
                note.write_text("Qualified source notes.\n")
            for platform, suffix in [
                ("macos", "tar.gz"),
                ("linux", "tar.gz"),
                ("linux-musl", "tar.gz"),
                ("linux-musl-arm64", "tar.gz"),
                ("windows", "zip"),
            ]:
                name = f"aster-acp-v9.1.6-{platform}.{suffix}"
                if wrong_asset and platform == "windows":
                    name = "retired-product.zip"
                (dist / name).write_bytes(b"opaque archive fixture")
            receipt = root / "create.args"
            gh = commands / "gh"
            gh.write_text('''#!/bin/sh
case "$1:$2" in
  release:create) printf '%s\\n' "$@" > "$CREATE_ARGS" ;;
  release:view) : ;;
  *) exit 91 ;;
esac
''')
            gh.chmod(0o755)
            (commands / "python3").symlink_to(sys.executable)
            checksum = commands / "sha256sum"
            checksum.write_text(f'#!{sys.executable}\nimport hashlib,pathlib,sys\nfor name in sys.argv[1:]:\n print(hashlib.sha256(pathlib.Path(name).read_bytes()).hexdigest()+"  "+name)\n')
            checksum.chmod(0o755)
            env = os.environ.copy()
            env.update({"PATH": str(commands) + os.pathsep + env["PATH"],
                        "GH_TOKEN": "test", "GITHUB_REF_NAME": tag, "CREATE_ARGS": str(receipt)})
            result = subprocess.run(["bash", "-c", script], cwd=root, env=env, text=True, capture_output=True, timeout=10)
            return result, receipt.read_text().splitlines() if receipt.exists() else None

    def test_source_versions_and_release_notes_bind_the_core_publication(self):
        result, args = self.publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--latest=false", args)
        self.assertIn("--verify-tag", args)
        self.assertEqual(args[args.index("--notes-file") + 1], "crates/code/manual/RELEASE_9.1.6.md")
        self.assertIn("aster-acp-v9.1.6", args)
        self.assertIn("aster-acp v9.1.6", args)
        for options in [
            {"tag": "v9.1.6"},
            {"tag": "aster-v9.1.6"},
            {"core": "9.1.5"},
            {"notes": False},
            {"wrong_asset": True},
        ]:
            with self.subTest(options=options):
                result, args = self.publish(**options)
                self.assertNotEqual(result.returncode, 0)
                self.assertIsNone(args)


if __name__ == "__main__":
    unittest.main()
