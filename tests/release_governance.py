"""Exercise release namespace, channel and signing contracts offline."""
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
VERSION = "0.1.4"
SOURCE_SHA = "a" * 40


def workflow_script(name, step):
    folder = "tests/fixtures/legacy-studio" if name == "release-aster-desktop.yml" else ".github/workflows"
    lines = (ROOT / folder / name).read_text().splitlines()
    start = lines.index(f"      - name: {step}")
    start = lines.index("        run: |", start) + 1
    end = start
    while end < len(lines) and (not lines[end].strip() or lines[end].startswith("          ")):
        end += 1
    return textwrap.dedent("\n".join(lines[start:end]))


def manifest(version=VERSION, kylin=None, extra=None):
    assets = {}
    for platform, extension in (
        ("macos", "tar.gz"),
        ("linux", "tar.gz"),
        ("linux-arm64", "tar.gz"),
        ("linux-musl", "tar.gz"),
        ("linux-musl-arm64", "tar.gz"),
        ("windows", "zip"),
    ):
        name = f"aster-cli-v{version}-{platform}.{extension}"
        assets[platform] = {
            "name": name,
            "sha256": hashlib.sha256(name.encode()).hexdigest(),
        }
    if kylin is not None:
        name = f"aster-cli-v{version}-kylin-x86_64.tar.gz"
        assets["kylin-x86_64"] = {"name": name, "sha256": kylin}
    if extra:
        assets.update(extra)
    return {"version": version, "tag": f"aster-cli-v{version}", "assets": assets}


