from unittest import TestCase
from unittest.mock import patch
import pair_runtime


class PairGuest(TestCase):
    def test_windows_guest_pinned_and_checked(self):
        with patch.object(pair_runtime.subprocess, "check_output", return_value="sha256:abc".encode()) as build:
            with self.assertRaisesRegex(ValueError, "image"):
                pair_runtime.cli_wine_image()
            recipe = build.call_args.kwargs["input"]
            self.assertIn(b"wine64=10.0~repack-6", recipe)
            self.assertIn(b"python3", recipe)
            self.assertRegex(recipe, rb"FROM debian@sha256:[0-9a-f]{64}\n")
            build.return_value = ("sha256:" + "a"*64 + "\n").encode()
            self.assertEqual(pair_runtime.cli_wine_image(), "sha256:" + "a"*64)

    def test_windows_requires_both_guests_and_matching_stamps(self):
        from pathlib import Path
        import json
        import linux_runtime
        stamp = "test-stamp"
        client = {"aster.exe": {"build-id":stamp, "version":"aster "+pair_runtime.VERSION, "help":"ok"}}
        agent = {"aster-acp.exe":{"build-id":stamp, "version":pair_runtime.ENGINE, "help":"ok"}}
        with patch.object(pair_runtime, "TARGET", "darwin-arm64"), \
             patch.object(pair_runtime,"cli_wine_image",return_value="guest10"), \
             patch.object(linux_runtime,"wine_image",return_value="guest8"), \
             patch.object(pair_runtime.subprocess,"check_output") as execute:
            execute.side_effect = [json.dumps(x) for x in (client,agent)]
            result = pair_runtime.runtime("win32-x64",Path("/opt/bin"),stamp)
            self.assertEqual(result["runner"]["mode"],"wine64-separate")
            self.assertFalse(result["runner"]["native"])
            self.assertEqual(execute.call_count,2)
            self.assertIn("guest10",execute.call_args_list[0].args[0])
            self.assertIn("guest8",execute.call_args_list[1].args[0])
            for invalid in ({},client,{"aster-acp.exe":agent["aster-acp.exe"]|{"build-id":"wrong"}}):
                execute.side_effect = [json.dumps(x) for x in (client,invalid)]
                with self.assertRaises(ValueError):
                    pair_runtime.runtime("win32-x64",Path("/opt/bin"),stamp)
