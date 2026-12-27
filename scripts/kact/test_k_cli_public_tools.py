"""Opt-in network tests. Use a disposable store and never execute the retrieved tools."""
import json
import os
from pathlib import Path
import subprocess
import unittest

from test_k_cli_exec import ToolHome, digest


@unittest.skipUnless(os.environ.get("ASTER_K_PUBLIC_TOOLS") == "1", "requires public registry access")
class PublicTools(ToolHome):
    def tool(self, *args, status=0):
        result = subprocess.run([self.binary, "tool", *args], env=self.env, cwd=self.cwd, timeout=240,
                                capture_output=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, status, (args, result.stderr))
        return result.stdout

    def exercise(self, name, spec):
        self.tool("install", name, "--offline", status=1)
        [chosen] = json.loads(self.tool("use", name, "--json"))
        [receipt] = json.loads(self.tool("ls", "--json"))
        version = chosen["version"]
        self.assertEqual(receipt["name"], name)
        self.assertEqual(receipt["spec"], spec)
        self.assertEqual(receipt["version"], version)
        self.assertEqual((self.store / "current" / name).read_text().strip(), version)
        path = self.store / "installs" / name / version / receipt["executable"]
        self.assertEqual(digest(path), receipt["sha256"])
        self.tool("install", f"{name}@{version}", "--offline")
        lock = Path(json.loads(self.tool("lock", "--offline", "--json"))["path"])
        self.assertEqual(lock, self.cwd / ".aster/env.lock.acl")
        self.tool("install", "--locked", "--offline")
        before = lock.read_bytes()
        path.write_bytes(b"changed")
        self.tool("install", "--locked", "--offline", status=1)
        self.assertEqual(lock.read_bytes(), before)

    def test_github_archive(self):
        self.exercise("fd", "github:sharkdp/fd")

    def test_npm_tarball(self):
        self.exercise("ntn", "npm:ntn")


if __name__ == "__main__":
    unittest.main()