class CliChannelPublication(unittest.TestCase):
    def publish(self, *, draft=False, prerelease=False, stable_exists=True,
                latest_tag="v0.1.4", manifest_body=None):
        script = workflow_script(
            "release-aster-cli-channel.yml", "Publish a verified CLI channel"
        )
        with tempfile.TemporaryDirectory(prefix="aster-channel-") as directory:
            root = Path(directory)
            commands = root / "commands"
            commands.mkdir()
            source_manifest = root / "source-manifest.json"
            source_manifest.write_text(json.dumps(manifest_body or manifest()))
            log = root / "mutations.log"
            gh = commands / "gh"
            gh.write_text('''#!/bin/sh
set -eu
case "$1:$2" in
  release:view)
    if [ "$3" = aster-cli-stable ]; then
      test "$TEST_STABLE_EXISTS" = 1
      exit
    fi
    case "${5:-}" in
      isDraft) printf '%s\\n' "$TEST_DRAFT" ;;
      isPrerelease) printf '%s\\n' "$TEST_PRERELEASE" ;;
      *) exit 92 ;;
    esac ;;
  release:download)
    output=""
    previous=""
    for argument in "$@"; do
      if [ "$previous" = --output ]; then output="$argument"; fi
      previous="$argument"
    done
    test -n "$output"
    cp "$TEST_MANIFEST" "$output" ;;
  api:repos/fixture/aster/releases/latest) printf '%s\\n' "$TEST_LATEST_TAG" ;;
  api:repos/fixture/aster/commits/aster-cli-v0.1.4) printf '%s\\n' "$TEST_SOURCE_SHA" ;;
  release:create|release:upload) printf '%s\\n' "$*" >> "$TEST_LOG" ;;
  *) exit 91 ;;
esac
''')
            gh.chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": str(commands) + os.pathsep + env["PATH"],
                "GH_REPO": "fixture/aster",
                "GH_TOKEN": "test",
                "VERSION": VERSION,
                "TEST_DRAFT": str(draft).lower(),
                "TEST_PRERELEASE": str(prerelease).lower(),
                "TEST_STABLE_EXISTS": "1" if stable_exists else "0",
                "TEST_LATEST_TAG": latest_tag,
                "TEST_MANIFEST": str(source_manifest),
                "TEST_SOURCE_SHA": SOURCE_SHA,
                "TEST_LOG": str(log),
            })
            result = subprocess.run(
                ["bash", "-c", script], cwd=root, env=env,
                text=True, capture_output=True, timeout=10,
            )
            mutations = log.read_text().splitlines() if log.exists() else []
            return result, mutations

    def test_published_version_updates_stable_and_legacy_latest(self):
        result, mutations = self.publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(mutations), 2)
        self.assertIn("release upload aster-cli-stable latest.json --clobber", mutations[0])
        self.assertIn("release upload v0.1.4 latest.json --clobber", mutations[1])

    def test_missing_stable_is_created_without_taking_latest(self):
        result, mutations = self.publish(stable_exists=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("release create aster-cli-stable latest.json", mutations[0])
        self.assertIn(f"--target {SOURCE_SHA}", mutations[0])
        self.assertIn("--latest=false", mutations[0])

    def test_draft_and_prerelease_never_mutate_a_channel(self):
        for flags in ({"draft": True}, {"prerelease": True}):
            with self.subTest(**flags):
                result, mutations = self.publish(**flags)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(mutations, [])

    def test_mismatched_manifest_never_mutates_a_channel(self):
        body = manifest()
        body["tag"] = "aster-cli-v9.9.9"
        result, mutations = self.publish(manifest_body=body)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("identity mismatch", result.stderr)
        self.assertEqual(mutations, [])

    def test_optional_kylin_channel_key_is_accepted_when_byte_identical(self):
        linux_sha = hashlib.sha256(f"aster-cli-v{VERSION}-linux.tar.gz".encode()).hexdigest()
        result, mutations = self.publish(manifest_body=manifest(kylin=linux_sha))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(mutations), 2)

    def test_kylin_channel_key_must_match_the_linux_digest(self):
        result, mutations = self.publish(manifest_body=manifest(kylin="f" * 64))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("byte-identical", result.stderr)
        self.assertEqual(mutations, [])

    def test_unknown_channel_key_is_refused(self):
        body = manifest(extra={"plan9": {"name": "aster-cli-v0.1.4-plan9.tar.gz", "sha256": "a" * 64}})
        result, mutations = self.publish(manifest_body=body)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("platform set mismatch", result.stderr)
        self.assertEqual(mutations, [])

    def test_static_musl_pair_is_required_in_a_new_channel_manifest(self):
        for missing in ("linux-musl", "linux-musl-arm64"):
            with self.subTest(missing=missing):
                body = manifest()
                del body["assets"][missing]
                result, mutations = self.publish(manifest_body=body)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("platform set mismatch", result.stderr)
                self.assertEqual(mutations, [])

    def test_malformed_kylin_channel_name_is_refused(self):
        linux_sha = hashlib.sha256(f"aster-cli-v{VERSION}-linux.tar.gz".encode()).hexdigest()
        body = manifest(kylin=linux_sha)
        body["assets"]["kylin-x86_64"]["name"] = f"aster-cli-v{VERSION}-linux.tar.gz"
        result, mutations = self.publish(manifest_body=body)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("channel manifest asset mismatch: kylin-x86_64", result.stderr)
        self.assertEqual(mutations, [])

    def test_non_desktop_latest_is_refused_before_channel_mutation(self):
        for tag in ("aster-acp-v9.1.7", "aster-cli-v0.1.4", "aster-cli-stable"):
            with self.subTest(tag=tag):
                result, mutations = self.publish(latest_tag=tag)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("repository Latest is not an Aster desktop release", result.stderr)
                self.assertEqual(mutations, [])


