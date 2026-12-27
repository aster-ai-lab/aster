"""Exercise native exec, project selection, and verified offline tool layouts."""
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import unittest

import replay
from toolchain import EXE


def write(path, data, executable=False):
    path.parent.mkdir(exist_ok=True, parents=True)
    path.write_text(data, encoding="utf-8")
    if executable:
        path.chmod(0o755)
    return path


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


class ToolHome(unittest.TestCase):
    def setUp(self):
        if not os.environ.get("ASTER_K_PAIR"):
            self.skipTest("requires the K CLI")
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="aster 环境 "))).resolve()
        self.env = replay.test_environment(self.home, 0)
        self.app = self.home / ".aster"
        self.store = self.app / "tools"
        self.project = self.home / "project"
        self.cwd = self.project / "sub"
        self.cwd.mkdir(parents=True)
        self.file = self.project / ".aster/env.acl"
        self.lock = self.project / ".aster/env.lock.acl"

    def cli(self, *args, status=0, cwd=None):
        result = subprocess.run([self.binary, *args], cwd=cwd or self.cwd, env=self.env, timeout=30,
                                capture_output=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, status, (args, result.stdout, result.stderr))
        return result.stdout if status == 0 else result.stderr

    def declare(self, request, name="uv", file=None):
        return write(file or self.file, 'env { tools { tool "' + name + '" { version = ' +
                     json.dumps(request, ensure_ascii=False) + ' } } }\n')

    def install(self, version, name="uv", spec="github:astral-sh/uv"):
        tool = self.store / "installs" / name / version / name
        write(tool, "#!/bin/sh\nprintf '%s\\n' '" + version + "'\n", True)
        receipt = self.store / "receipts" / name
        write(receipt / (version + ".json"),
              json.dumps(dict(schema="aster.use.tool-acquire.receipt.v1", name=name, spec=spec,
                              version=version, executable=name, sha256=digest(tool), installedAtMs=100)))
        write(receipt / (version + ".files.json"),
              json.dumps(dict(schema="aster.use.tool-acquire.files.v1", files={name: digest(tool)})))
        return tool

    def cache(self, versions, spec="github:astral-sh/uv", **aliases):
        cache = self.store / "cache/versions" / (hashlib.sha256(spec.encode()).hexdigest() + ".json")
        listing = dict(aliases=aliases, versions=[dict(version=v, prerelease="-" in v) for v in versions])
        return write(cache, json.dumps(dict(schema="aster.use.tool-acquire.versions.v1",
                                            spec=spec, listing=listing)))


class Exec(ToolHome):
    def test_child_argv_and_exit_status(self):
        values = ["", "--help", "--", "space \\\"中\\", "-t", "--locked", ""]
        script = "import json,sys;print(json.dumps(sys.argv[1:]))"
        actual = self.cli("exec", "--", sys.executable, "-c", script, *values)
        self.assertEqual(json.loads(actual), values)
        self.cli("exec", sys.executable, "-c", "raise SystemExit(37)", status=37)
        self.assertIn(b"entity not found", self.cli("exec", "aster-test-absent-tool", status=1))

    @unittest.skipUnless(os.name == "posix", "native byte arguments")
    def test_posix_non_unicode_argument_and_relative_program(self):
        write(self.cwd / "check args", '#!/bin/sh\nprintf "%s" "$1"\n', True)
        self.assertEqual(self.cli("exec", "./check args", b"x\xffy"), b"x\xffy")
        self.assertEqual(self.cli("exec", "--", "/bin/cat"), b"")

    def test_shell_quoting_layers_and_path_override(self):
        write(self.app / "env.acl", 'env { vars { var "APP_A" { value = "outer" } } }')
        special = "it's \\a $(printf wrong)\n中"
        write(self.file, 'env { vars { var "APP_A" { value = ' + json.dumps(special, ensure_ascii=False)
              + ' } var "PATH" { value = "ignored" } } }')
        self.env["PATH"] = os.pathsep.join(map(str, [self.store / "shims", self.store / "installs/x/2",
                                                     self.store / "shims-old", self.home]))
        sh = self.cli("activate", "bash").decode()
        self.assertIn("export APP_A='it'\"'\"'s ", sh)
        self.assertNotIn("ignored", sh)
        self.assertIn(str(self.store / "shims-old"), sh)
        self.assertNotIn(str(self.store / "installs/x"), sh)
        self.assertNotIn(str(self.store / "shims") + os.pathsep, sh)
        self.assertIn("set -gx APP_A 'it\\'s \\\\a ", self.cli("activate", "fish").decode())
        self.assertIn("$env:APP_A = 'it''s ", self.cli("activate", "pwsh").decode())
        self.assertIn(b"unsupported activation shell", self.cli("activate", "csh", status=1))
        if os.name == "posix":
            actual = subprocess.check_output(["/bin/sh", "-c", sh + 'printf %s "$APP_A"'], env=self.env)
            self.assertEqual(actual.decode(), special)
        script = "import json,os;print(json.dumps([os.environ['APP_A'],os.environ['PATH']]))"
        self.assertEqual(json.loads(self.cli("exec", sys.executable, "-c", script)),
                         [special, os.pathsep.join(map(str, [self.store / "shims-old", self.home]))])

    def test_refusals_before_launch(self):
        script = "open('unwanted','w').close()"
        for flags, code in [(("--locked",), 1), (("-t", "uv", "--locked"), 2),
                            (("-t", "fake-tool"), 1), (("-t", "uv@"), 1),
                            (("-t", "uv@path:missing"), 1), (("--offline", "-t", "uv@1"), 1)]:
            with self.subTest(flags=flags):
                self.cli("exec", *flags, sys.executable, "-c", script, status=code)
        self.assertFalse((self.cwd / "unwanted").exists())


