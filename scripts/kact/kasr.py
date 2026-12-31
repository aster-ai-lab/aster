"""Build the self-contained offline recognizer beside the K Desktop Host."""
import os
from pathlib import Path
import subprocess
import tempfile

from cross import TRIPLES
from toolchain import ROOT, TARGET, sha

MODEL_SHA256 = "77e634e6b16298862169df056b9f279dc9d4fd13f982eccc4f690c86a35e1bdd"


def build_kasr(compiler: Path, target: str, directory: Path) -> None:
    source = ROOT / "third_party/kasr"
    if sha(source / "zh.tzf") != MODEL_SHA256:
        raise ValueError("KAsr model digest mismatch")
    name = "kasr-desktop.exe" if target.startswith("win32") else "kasr-desktop"
    with tempfile.TemporaryDirectory(dir=directory) as temp:
        binary = Path(temp) / name
        if target == TARGET:
            subprocess.run([compiler, "build", "--offline", "--locked", "-O3", "-o", binary, "main.k"],
                           cwd=source, check=True, stdout=subprocess.DEVNULL)
            if subprocess.check_output([binary, "--check"], timeout=30).strip() != b'{"ready":true}':
                raise RuntimeError("KAsr model load failed")
        else:
            generated = Path(temp) / "kasr.c"
            subprocess.run([compiler, "--offline", "--locked", "-O2", "--standalone", "-o", generated, "main.k"],
                           cwd=source, check=True, stdout=subprocess.DEVNULL)
            cc = ["xcrun", "clang"] if target.startswith("darwin") else ["zig", "cc", "-fno-sanitize=undefined"]
            libs = ["-lm", "-pthread"]
            if target.startswith("win32"):
                libs += ["-lws2_32", "-lwinhttp", "-lsecur32", "-lbcrypt", "-lcrypt32", "-ladvapi32", "-liphlpapi"]
            subprocess.run([*cc, "-target", TRIPLES[target], "-O3", generated, "-o", binary, *libs], check=True)
        if binary.stat().st_size < (source / "zh.tzf").stat().st_size:
            raise RuntimeError("Missing embedded KAsr weights")
        os.replace(binary, directory / name)
