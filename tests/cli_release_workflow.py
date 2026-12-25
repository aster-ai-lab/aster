"""Execute draft assembly with local artifacts and a fake GitHub CLI."""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import textwrap
import unittest

try:
    from .cli_pair_delivery import cli_archive, write_pair_fixture
    from .release_governance import workflow_script
except ImportError:
    from cli_pair_delivery import cli_archive, write_pair_fixture
    from release_governance import workflow_script

from pair_runtime import ENGINE

ROOT = Path(__file__).resolve().parents[1]
SOURCE_SHA = "a" * 40
NAMES = [f"aster-cli-v0.1.6-{os}.{extension}" for os, extension in
         [("macos", "tar.gz"), ("linux", "tar.gz"), ("linux-arm64", "tar.gz"),
          ("linux-musl", "tar.gz"), ("linux-musl-arm64", "tar.gz"), ("windows", "zip")]]
MUSL_NAMES = {name for name in NAMES if "-linux-musl" in name}
CANONICAL_PLATFORMS = {"macos", "linux", "linux-arm64", "windows"}
CURRENT_PLATFORMS = CANONICAL_PLATFORMS | {"linux-musl", "linux-musl-arm64"}
EXPECTED_MACOS_MEMBERS = {
    "aster",
    "aster-acp",
    "BUILD_ID",
    "SHA256SUMS",
    "embedding/potion-code-16M-v2.safetensors",
    "embedding/potion-code-16M-v2.tokenizer.json",
    "embedding/potion-code-16M-v2.config.json",
}