class ReleaseContracts(unittest.TestCase):
    def test_default_cli_discovery_pins_the_stable_channel(self):
        stable = "releases/download/aster-cli-stable/latest.json"
        legacy = "releases/latest/download/latest.json"
        for name in ("scripts/install.sh", "scripts/install.ps1"):
            text = (ROOT / name).read_text()
            self.assertIn(stable, text)
            self.assertNotIn(legacy, text)
        updater = (ROOT / "apps/aster/src/cli_pair_update.rs").read_text()
        self.assertIn('{OFFICIAL_RELEASES}/download/aster-cli-stable/{MANIFEST_NAME}', updater)
        self.assertNotIn('{OFFICIAL_RELEASES}/latest/download/{MANIFEST_NAME}', updater)

    def test_code_release_uses_its_namespace_and_never_takes_latest(self):
        workflow = (ROOT / ".github/workflows/release-code.yml").read_text()
        self.assertIn('      - "aster-acp-v[0-9]+.[0-9]+.[0-9]+"', workflow)
        self.assertNotIn('      - "aster-v[0-9]+.[0-9]+.[0-9]+"', workflow)
        self.assertNotIn('      - "v[0-9]+.[0-9]+.[0-9]+"', workflow)
        self.assertIn("gh release create", workflow)
        self.assertIn("--latest=false", workflow)
        self.assertIn('version="${GITHUB_REF_NAME#aster-acp-v}"', workflow)
        self.assertIn('test "$version" = "$acp_version"', workflow)
        self.assertIn('test "$version" = "$core_version"', workflow)
        self.assertIn('startsWith(github.ref_name, \'aster-acp-v\')', workflow)
        self.assertIn('--title "aster-acp v${version}"', workflow)

    def test_desktop_rolling_channel_never_takes_latest(self):
        workflow = (ROOT / "tests/fixtures/legacy-studio/release-aster-desktop.yml").read_text()
        self.assertNotIn("gh release create desktop-stable", workflow)
        self.assertNotIn("gh release edit desktop-stable", workflow)
        self.assertIn('gh release upload desktop-stable "dist/$asset"', workflow)

    def test_desktop_release_refuses_missing_notarization_credentials(self):
        workflow = (ROOT / "tests/fixtures/legacy-studio/release-aster-desktop.yml").read_text()
        self.assertIn("ASTERSIGN_IDENTITY: ${{ secrets.ASTERSIGN_IDENTITY }}", workflow)
        self.assertIn("ASTER_NOTARY_PROFILE: ${{ secrets.ASTER_NOTARY_PROFILE }}", workflow)
        preflight = workflow_script(
            "release-aster-desktop.yml", "Require signing and notarization credentials"
        )
        self.assertIn("SIGN_IDENTITY", preflight)
        self.assertIn("NOTARY_PROFILE", preflight)
        self.assertIn("Refusing to publish an unsigned", preflight)
        self.assertIn("exit 1", preflight)

    def test_desktop_release_provisions_a_verified_runner_keychain(self):
        script = workflow_script(
            "release-aster-desktop.yml", "Require signing and notarization credentials"
        )
        for case in ("missing-key", "wrong-signer", "rejected-notary-key", "ready"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                security = root / "security"
                security.write_text('''#!/bin/sh
set -eu
case "$1" in
  import) test "$(cat "$2")" = certificate-fixture ;;
  find-identity)
    if [ "$TEST_SIGNING_CASE" = wrong-signer ]; then
      printf '  1) abc "Developer ID Application: Other"\\n'
    else
      printf '  1) abc "%s"\\n' "$ASTERSIGN_IDENTITY"
    fi ;;
esac
''')
                security.chmod(0o755)
                xcrun = root / "xcrun"
                xcrun.write_text('''#!/bin/sh
set -eu
test "$1" = notarytool
test "$2" = store-credentials
test "$3" = "$ASTER_NOTARY_PROFILE"
test "$4" = --keychain
test "$5" = "$RUNNER_TEMP/aster-release.keychain-db"
test "$6" = --key
test "$(cat "$7")" = notary-key-fixture
test "$8" = --key-id
test "$9" = "$ASTER_NOTARY_KEY_ID"
test "${10}" = --issuer
test "${11}" = "$ASTER_NOTARY_ISSUER_ID"
printf 'registration attempted\\n' > "$RUNNER_TEMP/notary-call"
test "$TEST_SIGNING_CASE" != rejected-notary-key
''')
                xcrun.chmod(0o755)
                environment_file = root / "github-env"
                env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                           RUNNER_TEMP=str(root), GITHUB_ENV=str(environment_file),
                           ASTERSIGN_IDENTITY="Developer ID Application: Aster fixture",
                           ASTER_NOTARY_PROFILE="aster-fixture",
                           ASTER_SIGNING_P12_BASE64=base64.b64encode(b"certificate-fixture").decode(),
                           ASTER_SIGNING_P12_PASSWORD="fixture-password",
                           ASTER_NOTARY_KEY_BASE64=base64.b64encode(b"notary-key-fixture").decode(),
                           ASTER_NOTARY_KEY_ID="fixture-id", ASTER_NOTARY_ISSUER_ID="fixture-issuer",
                           TEST_SIGNING_CASE=case)
                if case == "missing-key":
                    del env["ASTER_NOTARY_KEY_BASE64"]
                result = subprocess.run(["bash", "-c", script], cwd=root, env=env,
                                        text=True, capture_output=True, timeout=10)
                self.assertEqual(list(root.glob("aster-signing-inputs.*")), [])
                self.assertEqual((root / "notary-call").exists(), case in ("rejected-notary-key", "ready"))
                if case == "ready":
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(environment_file.read_text(),
                                     f"ASTER_NOTARY_KEYCHAIN={root / 'aster-release.keychain-db'}\n")
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(environment_file.exists())
                    if case == "missing-key":
                        self.assertIn("Missing secret: ASTER_NOTARY_KEY_BASE64", result.stderr)
                    elif case == "wrong-signer":
                        self.assertIn("no valid configured Developer ID Application identity", result.stderr)

    def test_desktop_installer_artifact_requires_its_exact_checksum(self):
        script = workflow_script(
            "release-aster-desktop.yml", "Build the notarized macOS installer"
        )
        dmg_name = "Aster-0.2.5-macos-arm64.dmg"
        payload = b"test installer bytes"
        digest = hashlib.sha256(payload).hexdigest()
        for sidecar in (f"{digest}  {dmg_name}\n", f"{digest}  other.dmg\n",
                        f"{'0' * 64}  {dmg_name}\n"):
            with self.subTest(sidecar=sidecar), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                studio = root / "apps/studio"
                studio.mkdir(parents=True)
                runner = root / "runner with spaces"
                runner.mkdir()
                app = root / "built bundle" / "Aster.app"
                app.mkdir(parents=True)
                environment_file = runner / "github-env"
                fixture = root / "fixture"
                fixture.mkdir()
                (fixture / dmg_name).write_bytes(payload)
                (fixture / (dmg_name + ".sha256")).write_text(sidecar, encoding="ascii")
                pnpm = root / "pnpm"
                pnpm.write_text('''#!/bin/sh
set -eu
test "$#" = 2
test "$1" = package:dmg
test "$2" = "$ASTER_PACKAGED_APP"
test -d "$2"
mkdir -p "$ASTER_DMG_OUT"
cp "$TEST_INSTALLER_FIXTURE"/* "$ASTER_DMG_OUT/"
''')
                pnpm.chmod(0o755)
                env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                           RUNNER_TEMP=str(runner), GITHUB_ENV=str(environment_file),
                           DESKTOP_VERSION="0.2.5", ASTER_PACKAGED_APP=str(app),
                           TEST_INSTALLER_FIXTURE=str(fixture))
                result = subprocess.run(["bash", "-c", script], cwd=root, env=env,
                                        text=True, capture_output=True, timeout=10)
                if sidecar == f"{digest}  {dmg_name}\n":
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(environment_file.read_text(),
                                     f"ASTER_INSTALLER={runner / 'aster-desktop-installer' / dmg_name}\n")
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("installer does not match its named SHA-256", result.stderr)
                    self.assertFalse(environment_file.exists())

    def test_governance_documents_namespaces_retention_and_forbidden_latest_tag(self):
        text = (ROOT / "docs/release-governance.md").read_text()
        self.assertIn("| Core／ACP | `aster-acp-vX.Y.Z` |", text)
        self.assertIn("| Aster CLI | `aster-cli-vX.Y.Z` |", text)
        self.assertIn("| Aster 桌面版 | `vX.Y.Z` |", text)
        self.assertIn("## 保留与清理", text)
        self.assertIn("当前版与上一版", text)
        self.assertIn("禁止创建名为 `latest` 的 Git tag 或 Release", text)
        self.assertIn("`a3s-code-v*`", text)
        self.assertIn("`aster-v*`", text)
        self.assertIn("迁移完成后删除旧 Release 与旧 tag", text)
        self.assertIn("## 分支卫生", text)
        self.assertIn("默认分支只有 `main`", text)
        self.assertIn("已完成发布的 `release/*` 分支", text)
        self.assertIn("PR 合并后自动删除头部分支", text)

    def test_governance_documents_the_named_kylin_channel(self):
        text = (ROOT / "docs/release-governance.md").read_text()
        self.assertIn("`kylin-x86_64`", text)
        self.assertIn("字节级复制", text)
        self.assertIn("回退 `linux`", text)
        self.assertIn("不要为具名通道改动更新器的平台映射", text)

    def test_governance_documents_the_static_musl_pair(self):
        text = (ROOT / "docs/release-governance.md").read_text()
        self.assertIn("`linux-musl`", text)
        self.assertIn("`linux-musl-arm64`", text)
        self.assertIn("`tests/cli_musl.py`", text)
        self.assertIn("优先选择 musl 归档", text)

    def test_ci_and_cli_preflight_run_release_governance(self):
        for name in (".github/workflows/ci.yml", ".github/workflows/release-aster-cli.yml"):
            self.assertIn("python3 tests/release_governance.py", (ROOT / name).read_text())


if __name__ == "__main__":
    unittest.main()
