import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import pair_runtime
import tui_matrix
import tui_pair as pair


class LinuxPair(unittest.TestCase):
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
            binary = folder / "aster-acp"
            binary.write_bytes(pair_inputs.stamp().encode())
            return binary, dict(build_id=pair_inputs.stamp())

        with (patch.dict(pair.os.environ, GROK_COMMIT="a" * 40),
              patch.object(pair, "source_identity", return_value=({}, "digest")),
              patch.object(pair, "install", return_value="base"),
              patch.object(pair, "compiler_for", return_value=compiler) as static,
              patch.object(pair, "prepare", prepare),
              patch.object(pair, "compile_for", compile_for),
              patch.object(pair, "build", agent),
              patch.object(pair_runtime, "TARGET", host)):
            bundle = pair.candidate(directory, target)
            static.assert_called_once_with("base", target)
            return bundle

    def test_foreign_linux_pairs_have_distinct_stamps_and_no_native_evidence(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(pair_runtime, "probe") as probe:
            stamps = set()
            for target in ("linux-x64", "linux-arm64", "linux-x64-musl", "linux-arm64-musl"):
                directory = Path(tmp) / target
                bundle = self.build(directory, target, "darwin-arm64")
                receipt = json.loads((directory / "pair.json").read_bytes())
                stamp = receipt["build_id"]
                self.assertTrue(stamp.endswith(":" + pair.TARGETS[target]))
                stamps.add(stamp)
                version = pair.VERSION + " (aaaaaaaaaaaa)"
                self.assertEqual((bundle / "aster").read_text("utf-8"), f'"{stamp}" "{version}"')
                self.assertEqual((bundle / "aster-acp").read_text("utf-8"), stamp)
                self.assertFalse(receipt["release_eligible"])
                self.assertEqual(receipt["runtime"]["runner"]["mode"], "native-required")
                self.assertEqual(receipt["runtime"]["probes"], {})
                with self.assertRaisesRegex(ValueError, "native probe"):
                    tui_matrix.validate_runtime(target, receipt, version)
            self.assertEqual(len(stamps), 4)
            probe.assert_not_called()

    def test_matching_linux_host_must_pass_real_probe(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(pair_runtime, "probe", return_value={}):
            for target in ("linux-arm64", "linux-arm64-musl"):
                directory = Path(tmp) / target
                with self.assertRaisesRegex(ValueError, "Unmatched installed pair"):
                    self.build(directory, target, "linux-arm64")
                self.assertFalse((directory / "pair.json").exists())


if __name__ == "__main__":
    unittest.main()