@unittest.skipUnless(os.name == "posix", "disposable POSIX tool programs")
class ExecTools(ToolHome):
    def test_relative_roots_override_and_tracking(self):
        first = self.project / "my node/bin"
        second = self.home / "other/bin"
        for folder, value in [(first, "local"), (second, "other")]:
            write(folder / "node", "#!/bin/sh\nprintf '%s' " + value, True)
        self.declare("path:other", "node", self.app / "env.acl")
        self.assertEqual(self.cli("exec", "--offline", "node"), b"other")
        self.declare("path:my node", "node")
        self.assertEqual(self.cli("exec", "--no-install", "node"), b"local")
        self.assertEqual(self.cli("exec", "-t", "node@path:~/other", "node"), b"other")
        self.assertEqual(self.cli("exec", "-t", "node@path:../my node", "node"), b"local")
        self.env["PATH"] = str(second)
        self.assertEqual(self.cli("exec", "-t", "node@system", "node"), b"other")
        record = json.loads((self.store / "env-sources-v1.json").read_text())
        self.assertEqual(record["schema"], "aster.use.env-sources.unix.v1")
        self.assertEqual([bytes(row) for row in record["paths"]],
                         sorted([os.fsencode(self.app / "env.acl"), os.fsencode(self.file)]))

    def test_pins_choose_installed_versions_and_preserve_the_project(self):
        versions = ["1.2", "1.2.9", "1.21.1", "2.0.0", "3.0.0-rc.2"]
        for version in versions:
            self.install(version)
        self.cache(versions, stable="1.2")
        before = self.declare(["1.2", "2"]).read_bytes()
        self.assertEqual(self.cli("exec", "--offline", "uv"), b"1.2\n")
        for query, expected in [("prefix:1.2", "1.2.9"), ("v1.2", "1.2.9"), ("latest", "2.0.0"),
                                ("stable", "1.2"), ("sub-1:latest", "1.21.1"), ("3.0.0-rc.2", "3.0.0-rc.2")]:
            with self.subTest(query=query):
                self.assertEqual(self.cli("exec", "--offline", "-t", "uv@" + query, "uv"),
                                 (expected + "\n").encode())
        args = ["--no-install", "-t", "uv@2", "-t", "uv@1.2", "-t", "uv@2"]
        path = self.cli("exec", *args, "/bin/sh", "-c", 'printf %s "$PATH"').decode().split(":")
        self.assertEqual(path[:2], [str(self.store / "installs/uv" / v) for v in ("2.0.0", "1.2")])
        self.assertEqual(path.count(path[0]), 1)
        self.assertEqual(self.file.read_bytes(), before)
        self.assertFalse((self.store / "current/uv").exists())

    def test_locked_execution_verifies_contents_and_rejects_drift(self):
        tool = self.install("1.2.3")
        self.declare("1")
        cpu = {"arm64": "aarch64"}.get(platform.machine(), platform.machine())
        suffix = "macos-" if sys.platform == "darwin" else "linux-gnu"
        write(self.lock, 'env_lock { schema = "aster.env-lock.v3" platform = "' + cpu + '-' + suffix +
              '" tool "uv" { executable = "uv" request = "1" selector = "1" spec = "github:astral-sh/uv" '
              'version = "1.2.3" file "uv" { sha256 = "' + digest(tool) + '" } } }\n')
        args = ("exec", "--locked", "--offline", "uv")
        self.assertEqual(self.cli(*args), b"1.2.3\n")
        self.declare("2")
        self.assertIn(b"does not match", self.cli(*args, status=1))
        self.declare("1")
        unexpected = write(tool.parent / "extra", "unknown")
        self.assertIn(b"do not match", self.cli(*args, status=1))
        unexpected.unlink()
        write(tool, "#!/bin/sh\ntouch ran\n", True)
        self.assertIn(b"do not match", self.cli(*args, status=1))
        self.assertFalse((self.cwd / "ran").exists())

    def test_unusable_managed_executable_never_falls_back_to_a_different_version(self):
        tool = self.install("1")
        self.declare("1")
        replacement = write(self.home / "fallback/uv", "#!/bin/sh\nprintf wrong > ran\n", True)
        self.env["PATH"] = str(replacement.parent)
        tool.chmod(0o644)
        self.cli("exec", "--offline", "uv", status=1)
        self.assertFalse((self.cwd / "ran").exists())

    def test_invalid_receipt_and_source_registry_fail_closed(self):
        self.install("1")
        self.declare("1")
        self.cli("exec", "--offline", "uv")
        sources = self.store / "env-sources-v1.json"
        original = sources.read_bytes()
        write(sources, '{"paths":[]}')
        self.cli("exec", "--offline", "uv", status=1)
        self.assertEqual(sources.read_bytes(), b'{"paths":[]}')
        sources.write_bytes(original)
        receipt = self.store / "receipts/uv/1.json"
        write(receipt, receipt.read_text().replace('"uv"', '"wrong"'))
        self.cli("exec", "--offline", "uv", status=1)


if __name__ == "__main__":
    unittest.main()
