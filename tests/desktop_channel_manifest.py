"""Hermetic contract tests for the desktop update channel manifest.

Drives scripts/desktop_release_manifest.py on temp fixtures: generation
digests the archive, regression is refused, and `check` pins the exact
schema the studio host updater parses.
"""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "scripts" / "desktop_release_manifest.py"
sys.path.insert(0, str(REPO / "apps/studio/scripts/tests"))
import studio_delivery_test as studio_fixture


class ManifestContractTests(unittest.TestCase):
    def run_script(self, *args):
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            capture_output=True,
            text=True,
            timeout=30,
        )

    def make_archive(self, directory, name="Aster-darwin-aarch64-v0.2.0.zip", version="0.2.0"):
        path = Path(directory) / name
        fixture = studio_fixture.StudioDeliveryTest()
        try:
            fixture.setUp()
            fixture.app = fixture.app.rename(fixture.root / "Aster.app")
            fixture.info.update(CFBundleIdentifier="dev.aster.studio.aster", CFBundleName="Aster",
                                CFBundleDisplayName="Aster", CFBundleShortVersionString=version)
            fixture.write_info()
            (fixture.renderer / "windows/main/index.html").write_text('<html data-tenant="aster" data-aster-product="Aster"></html>')
            studio_fixture.DELIVERY.seal(fixture.app, fixture.renderer, "aster", fixture.root / "tenant")
            studio_fixture.DELIVERY.archive(fixture.app, path)
        finally:
            fixture.doCleanups()
        return path

    def generate(
        self,
        directory,
        version="0.2.0",
        existing=None,
        force=False,
        notes=None,
        notes_en=None,
        notes_zh_cn=None,
    ):
        archive = self.make_archive(directory, name=f"Aster-darwin-aarch64-v{version}.zip", version=version)
        out = Path(directory) / "desktop-latest.json"
        args = [
            "generate",
            "--zip",
            str(archive),
            "--asset",
            archive.name,
            "--version",
            version,
            "--out",
            str(out),
        ]
        if existing:
            args += ["--existing", str(existing)]
        if force:
            args += ["--force"]
        if notes is not None:
            notes_path = Path(directory) / "notes.md"
            notes_path.write_text(notes)
            args += ["--notes", str(notes_path)]
        if notes_en is not None:
            notes_en_path = Path(directory) / "notes-en.md"
            notes_en_path.write_text(notes_en)
            args += ["--notes-en", str(notes_en_path)]
        if notes_zh_cn is not None:
            notes_zh_path = Path(directory) / "notes-zh-cn.md"
            notes_zh_path.write_text(notes_zh_cn)
            args += ["--notes-zh-cn", str(notes_zh_path)]
        result = self.run_script(*args)
        return result, out

    def test_generate_digests_the_archive_into_the_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            import hashlib

            archive = self.make_archive(directory)
            result, out = self.generate(directory)
            self.assertEqual(result.returncode, 0, result.stderr)
            manifest = json.loads(out.read_text())
            self.assertEqual(manifest["product"], "aster")
            self.assertEqual(manifest["channel"], "stable")
            self.assertEqual(manifest["version"], "0.2.0")
            entry = manifest["platforms"]["darwin-aarch64"]
            self.assertEqual(
                entry["sha256"], hashlib.sha256(archive.read_bytes()).hexdigest()
            )
            self.assertEqual(entry["size"], archive.stat().st_size)
            self.assertEqual(
                entry["url"],
                "https://github.com/aster-ai-lab/aster/releases/download/desktop-stable/"
                + archive.name,
            )
            self.assertTrue(manifest["published_at"].startswith("20"))
            self.assertEqual(manifest["history"], [{"version": "0.2.0", "notes": ""}])

    def test_generate_builds_and_checks_bilingual_release_notes(self):
        with tempfile.TemporaryDirectory() as directory:
            result, out = self.generate(
                directory,
                notes_en="## New Features\n- Added a setting",
                notes_zh_cn="## 新功能\n- 新增一项设置",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            expected = (
                "<!--LANG:en-->\n## New Features\n- Added a setting\n"
                "<!--LANG:zh-CN-->\n## 新功能\n- 新增一项设置\n<!--LANG:END-->"
            )
            manifest = json.loads(out.read_text())
            self.assertEqual(manifest["notes"], expected)
            self.assertEqual(manifest["history"], [{"version": "0.2.0", "notes": expected}])
            checked = self.run_script("check", "--manifest", str(out))
            self.assertEqual(checked.returncode, 0, checked.stderr)

    def test_bilingual_inputs_are_paired_nonempty_and_unmarked(self):
        with tempfile.TemporaryDirectory() as directory:
            missing, _ = self.generate(directory, notes_en="English only")
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("provided together", missing.stderr)

            conflict, _ = self.generate(
                directory, notes="legacy", notes_en="English", notes_zh_cn="中文"
            )
            self.assertNotEqual(conflict.returncode, 0)
            self.assertIn("cannot be combined", conflict.stderr)

            marked, _ = self.generate(
                directory,
                notes_en="<!--LANG:en-->\nEnglish",
                notes_zh_cn="中文",
            )
            self.assertNotEqual(marked.returncode, 0)
            self.assertIn("LANG markers", marked.stderr)

    def test_generate_accumulates_replaces_and_migrates_release_notes(self):
        with tempfile.TemporaryDirectory() as directory:
            _, first = self.generate(directory, version="0.2.0", notes="old notes")
            legacy = json.loads(first.read_text())
            result, second = self.generate(
                directory, version="0.3.0", existing=first, notes="new notes"
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                json.loads(second.read_text())["history"],
                [
                    {"version": "0.3.0", "notes": "new notes"},
                    {"version": "0.2.0", "notes": "old notes"},
                ],
            )

            replaced, replacement = self.generate(
                directory,
                version="0.3.0",
                existing=second,
                force=True,
                notes="replacement notes",
            )
            self.assertEqual(replaced.returncode, 0, replaced.stderr)
            self.assertEqual(
                json.loads(replacement.read_text())["history"],
                [
                    {"version": "0.3.0", "notes": "replacement notes"},
                    {"version": "0.2.0", "notes": "old notes"},
                ],
            )

            legacy.pop("history")
            first.write_text(json.dumps(legacy))
            migrated, migrated_out = self.generate(
                directory, version="0.3.0", existing=first, notes="new notes"
            )
            self.assertEqual(migrated.returncode, 0, migrated.stderr)
            self.assertEqual(
                json.loads(migrated_out.read_text())["history"],
                [
                    {"version": "0.3.0", "notes": "new notes"},
                    {"version": "0.2.0", "notes": "old notes"},
                ],
            )

    def test_generate_refuses_version_regressions(self):
        with tempfile.TemporaryDirectory() as directory:
            _, first = self.generate(directory, version="0.3.0")
            result, _ = self.generate(directory, version="0.2.0", existing=first)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("refusing", result.stderr)
            equal, _ = self.generate(directory, version="0.3.0", existing=first)
            self.assertIn("refusing", equal.stderr)
            forced, out = self.generate(directory, version="0.3.0", existing=first, force=True)
            self.assertEqual(forced.returncode, 0, forced.stderr)
            self.assertEqual(json.loads(out.read_text())["version"], "0.3.0")

    def test_check_accepts_a_generated_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            _, out = self.generate(directory)
            result = self.run_script("check", "--manifest", str(out))
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_non_zip_and_incomplete_archives_never_get_a_channel_manifest(self):
        import zipfile
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "Aster-darwin-aarch64-v0.2.0.zip"
            out = Path(directory) / "desktop-latest.json"
            for payload in (b"not a ZIP", None):
                if payload is not None:
                    archive.write_bytes(payload)
                else:
                    with zipfile.ZipFile(archive, "w") as package:
                        package.writestr("Aster.app/Contents/MacOS/Studio", b"host only")
                for force in ([], ["--force"]):
                    result = self.run_script("generate", "--zip", str(archive), "--asset", archive.name,
                                             "--version", "0.2.0", "--out", str(out), *force)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("invalid desktop archive", result.stderr)
                    self.assertFalse(out.exists())

    def test_asset_name_and_bundle_version_must_match_the_manifest_version(self):
        with tempfile.TemporaryDirectory() as directory:
            archive = self.make_archive(directory)
            out = Path(directory) / "desktop-latest.json"
            for asset, version in (("wrong.zip", "0.2.0"), ("Aster-darwin-aarch64-v0.3.0.zip", "0.3.0")):
                with self.subTest(asset=asset, version=version):
                    result = self.run_script("generate", "--zip", str(archive), "--asset", asset,
                                             "--version", version, "--out", str(out))
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(out.exists())

    def test_check_names_every_refusal(self):
        base = {
            "product": "aster",
            "channel": "stable",
            "version": "0.2.0",
            "published_at": "2026-10-22T00:00:00Z",
            "notes": "",
            "platforms": {
                "darwin-aarch64": {
                    "url": "https://github.com/aster-ai-lab/aster/releases/download/desktop-stable/a.zip",
                    "sha256": "ab" * 32,
                    "size": 4,
                }
            },
        }
        cases = {
            "wrong product": {"product": "toyou"},
            "wrong channel": {"channel": "beta"},
            "bad version": {"version": "0.2"},
            "negative version": {"version": "0.2.-1"},
            "signed version": {"version": "+0.2.0"},
            "unicode version": {"version": "０.2.0"},
            "missing published_at": {"published_at": ""},
            "incomplete language markers": {"notes": "<!--LANG:en-->\nEnglish only"},
            "history not an array": {"history": {}},
            "history duplicate": {
                "history": [
                    {"version": "0.2.0", "notes": ""},
                    {"version": "0.2.0", "notes": ""},
                ]
            },
            "history newer than manifest": {
                "history": [
                    {"version": "0.2.0", "notes": ""},
                    {"version": "0.3.0", "notes": ""},
                ]
            },
            "history missing current": {"history": [{"version": "0.1.0", "notes": ""}]},
            "history current notes mismatch": {"history": [{"version": "0.2.0", "notes": "different"}]},
            "history malformed entry": {"history": [{"version": "0.2.0"}]},
            "empty platforms": {"platforms": {}},
            "unsupported platform": {"platforms": {"darwin-unknown": base["platforms"]["darwin-aarch64"]}},
            "digest not hex": {
                "platforms": {"darwin-aarch64": {**base["platforms"]["darwin-aarch64"], "sha256": "zz" * 32}}
            },
            "digest uppercase": {
                "platforms": {"darwin-aarch64": {**base["platforms"]["darwin-aarch64"], "sha256": "AB" * 32}}
            },
            "url off channel": {
                "platforms": {"darwin-aarch64": {**base["platforms"]["darwin-aarch64"], "url": "https://example.test/a.zip"}}
            },
            "size zero": {
                "platforms": {"darwin-aarch64": {**base["platforms"]["darwin-aarch64"], "size": 0}}
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            for name, override in cases.items():
                manifest = {**base, **override}
                path = Path(directory) / "m.json"
                path.write_text(json.dumps(manifest))
                result = self.run_script("check", "--manifest", str(path))
                self.assertNotEqual(result.returncode, 0, name)
                self.assertTrue(result.stderr.strip(), name)


class DesktopPublishTests(unittest.TestCase):
    def publish(self, case="ready"):
        lines = (REPO / ".github/workflows/release-aster-desktop.yml").read_text().splitlines()
        scripts = []
        for label in ("Regenerate the channel manifest with regression refusal",
                      "Publish the versioned desktop installer and stable channel"):
            start = lines.index("      - name: " + label)
            start = lines.index("        run: |", start) + 1
            end = start
            while end < len(lines) and (not lines[end].strip() or lines[end].startswith("          ")):
                end += 1
            scripts.append(textwrap.dedent("\n".join(lines[start:end])))
        with tempfile.TemporaryDirectory(prefix="desktop-publish-") as directory:
            root = Path(directory)
            dist, commands = root / "dist", root / "commands"
            dist.mkdir()
            commands.mkdir()
            (root / "scripts").symlink_to(REPO / "scripts", target_is_directory=True)
            archive = ManifestContractTests().make_archive(dist)
            if case == "incomplete archive":
                archive.write_bytes(b"not a desktop bundle")
            installer = dist / "Aster-0.2.0-macos-arm64.dmg"
            installer.write_bytes(b"fixture disk image")
            sidecar = installer.with_suffix(".dmg.sha256")
            checksum_name = installer if case == "absolute installer checksum path" else installer.name
            sidecar.write_text(f"{hashlib.sha256(installer.read_bytes()).hexdigest()}  {checksum_name}\n")
            if case == "installer checksum mismatch":
                installer.write_bytes(b"different disk image")

            current = root / "existing.json"
            current.write_text(json.dumps({"product":"aster", "channel":"stable", "version":"0.1.0",
                "published_at":"2026-10-20T00:00:00Z", "notes":"previous notes", "platforms":{"darwin-aarch64":{
                    "url":"https://github.com/aster-ai-lab/aster/releases/download/desktop-stable/previous.zip",
                    "sha256":"ab"*32, "size":4}}}))
            cli = root / "compatibility.json"
            cli.write_text(json.dumps({
                "version": "0.5.0", "tag": "aster-cli-v0.5.0",
                "assets": {key: {"name": f"aster-cli-v0.5.0-{key}.{suffix}", "sha256": "a" * 64}
                           for key, suffix in (("macos", "tar.gz"), ("linux", "tar.gz"), ("windows", "zip"))},
            }))
            if case == "invalid compatibility manifest":
                cli.write_text("{}")

            def digest(path):
                return "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()

            state = {"latest": "v0.1.1", "versioned": {"latest.json": digest(cli)}, "stable": {}}
            if case in ("resume", "different published installer"):
                state["latest"] = "v0.2.0"
                state["versioned"].update({path.name: digest(path) for path in (archive, installer, sidecar)})
                state["stable"][archive.name] = digest(archive)
            if case == "different published installer":
                state["versioned"][installer.name] = "sha256:" + "0" * 64
            if case == "newer latest":
                state["latest"] = "v0.2.10"
            if case == "different stable archive":
                state["stable"][archive.name] = "sha256:" + "0" * 64
            state_path = root / "state.json"
            state_path.write_text(json.dumps(state))

            git = commands / "git"
            git.write_text(r'''#!/bin/sh
set -eu
test "$*" = "ls-remote --refs origin refs/tags/v0.2.0"
case "$TEST_CASE" in
  resume|"wrong tag source"|"different published installer")
    printf '%s\trefs/tags/v0.2.0\n' "$GITHUB_SHA" ;;
esac
''')
            git.chmod(0o755)
            gh = commands / "gh"
            gh.write_text(r'''#!/usr/bin/env python3
import hashlib
import json
import os
from pathlib import Path
import shutil
import sys

args = sys.argv[1:]
case = os.environ["TEST_CASE"]
path = Path(os.environ["TEST_STATE"])
state = json.loads(path.read_text())

def digest(file):
    return "sha256:" + hashlib.sha256(file.read_bytes()).hexdigest()

def assets(entries):
    return [{"name": name, "digest": sha} for name, sha in entries.items()]

if args[0] == "api":
    endpoint = args[1]
    if endpoint.endswith("/commits/v0.2.0"):
        print("0" * 40 if case == "wrong tag source" else os.environ["GITHUB_SHA"])
    elif endpoint.endswith("/releases/latest"):
        print(json.dumps({"tag_name": state["latest"], "assets": assets(state["versioned"])}))
    else:
        assert endpoint.endswith("/releases/tags/desktop-stable"), args
        print(json.dumps({"assets": assets(state["stable"])}))
    sys.exit(0)

operation, tag = args[1:3]
if operation == "download":
    destination = args[args.index("--output") + 1]
    if tag == "desktop-stable":
        if case == "unreadable stable manifest":
            sys.exit(47)
        shutil.copyfile(os.environ["TEST_CURRENT"], destination)
    else:
        assert tag == state["latest"], args
        shutil.copyfile(os.environ["TEST_CLI"], destination)
    sys.exit(0)

with open(os.environ["TEST_RECEIPT"], "a") as receipt:
    receipt.write(json.dumps(args) + "\n")
if operation == "create":
    assert tag == "v0.2.0", args
    assert args[args.index("--target") + 1] == os.environ["GITHUB_SHA"], args
    assert "--latest" in args, args
    state["latest"] = tag
    state["versioned"] = {file.name: digest(file) for file in map(Path, args[3:7])}
else:
    assert operation == "upload" and tag == "desktop-stable", args
    file = Path(args[3])
    assert ("--clobber" in args) == (file.name == "desktop-latest.json"), args
    state["stable"][file.name] = "sha256:" + "0" * 64 if case == "different uploaded archive" else digest(file)
path.write_text(json.dumps(state))
''')
            gh.chmod(0o755)
            receipt = root / "publish.args"
            env = dict(os.environ, PATH=str(commands)+os.pathsep+os.environ["PATH"],
                GH_REPO="fixture/aster", GH_TOKEN="synthetic", DESKTOP_VERSION="0.2.0", GITHUB_SHA="a" * 40,
                DESKTOP_NOTES_EN="New fixture release", DESKTOP_NOTES_ZH_CN="测试发布",
                TEST_CURRENT=str(current), TEST_CLI=str(cli), TEST_CASE=case,
                TEST_STATE=str(state_path), TEST_RECEIPT=str(receipt))
            result = subprocess.run(["bash", "-c", "\n".join(scripts)], cwd=root, env=env,
                                    capture_output=True, text=True, timeout=30)
            mutations = [json.loads(line) for line in receipt.read_text().splitlines()] if receipt.exists() else []
            return result, mutations, (dist / "desktop-latest.json").exists()

    def test_verified_installer_is_released_before_the_stable_manifest(self):
        result, mutations, manifest = self.publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(manifest)
        create, archive, channel = mutations
        self.assertEqual(create[:7], ["release", "create", "v0.2.0",
                                      "dist/Aster-0.2.0-macos-arm64.dmg",
                                      "dist/Aster-0.2.0-macos-arm64.dmg.sha256",
                                      "dist/Aster-darwin-aarch64-v0.2.0.zip", "dist/latest.json"])
        self.assertEqual(archive, ["release", "upload", "desktop-stable", "dist/Aster-darwin-aarch64-v0.2.0.zip"])
        self.assertEqual(channel, ["release", "upload", "desktop-stable", "dist/desktop-latest.json", "--clobber"])

    def test_unreadable_published_manifest_stops_before_publication(self):
        result, mutations, manifest = self.publish("unreadable stable manifest")
        self.assertEqual(result.returncode, 47, result.stderr)
        self.assertEqual(mutations, [])
        self.assertFalse(manifest)

    def test_incomplete_archive_stops_before_manifest_and_publication(self):
        result, mutations, manifest = self.publish("incomplete archive")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid desktop archive", result.stderr)
        self.assertEqual(mutations, [])
        self.assertFalse(manifest)

    def test_bad_assets_and_release_identity_stop_before_any_upload(self):
        failures = {
            "installer checksum mismatch": "installer does not match",
            "absolute installer checksum path": "installer does not match",
            "newer latest": "refusing to move repository Latest",
            "wrong tag source": "belongs to",
            "different stable archive": "already contains different bytes",
            "different published installer": "asset differs",
        }
        for case, reason in failures.items():
            with self.subTest(case=case):
                result, mutations, _ = self.publish(case)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(reason, result.stderr)
                self.assertEqual(mutations, [])

    def test_invalid_legacy_compatibility_manifest_prevents_latest_promotion(self):
        result, mutations, _ = self.publish("invalid compatibility manifest")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(mutations, [])

    def test_retry_reuses_identical_published_binaries(self):
        result, mutations, _ = self.publish("resume")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(mutations, [["release", "upload", "desktop-stable", "dist/desktop-latest.json", "--clobber"]])

    def test_stable_manifest_waits_for_the_correct_uploaded_zip(self):
        result, mutations, _ = self.publish("different uploaded archive")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(mutations), 2, mutations)
        self.assertEqual(mutations[-1], ["release", "upload", "desktop-stable", "dist/Aster-darwin-aarch64-v0.2.0.zip"])


if __name__ == "__main__":
    unittest.main()
