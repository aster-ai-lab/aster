import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import cross
import pair_runtime
import tui_matrix
import tui_pair as pair


class CrossPair(unittest.TestCase):
    def test_unknown_target_rejected_before_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "invalid"
            with self.assertRaisesRegex(ValueError, "target"):
                pair.candidate(directory, "linux-unknown-musl")
            self.assertFalse(directory.exists())

    def test_implicit_client_build_keeps_the_host_driver(self):
        with (tempfile.TemporaryDirectory() as tmp, patch.object(pair.subprocess, "run") as run,
              patch.object(pair, "output", return_value="id") as output):
            project = Path(tmp)
            main = project / "apps/aster/main.k"
            main.parent.mkdir(parents=True)
            main.write_bytes(b'"unpaired-k-development" "unversioned-k-development"')
            binary = project / "aster"
            pair.compile_client(project, "k", binary, "id", "version")
            run.assert_called_once_with(["k", "build", main, "-o", binary, "--offline"], cwd=project, check=True)
            output.assert_called_once_with(binary, "--build-id")

    def build(self, directory, target, host):
        compiler = directory.parent / "compiler"
        compiler.write_bytes(b"compiler")

        def prepare(project, tool, sources, platform):
            self.assertEqual((tool, platform), (compiler, target))
            main = project / "apps/aster/main.k"
            main.parent.mkdir(parents=True)
            main.write_bytes(b'"unpaired-k-development" "unversioned-k-development"')
            lock = project / "k.lock"
            lock.write_bytes(b"lock")
            return pair.sha(lock)

        def compile_for(tool, tree, platform, binary, *, ktui):
            self.assertTrue(ktui)
            self.assertEqual((tool, platform), (compiler, target))
            binary.write_bytes((tree / "main.k").read_bytes())

        def agent(folder, cross, *, bundled, pair_inputs):
            self.assertEqual((cross, pair_inputs.platform), (target, target))
            self.assertFalse(bundled or pair_inputs.bundled)
            binary = folder / pair.binaries(target)[1]
            binary.write_bytes(pair_inputs.stamp().encode())
            return binary, dict(build_id=pair_inputs.stamp())

        with (patch.dict(pair.os.environ, GROK_COMMIT="a" * 40),
              patch.object(pair, "source_identity", return_value=({}, "digest")),
              patch.object(pair, "install", return_value="base"),
              patch.object(pair, "compiler_for", return_value=compiler) as static,
              patch.object(pair, "prepare", prepare),
              patch.object(pair, "compile_for", compile_for),
              patch.object(pair, "build", agent),
              patch.object(pair, "TARGET", host),
              patch.object(pair_runtime, "TARGET", host)):
            bundle = pair.candidate(directory, target)
            static.assert_called_once_with("base", target)
            return bundle

    def test_foreign_pairs_have_distinct_stamps_and_no_native_evidence(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(pair_runtime, "probe") as probe:
            stamps = set()
            for target in ("linux-x64", "linux-arm64", "linux-x64-musl", "linux-arm64-musl", "win32-x64"):
                directory = Path(tmp) / target
                bundle = self.build(directory, target, "darwin-arm64")
                receipt = json.loads((directory / "pair.json").read_bytes())
                stamp = receipt["build_id"]
                self.assertTrue(stamp.endswith(":" + pair.TARGETS[target]))
                stamps.add(stamp)
                version = pair.VERSION + " (aaaaaaaaaaaa)"
                client, agent = pair.binaries(target)
                self.assertEqual((bundle / client).read_text("utf-8"), f'"{stamp}" "{version}"')
                self.assertEqual((bundle / agent).read_text("utf-8"), stamp)
                self.assertFalse(receipt["release_eligible"])
                self.assertEqual(receipt["runtime"]["runner"]["mode"], "native-required")
                self.assertEqual(receipt["runtime"]["probes"], {})
                with self.assertRaisesRegex(ValueError, "native probe"):
                    tui_matrix.validate_runtime(target, receipt, version)
            self.assertEqual(len(stamps), 5)
            probe.assert_not_called()

    def test_windows_distribution_link_omits_debug_sidecars(self):
        with (tempfile.TemporaryDirectory() as tmp, patch.object(cross.subprocess, "run") as run,
              patch.object(cross.subprocess, "check_output", return_value=cross.SPEC["zig"]),
              patch.object(cross.static_tls, "sources", return_value=Path(tmp)),
              patch.object(cross, "sqlite_source", return_value="sqlite.c")):
            root = Path(tmp)
            header = root / "src/runtime/klang.h"
            header.parent.mkdir(parents=True)
            header.touch()
            tree = root / "apps/aster"
            tree.mkdir(parents=True)
            quickjs = root / "packages/aster_js/quickjs-amalgam.c"
            quickjs.parent.mkdir(parents=True)
            quickjs.write_bytes(b"fixture")
            binary = root / "aster.exe"
            binary.write_bytes(b"MZ".ljust(60, b"\0") + b"\x40\0\0\0PE\0\0\x64\x86")
            with self.assertRaisesRegex(ValueError, "Unverified QuickJS"):
                cross.compile_for("k", tree, "win32-x64", binary, ktui=True)
            with patch.dict(cross.SPEC["quickjs-ng"], source_sha256=pair.sha(quickjs)):
                cross.compile_for("k", tree, "win32-x64", binary, ktui=True)
            args = run.call_args.args[0]
            self.assertEqual(args[:4], ["zig", "cc", "-target", "x86_64-windows-gnu"])
            self.assertIn("-s", args)
            self.assertEqual(args.count(quickjs), 1)
            self.assertIn(root / "packages/ktui/src/infrastructure/native.c", args)

    def test_explicit_windows_target_preserves_native_compiler_on_windows(self):
        with (tempfile.TemporaryDirectory() as tmp, patch.object(pair, "TARGET", "win32-x64"),
              patch.object(pair, "install", return_value="k"), patch.object(pair, "compiler_for", return_value="k"),
              patch.object(pair, "source_identity", return_value=({}, "digest")),
              patch.dict(pair.os.environ, GROK_COMMIT="b" * 40),
              patch.object(pair, "prepare", side_effect=RuntimeError("native build")) as prepare):
            with self.assertRaisesRegex(RuntimeError, "native build"):
                pair.candidate(Path(tmp) / "win", "win32-x64")
            self.assertIsNone(prepare.call_args.args[-1])

    def test_matching_linux_host_must_pass_real_probe(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(pair_runtime, "probe", return_value={}):
            for target in ("linux-arm64", "linux-arm64-musl"):
                directory = Path(tmp) / target
                with self.assertRaisesRegex(ValueError, "Unmatched installed pair"):
                    self.build(directory, target, "linux-arm64")
                self.assertFalse((directory / "pair.json").exists())


if __name__ == "__main__":
    unittest.main()