class ReleaseAssembly(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Reuse immutable archives across fault injections. Each case still runs
        # the real download inspector on every platform before release creation.
        fixtures = tempfile.TemporaryDirectory(prefix="aster 发布 ")
        cls.addClassCleanup(fixtures.cleanup)
        cls.archives = Path(fixtures.name)
        bins = cls.archives / "bin"
        bins.mkdir()
        cls.hashes = {}
        for name, target in zip(NAMES, ("darwin-arm64", "linux-x64", "linux-arm64", "linux-x64-musl",
                                        "linux-arm64-musl", "win32-x64")):
            stamp, hashes = write_pair_fixture(bins, target)
            path = cls.archives / name
            cli_archive.write(path, target, bins, stamp, hashes)
            cls.hashes[name] = hashlib.sha256(path.read_bytes()).hexdigest()
        stamp, hashes = write_pair_fixture(bins, "win32-x64", notices=False)
        cli_archive.write(cls.archives / "legacy.zip", "win32-x64", bins, stamp, hashes)

    def assemble(self, missing=False, extra=False, existing_draft=False, draft=True, draft_sha=SOURCE_SHA,
                 artifact_run_id="123", branch_qualification=1,
                 version="0.1.6", source_clean=True,
                 checkout_sha=None, source_status_exit=0, core_version=ENGINE, acp_version=ENGINE,
                 macos_members=None, kylin=False, kylin_mismatch=False,
                 musl=True, partial_musl=False, legacy_windows=False):
        lines = (ROOT / ".github/workflows/release-aster-cli.yml").read_text().splitlines()
        start = lines.index("      - name: Assemble draft aster-cli")
        start = lines.index("        run: |", start) + 1
        end = start
        while end < len(lines) and (not lines[end].strip() or lines[end].startswith("          ")):
            end += 1
        script = textwrap.dedent("\n".join(lines[start:end]))
        self.assertTrue(script)
        with tempfile.TemporaryDirectory(prefix="aster-release-") as directory:
            root = Path(directory)
            dist, commands = root / "dist", root / "commands"
            dist.mkdir()
            commands.mkdir()
            scripts = root / "scripts"
            scripts.mkdir()
            (scripts / "kact").symlink_to(ROOT / "scripts/kact", target_is_directory=True)
            (scripts / "publish-aster-cli.sh").write_text(
                (ROOT / "scripts/publish-aster-cli.sh").read_text())
            for package, package_version in (("apps/aster", version), ("crates/code/acp", acp_version),
                                             ("crates/code/core", core_version)):
                path = root / package
                path.mkdir(parents=True)
                (path / "Cargo.toml").write_text(f'[package]\nversion = "{package_version}"\n')
                (path / "manifest.json").write_text(json.dumps({"version": package_version}))
            names = [name.replace("0.1.6", version) for name in NAMES]
            for fixture, name in zip(NAMES, names):
                if name in {n.replace("0.1.6", version) for n in MUSL_NAMES}:
                    if not musl or (partial_musl and name.endswith("-linux-musl.tar.gz")):
                        continue
                path = dist / name
                if name.endswith("-macos.tar.gz") and macos_members is not None:
                    with tarfile.open(path, "w:gz") as package:
                        for member in sorted(macos_members):
                            body = f"fixture {member}".encode()
                            entry = tarfile.TarInfo(member)
                            entry.size = len(body)
                            entry.mode = 0o755
                            package.addfile(entry, io.BytesIO(body))
                else:
                    source = "legacy.zip" if legacy_windows and name.endswith(".zip") else fixture
                    os.link(self.archives / source, path)
            if kylin or kylin_mismatch:
                alias = dist / f"aster-cli-v{version}-kylin-x86_64.tar.gz"
                linux = dist / f"aster-cli-v{version}-linux.tar.gz"
                alias.write_bytes(linux.read_bytes() if kylin else b"a forked x86_64 build")
            if missing:
                (dist / names[-1]).unlink()
            if extra:
                (dist / "aster-cli-v0.1.6-kylin.tar.gz").write_bytes(b"retired fixture")
            gh = commands / "gh"
            gh.write_text('''#!/bin/sh
case "$1:$2" in
  api:repos/fixture/aster/actions/runs/123) printf '%s\\n' "$TEST_SOURCE_SHA" ;;
  api:repos/fixture/aster/actions/workflows/qualify-aster-cli.yml/runs*)
    test "$2" = "repos/fixture/aster/actions/workflows/qualify-aster-cli.yml/runs?head_sha=$TEST_QUALIFIED_SHA&event=push&status=completed&per_page=100" || exit 92
    printf '%s\\n' "$TEST_BRANCH_QUALIFICATION" ;;
  release:view)
    if [ "$TEST_EXISTING_DRAFT" = 1 ]; then
      case "${5:-}" in
        isDraft) printf '%s\\n' "$TEST_IS_DRAFT" ;;
        targetCommitish) printf '%s\\n' "$TEST_DRAFT_SHA" ;;
      esac
    else test -f "$TEST_CREATE_ARGS"; fi ;;
  release:create|release:upload) printf '%s\\n' "$@" > "$TEST_CREATE_ARGS" ;;
  *) exit 91 ;;
esac
''')
            gh.chmod(0o755)
            git = commands / "git"
            git.write_text('''#!/bin/sh
case "$1" in
  rev-parse) printf '%s\\n' "$TEST_CHECKOUT_SHA" ;;
  status)
    test "$TEST_SOURCE_STATUS_EXIT" = 0 || exit "$TEST_SOURCE_STATUS_EXIT"
    test "$TEST_SOURCE_CLEAN" = 1 || printf ' M apps/aster/src/main.rs\\n' ;;
  *) exit 93 ;;
esac
''')
            git.chmod(0o755)
            cargo = commands / "cargo"
            cargo.write_text('''#!/bin/sh
test "$1" = read-manifest && test "$2" = --manifest-path || exit 94
cat "${3%Cargo.toml}manifest.json"
''')
            cargo.chmod(0o755)
            # Keep checksum generation hermetic on the macOS publisher and local test hosts.
            sha = commands / "shasum"
            sha.write_text('''#!/usr/bin/env python3
import hashlib, pathlib, sys
name = sys.argv[-1]
print(hashlib.sha256(pathlib.Path(name).read_bytes()).hexdigest() + " *" + name)
''')
            sha.chmod(0o755)
            receipt = root / "create.args"
            env = {"PATH": str(commands) + os.pathsep + os.environ["PATH"],
                   "HOME": directory, "GH_REPO": "fixture/aster", "GH_TOKEN": "test",
                   "ARTIFACT_RUN_ID": artifact_run_id, "BUILD_SHA": "b" * 40,
                   "TEST_SOURCE_SHA": SOURCE_SHA, "TEST_CREATE_ARGS": str(receipt),
                   "TEST_QUALIFIED_SHA": SOURCE_SHA if artifact_run_id else "b" * 40,
                   "TEST_EXISTING_DRAFT": "1" if existing_draft else "0",
                   "TEST_IS_DRAFT": "true" if draft else "false", "TEST_DRAFT_SHA": draft_sha,
                   "TEST_BRANCH_QUALIFICATION": str(branch_qualification),
                   "TEST_CHECKOUT_SHA": checkout_sha or (SOURCE_SHA if artifact_run_id else "b" * 40),
                   "TEST_SOURCE_CLEAN": "1" if source_clean else "0",
                   "TEST_SOURCE_STATUS_EXIT": str(source_status_exit)}
            result = subprocess.run(["bash", "-c", script], cwd=root, env=env, text=True, capture_output=True, timeout=10)
            manifest = json.loads((dist / "latest.json").read_text()) if (dist / "latest.json").exists() else None
            args = receipt.read_text().splitlines() if receipt.exists() else None
            return result, manifest, args

    def test_new_source_version_controls_every_published_asset_and_manifest(self):
        result, manifest, args = self.assemble(version="0.2.3")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(manifest["version"], "0.2.3")
        self.assertEqual(manifest["tag"], "aster-cli-v0.2.3")
        for entry in manifest["assets"].values():
            self.assertIn("aster-cli-v0.2.3-", entry["name"])
            self.assertIn("dist/" + entry["name"], args)

    def test_dirty_or_different_checkout_never_creates_or_uploads_a_release(self):
        for flags in ({"source_clean": False}, {"checkout_sha": "c" * 40}):
            with self.subTest(**flags):
                result, manifest, args = self.assemble(**flags)
                self.assertNotEqual(result.returncode, 0)
                self.assertIsNone(manifest)
                self.assertIsNone(args)

    def test_failed_source_status_check_never_creates_or_uploads_a_release(self):
        result, manifest, args = self.assemble(source_status_exit=37)
        self.assertEqual(result.returncode, 37, result.stderr)
        self.assertIsNone(manifest)
        self.assertIsNone(args)

    def test_invalid_cli_or_mismatched_core_versions_refuse_publication(self):
        for flags in ({"version": "0.1.6-beta"}, {"core_version": "0.0.0"}):
            with self.subTest(**flags):
                result, manifest, args = self.assemble(**flags)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("invalid CLI version or mismatched Core/ACP versions", result.stderr)
                self.assertIsNone(manifest)
                self.assertIsNone(args)

    def test_stale_reference_version_refuses_publication(self):
        result, manifest, args = self.assemble(core_version="0.0.0", acp_version="0.0.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("mismatched K and reference ACP versions", result.stderr)
        self.assertIsNone(manifest)
        self.assertIsNone(args)

    def test_current_platforms_form_a_draft_bound_to_the_artifact_source(self):
        result, manifest, args = self.assemble()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(manifest["version"], "0.1.6")
        self.assertEqual(manifest["tag"], "aster-cli-v0.1.6")
        self.assertEqual(set(manifest["assets"]), CURRENT_PLATFORMS)
        self.assertEqual(args[args.index("--target") + 1], SOURCE_SHA)
        self.assertIn("--draft", args)
        for entry in manifest["assets"].values():
            name = entry["name"]
            self.assertIn(name, NAMES)
            self.assertIn("dist/" + name, args)
            self.assertEqual(len(entry["sha256"]), 64)
            self.assertTrue(all(c in "0123456789abcdef" for c in entry["sha256"]))
            self.assertEqual(entry["sha256"], self.hashes[name])

    def test_reused_foreign_archive_without_k_notices_never_reaches_draft(self):
        result, manifest, args = self.assemble(legacy_windows=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing third-party notice", result.stderr)
        self.assertIsNone(manifest)
        self.assertIsNone(args)

    def test_missing_or_retired_archives_refuse_before_release_creation(self):
        for missing, extra, message in (
            (True, False, "expected 4 to 7 release archives"),
            (False, True, "unexpected release archive"),
        ):
            with self.subTest(missing=missing, extra=extra):
                result, manifest, args = self.assemble(missing=missing, extra=extra, musl=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertIsNone(manifest)
                self.assertIsNone(args)

    def test_static_musl_pair_is_published_when_present(self):
        result, manifest, args = self.assemble()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(set(manifest["assets"]), CURRENT_PLATFORMS)
        for platform in ("linux-musl", "linux-musl-arm64"):
            name = f"aster-cli-v0.1.6-{platform}.tar.gz"
            self.assertEqual(manifest["assets"][platform]["name"], name)
            self.assertEqual(
                manifest["assets"][platform]["sha256"],
                self.hashes[name],
            )
            self.assertIn("dist/" + name, args)

    def test_legacy_four_archive_run_keeps_its_manifest_shape(self):
        result, manifest, args = self.assemble(musl=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(set(manifest["assets"]), CANONICAL_PLATFORMS)
        for entry in manifest["assets"].values():
            self.assertIn("dist/" + entry["name"], args)

    def test_current_release_requires_both_musl_archives(self):
        result, manifest, args = self.assemble(version="0.4.1", musl=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("static musl pair needs both", result.stderr)
        self.assertIsNone(manifest)
        self.assertIsNone(args)

    def test_partial_musl_pair_is_refused(self):
        result, manifest, args = self.assemble(partial_musl=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("static musl pair needs both", result.stderr)
        self.assertIsNone(manifest)
        self.assertIsNone(args)

    def test_optional_kylin_alias_publishes_the_same_digest_as_linux(self):
        result, manifest, args = self.assemble(kylin=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            set(manifest["assets"]),
            CURRENT_PLATFORMS | {"kylin-x86_64"},
        )
        alias = manifest["assets"]["kylin-x86_64"]
        self.assertEqual(alias["name"], "aster-cli-v0.1.6-kylin-x86_64.tar.gz")
        self.assertEqual(alias["sha256"], manifest["assets"]["linux"]["sha256"])
        self.assertIn("dist/aster-cli-v0.1.6-kylin-x86_64.tar.gz", args)

    def test_kylin_alias_must_be_byte_identical_to_linux(self):
        result, manifest, args = self.assemble(kylin_mismatch=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("byte-identical", result.stderr)
        self.assertIsNone(manifest)
        self.assertIsNone(args)

    def test_kylin_alias_is_derived_not_rebuilt_in_the_release_workflow(self):
        text = (ROOT / ".github/workflows/release-aster-cli.yml").read_text()
        self.assertIn("Derive the Kylin x86_64 named archive", text)
        self.assertIn('cp -f "$CLI_ASSET_NAME" "${GITHUB_REF_NAME}-kylin-x86_64.tar.gz"', text)
        self.assertIn("name: aster-cli-kylin-x86_64", text)
        self.assertIn("! -name 'aster-cli-v*-kylin-x86_64.tar.gz'", text)

    def test_normal_build_qualifies_and_binds_the_draft_to_its_own_source(self):
        result, manifest, args = self.assemble(artifact_run_id="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(args[args.index("--target") + 1], "b" * 40)
        self.assertEqual(set(manifest["assets"]), CURRENT_PLATFORMS)

    def test_matching_existing_draft_reuses_its_source_without_a_tag_lookup(self):
        result, manifest, args = self.assemble(existing_draft=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(args[:2], ["release", "upload"])
        self.assertIn("--clobber", args)
        self.assertEqual(set(manifest["assets"]), CURRENT_PLATFORMS)

    def test_published_or_different_source_release_refuses_upload(self):
        for draft, source in [(False, SOURCE_SHA), (True, "b" * 40)]:
            with self.subTest(draft=draft, source=source):
                result, _, args = self.assemble(existing_draft=True, draft=draft, draft_sha=source)
                self.assertNotEqual(result.returncode, 0)
                self.assertIsNone(args)

    def test_unexpected_macos_archive_members_block_create_and_upload(self):
        for members in (
            EXPECTED_MACOS_MEMBERS | {"sandbox/aster-oci"},
            EXPECTED_MACOS_MEMBERS - {"BUILD_ID"},
            {"aster", "aster-acp"},
        ):
            with self.subTest(members=sorted(members)):
                result, manifest, args = self.assemble(macos_members=members)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertIn("unexpected archive members", result.stderr)
                self.assertIsNone(manifest)
                self.assertIsNone(args)

    def test_normal_and_reused_artifacts_require_branch_qualification_for_their_own_source(self):
        for artifact_run_id in ("", "123"):
            for existing_draft in (False, True):
                with self.subTest(artifact_run_id=artifact_run_id, existing_draft=existing_draft):
                    result, manifest, args = self.assemble(existing_draft=existing_draft,
                        artifact_run_id=artifact_run_id, branch_qualification=0)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("no successful branch qualification", result.stderr)
                    self.assertIsNone(manifest)
                    self.assertIsNone(args)

    def test_windows_build_uses_a_short_cargo_home(self):
        workflow = (ROOT / ".github/workflows/release-aster-cli.yml").read_text()
        self.assertIn(
            "      - name: Shorten Windows Cargo home\n        if: runner.os == 'Windows'",
            workflow,
        )
        self.assertIn("CARGO_HOME=D:\\c", workflow)


class ReleaseWorkflowContract(unittest.TestCase):
    def test_macos_cache_recovery_uses_the_immutable_cli_tag_on_main(self):
        script = workflow_script("release-aster-cli.yml", "Resolve macOS cache source")
        for event, workflow, tagged_sha, main_ancestor in (
            ("push", "release-aster-cli.yml", SOURCE_SHA, SOURCE_SHA),
            ("workflow_dispatch", "release-aster-cli.yml", SOURCE_SHA, SOURCE_SHA),
            ("push", "release-code.yml", SOURCE_SHA, SOURCE_SHA),
            ("push", "release-aster-cli.yml", "c" * 40, SOURCE_SHA),
            ("push", "release-aster-cli.yml", SOURCE_SHA, "c" * 40),
        ):
            with self.subTest(event=event, workflow=workflow, tagged_sha=tagged_sha, main_ancestor=main_ancestor):
                with tempfile.TemporaryDirectory() as directory:
                    root = Path(directory)
                    github_output = root / "github-output"
                    gh = root / "gh"
                    gh.write_text("""#!/bin/sh
set -eu
test "$1" = api
case "$2" in
  repos/fixture/aster/actions/runs/123)
    printf '%s\t%s\t%s\t%s\n' "$EVENT" ".github/workflows/$WORKFLOW" aster-cli-v0.4.1 "$SOURCE" ;;
  repos/fixture/aster/commits/aster-cli-v0.4.1) printf '%s\n' "$TAGGED_SHA" ;;
  "repos/fixture/aster/compare/$SOURCE...$GITHUB_SHA") printf '%s\n' "$MAIN_ANCESTOR" ;;
  *) exit 2 ;;
esac
""")
                    gh.chmod(0o755)
                    result = subprocess.run(
                        ["bash", "-c", script],
                        env={
                            **os.environ,
                            "PATH": str(root) + os.pathsep + os.environ["PATH"],
                            "GH_REPO": "fixture/aster",
                            "ARTIFACT_RUN_ID": "123",
                            "GITHUB_OUTPUT": str(github_output),
                            "GITHUB_SHA": "b" * 40,
                            "EVENT": event,
                            "WORKFLOW": workflow,
                            "SOURCE": SOURCE_SHA,
                            "TAGGED_SHA": tagged_sha,
                            "MAIN_ANCESTOR": main_ancestor,
                        },
                        text=True, capture_output=True, timeout=10,
                    )
                    accepted = (
                        event == "push" and workflow == "release-aster-cli.yml"
                        and tagged_sha == main_ancestor == SOURCE_SHA
                    )
                    if accepted:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(github_output.read_text(), f"sha={SOURCE_SHA}\n")
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertFalse(github_output.exists())

    def test_tag_builds_require_premerge_qualification_without_repeating_it(self):
        text = (ROOT / ".github/workflows/release-aster-cli.yml").read_text()
        self.assertIn('tags:\n      - "aster-cli-v[0-9]+.[0-9]+.[0-9]+"', text)
        self.assertIn("name: Verify pre-merge qualification", text)
        self.assertIn("actions/workflows/qualify-aster-cli.yml/runs?head_sha=${RELEASE_SHA}&event=push&status=completed", text)
        self.assertIn(".head_branch !=", text)
        # Platform builds start from preflight so they overlap qualify polling.
        self.assertEqual(text.count("needs: preflight"), 5)
        self.assertIn("needs: [preflight, qualified, build, build-macos, build-linux, build-linux-musl]", text)
        self.assertIn("name: macos-bins", text)
        self.assertNotIn("name: macos-sandbox", text)
        self.assertIn("ASTER_QUALIFY_WAIT_SECONDS", text)
        self.assertIn("python3 tests/release_governance.py", text)
        self.assertNotIn("cargo fmt", text)
        self.assertNotIn("cargo test", text)
        self.assertIn("bash scripts/publish-aster-cli.sh", text)
        self.assertIn("--profile \"$CLI_PROFILE\"", text)
        self.assertIn("CLI_PROFILE: release-dist", text)
        publisher = (ROOT / "scripts/publish-aster-cli.sh").read_text()
        self.assertNotIn("cli_sandbox_smoke", publisher)
        self.assertIn("embedding/potion-code-16M-v2.safetensors", publisher)
        self.assertIn("verified archive members for", publisher)
        self.assertIn("unexpected archive members", publisher)
        publish_job = text.split("\n  publish:\n", 1)[1]
        self.assertIn("runs-on: ${{ inputs.qualified_runner }}", publish_job)
        self.assertIn("inputs.qualified_runner != ''", publish_job)
        self.assertIn("needs.preflight.result == 'success'", publish_job)
        self.assertIn("needs.build-macos.result == 'success'", publish_job)

    def test_all_cli_platform_lanes_have_product_specific_caches(self):
        text = (ROOT / ".github/workflows/release-aster-cli.yml").read_text()
        self.assertEqual(text.count("uses: Swatinem/rust-cache@"), 4)
        self.assertIn("shared-key: aster-cli-release-dist-windows", text)
        self.assertIn("shared-key: aster-cli-release-dist-macos-bins", text)
        self.assertNotIn("shared-key: aster-cli-release-dist-macos-sandbox", text)
        self.assertIn("cache_key: aster-cli-release-dist-linux", text)
        self.assertIn("cache_key: aster-cli-release-dist-linux-arm64", text)
        self.assertIn("cache_key: aster-cli-release-dist-linux-musl", text)
        self.assertIn("cache_key: aster-cli-release-dist-linux-musl-arm64", text)
        self.assertEqual(text.count("shared-key: ${{ matrix.cache_key }}"), 2)
        self.assertIn("  build-linux-musl:\n", text)
        self.assertIn("python3 tests/cli_musl.py --machine \"$CLI_MACHINE\"", text)
        self.assertIn("CLI_ASSET_NAME: ${{ github.ref_name }}-windows.zip", text)
        self.assertIn("CLI_ASSET_NAME: ${{ github.ref_name }}-macos.tar.gz", text)
        self.assertIn("CLI_ASSET_NAME: ${{ github.ref_name }}-${{ matrix.platform }}.tar.gz", text)
        self.assertIn('package-aster-cli.sh "$CLI_PLATFORM" "$bin_dir" "$CLI_ASSET_NAME"', text)
        self.assertIn('run-id: ${{ inputs.artifact_run_id != \'\' && inputs.artifact_run_id || github.run_id }}', text)

    def test_premerge_cli_workflow_runs_tests_and_delivery_contracts(self):
        text = (ROOT / ".github/workflows/qualify-aster-cli.yml").read_text()
        self.assertIn('push:\n    branches: ["**"]\n', text)
        self.assertIn("pull_request:", text)
        self.assertIn("paths:", text)
        push, pull = text.split("  pull_request:", 1)
        for trigger in (push, pull.split("permissions:", 1)[0]):
            for tree in ("k", "crates/code", "crates/rust-reference"):
                self.assertIn(f'      - "{tree}/**"', trigger)
        self.assertIn("python3 scripts/kact/cli_pair.py --profile dev", text)
        self.assertIn('python3 scripts/kact/contracts.py --arm B "$ASTER_ACP_BIN"', text)
        self.assertIn("Aster CLI tests (ubuntu-latest)", text)
        self.assertIn("runs-on: ubuntu-latest", text)
        self.assertNotIn("runs-on: macos-latest", text)
        self.assertNotIn("matrix:", text)
        self.assertIn("cargo build --locked -p aster -p aster-acp", text)
        self.assertIn(
            "run: cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp\n"
            "      - name: Test the CLI and ACP pair through a PTY",
            text,
        )
        self.assertIn("cargo test --locked -p aster --bin aster -- --test-threads=4", text)
        self.assertIn("python3 tests/cli_pair_delivery.py", text)
        self.assertIn("python3 tests/aster_cli_linux.py", text)
        self.assertIn("python3 tests/cli_musl.py", text)
        self.assertIn("python3 tests/cli_release_workflow.py", text)
        self.assertIn("shared-key: aster-cli-qualify-ubuntu-latest", text)
        self.assertNotIn("CARGO_BUILD_JOBS", text)

    def test_premerge_pty_suites_require_a_matching_staged_pair(self):
        script = workflow_script("qualify-aster-cli.yml", "Test the CLI and ACP pair through a PTY")
        build_id = "aster-cli-pair-v1:test:aarch64-unknown-linux-musl"
        with tempfile.TemporaryDirectory(prefix="aster-pty-") as directory:
            root = Path(directory)
            commands = root / "commands"
            runner_temp = root / "runner temp"
            target = root / "target directory"
            binaries = target / "debug"
            commands.mkdir()
            runner_temp.mkdir()
            binaries.mkdir(parents=True)
            cargo = commands / "cargo"
            cargo.write_text(r'''#!/bin/sh
set -eu
test "$("$ASTER_TUI_BIN" --build-id)" = "$("$ASTER_ACP_BIN" --build-id)"
printf '%s\n' "$ASTER_TUI_BIN" "$ASTER_ACP_BIN" "$*"
''')
            cargo.chmod(0o755)
            env = os.environ | {
                "PATH": str(commands) + os.pathsep + os.environ["PATH"],
                "RUNNER_TEMP": str(runner_temp),
                "CARGO_TARGET_DIR": str(target),
            }
            for cli, acp, accepted in [
                (build_id, build_id, True),
                (build_id, "aster-cli-pair-v1:other:aarch64-unknown-linux-musl", False),
                ("", "", False),
            ]:
                with self.subTest(cli=cli, acp=acp):
                    for name, identity in (("aster", cli), ("aster-acp", acp)):
                        binary = binaries / name
                        binary.write_text(f"#!/bin/sh\nprintf '%s\\n' '{identity}'\n")
                        binary.chmod(0o755)
                    result = subprocess.run(
                        ["bash", "-c", script], cwd=root, env=env,
                        text=True, capture_output=True, timeout=10,
                    )
                    if accepted:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        identity_log, tui, companion, cargo_args = result.stdout.splitlines()
                        self.assertEqual(identity_log, f"PTY test pair {build_id}")
                        pair_dir = Path(tui).parent
                        self.assertEqual(pair_dir.parent, runner_temp)
                        self.assertEqual(Path(tui), pair_dir / "aster")
                        self.assertEqual(Path(companion), pair_dir / "aster-acp")
                        self.assertEqual(
                            cargo_args,
                            "test --locked -p aster-acp --test shipped_tui_e2e "
                            "--test tui_913_hermetic -- --test-threads=2",
                        )
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("needs a matching CLI and ACP build ID", result.stderr)
                        self.assertEqual(result.stdout, "")
                    self.assertEqual(list(runner_temp.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
