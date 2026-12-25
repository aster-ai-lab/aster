import unittest

from agent_linkage import check_imports, check_symbols


def elf(*libraries):
    return "Format: elf64-x86-64\nArch: x86_64\nAddressSize: 64bit\nNeededLibraries [\n" + "".join(
        "  "+lib+"\n" for lib in libraries) + "]\n"


class Linkage(unittest.TestCase):
    def test_static(self):
        self.assertEqual(check_imports("linux-x64-musl", elf()), [])

    def test_wrong_cpu(self):
        with self.assertRaises(ValueError):
            check_imports("linux-arm64", elf("libc.so.6"))

    def test_unlisted_dependency(self):
        for name in ["libaster_core.so", "/tmp/libc.so.6", "libcustom.so"]:
            with self.assertRaises(ValueError):
                check_imports("linux-x64", elf("libc.so.6", name))

    def test_musl_requires_static(self):
        with self.assertRaises(ValueError):
            check_imports("linux-x64-musl", elf("libc.so.6"))

    def test_invalid_output(self):
        with self.assertRaises(ValueError):
            check_imports("linux-x64-musl", elf().split("NeededLibraries")[0])

    def test_rust_symbols(self):
        for symbol in ["__rust_alloc", "rust_eh_personality", "_ZN10aster_core3runE", "_RNvCs123_9aster_acp4main"]:
            with self.assertRaises(ValueError):
                check_symbols("000000000 T " + symbol + "\n")
