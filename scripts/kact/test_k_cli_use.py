"""Run local package queries against the K CLI with isolated Use state and data."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import replay
from toolchain import EXE


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data, encoding="utf-8")
    return path


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the native K CLI")
class Use(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="aster-use 目录 "))).resolve()
        self.env = replay.test_environment(self.home, 0)
        self.root = self.home / "packages"
        self.state = self.root / "state"
        self.env["ASTER_USE_HOME"] = str(self.root)
        self.cli = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.registry = self.state / "registry.json"

    def run_use(self, *args, status=0):
        result = subprocess.run([self.cli, "use", *args], cwd=self.home, env=self.env, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=20)
        self.assertEqual(result.returncode, status, (args, result.stdout, result.stderr))
        self.assertFalse(result.stderr)
        return result.stdout

    def output(self, *args, error=None):
        result = json.loads(self.run_use(*args, "--json", status=int(error is not None)))
        self.assertEqual(result["schemaVersion"], 1)
        self.assertEqual(result["ok"], error is None)
        self.assertNotIn("jsonrpc", result)
        if error:
            self.assertEqual(result["error"]["code"], error)
        return result

    def package(self, name="demo", requirement=">=0.3, <0.4", enabled=True):
        code = "local/" + name
        digest = hashlib.sha256(code.encode()).hexdigest()
        folder = self.root / "data/extensions" / code / ("lifecycle-1-" + digest)
        manifest = write(folder / "aster-use-extension.acl",
                         f'extension "{code}" {{ schema_version = 3 route = "{name}" version = "1.0.0" '
                         f'requires_use = "{requirement}" repository {{ url = "https://example.invalid/demo" }} }}')
        receipt = dict(schemaVersion=4, packageId=code, componentId="use/" + code,
                       lifecycleGeneration=1, route=name, version="1.0.0", enabled=enabled,
                       packageSha256=digest, packageRoot=str(folder), trust="local-explicit",
                       selectedSurfaces=[{"kind": "skill"}],
                       manifestSha256=hashlib.sha256(manifest.read_bytes()).hexdigest())
        return write(self.state / "extensions" / (code + ".json"), json.dumps(receipt)), manifest

    def test_empty_catalog_and_cli_errors_are_embedded(self):
        path = write(self.home / "bin/aster-use", "#!/bin/sh\nexit 11\n")
        path.chmod(0o755)
        self.env["PATH"] = str(path.parent)
        data = self.output("capabilities")["data"]
        self.assertEqual(data["domains"], [])
        self.assertEqual(data["extensions"], [])
        self.assertEqual(self.output("component", "list")["data"]["components"], [])
        self.assertEqual(self.output("extension", "list")["data"]["extensions"], [])
        self.assertTrue(self.output("version")["data"]["version"])
        self.assertIn("capabilities", self.output("help")["data"]["commands"])
        self.output("unknown-route", error="use.route_unknown")
        self.output("component", "status", "missing", error="use.component_unknown")
        self.output("component", "status", "browser", error="use.builtin_removed")
        self.output("doctor", "ocr", error="use.builtin_removed")
        self.output("box", "ps", error="use.builtin_removed")
        self.assertFalse((self.home / ".aster/docs").exists())
        self.assertFalse(self.root.exists())

    def test_snapshot_and_watch_compare_generation_and_revision(self):
        snapshot = self.output("capability", "snapshot")["data"]["registry"]
        self.assertEqual(snapshot["schemaVersion"], 2)
        revision = hashlib.sha256(b"[]").hexdigest()
        self.assertEqual(snapshot["revision"], revision)
        args = ("watch", "--after-generation", "0", "--timeout-ms", "1")
        watch = self.output("capability", *args, "--after-revision", revision)["data"]
        self.assertFalse(watch["changed"])
        self.assertFalse(self.output("extension", *args)["data"]["changed"])
        write(self.registry, '{"schemaVersion":1,"generation":3,"routes":[]}')
        for name in ("extension", "capability"):
            changed = self.output(name, *args)["data"]
            self.assertTrue(changed["changed"])
            self.assertEqual(changed["registry"]["generation"], 3)
        self.package()
        result = self.output("capability", "watch", "--after-generation", "3", "--after-revision", revision,
                             "--timeout-ms", "10")["data"]
        self.assertTrue(result["changed"])
        self.assertEqual(result["registry"]["capabilities"][0]["id"], "use/local/demo")
        self.assertNotEqual(result["registry"]["revision"], revision)
        self.output("extension", "watch", "--timeout-ms", "-1", error="use.cli.invalid_usage")
        self.output("capability", "snapshot", "--timeout-ms", "1", error="use.cli.invalid_usage")
        self.output("capability", "watch", "--timeout-ms", "1", "--timeout-ms", "2", error="use.cli.invalid_usage")

    def test_manifest_compatibility_and_component_status(self):
        self.package("valid")
        self.package("inactive", enabled=False)
        self.package("future", requirement=">=99.0")
        rows = self.output("capabilities")["data"]["extensions"]
        self.assertEqual([x["readiness"] for x in rows], ["incompatible", "disabled", "ready"])
        self.assertEqual([x["enabled"] for x in rows], [False, False, True])
        self.assertEqual(self.output("component", "status", "valid")["component"]["id"], "local/valid")
        item = self.output("component", "status", "use/local/valid")["component"]
        self.assertEqual(item["id"], "use/local/valid")
        self.assertEqual(item["surfaces"], ["skill"])
        self.assertEqual(self.output("doctor", "future")["data"]["diagnostics"][0]["readiness"], "broken")
        self.assertEqual(self.run_use("doctor"), b"1/3 domains ready\n")

    def test_corrupt_registry_receipt_or_manifest_fails_closed(self):
        write(self.registry, '{"schemaVersion":1,"generation":-1,"routes":[]}')
        self.output("extension", "snapshot", error="use.extension.registry_invalid")
        self.registry.unlink()
        receipt, manifest = self.package()
        write(manifest, manifest.read_text() + "\n")
        self.output("capabilities", error="use.extension.receipt_mismatch")
        write(receipt, json.dumps(json.loads(receipt.read_text()) | {"packageRoot": str(self.home)}))
        self.output("extension", "list", error="use.extension.receipt_invalid")

    @unittest.skipUnless(os.name == "posix", "native byte arguments")
    def test_only_an_explicit_override_receives_native_arguments(self):
        override = write(self.home / "custom program", '#!/bin/sh\nprintf "%s\\0" "$@"\nexit 37\n')
        override.chmod(0o755)
        self.env["ASTER_USE_BIN"] = str(override)
        self.assertEqual(self.run_use("--", "route", b"bad\xff", "", "--help", status=37),
                         b"route\0bad\xff\0\0--help\0")
        del self.env["ASTER_USE_BIN"]
        self.output(b"bad\xff", error="use.cli.argument_encoding")


if __name__ == "__main__":
    unittest.main()
