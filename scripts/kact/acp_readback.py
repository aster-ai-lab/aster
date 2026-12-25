"""Validate and materialize standalone ACP readback bytes for runtime probes."""
import argparse
import hashlib
import json
from pathlib import Path
import stat
import tarfile
import zipfile

from candidate import checked_notice, dump
from qualification import unique
from release import SUFFIX, compare
from stage_acp import VERSION
from toolchain import SPEC, sha


def check(ok, message):
    if not ok:
        raise ValueError(message)


def member(path, expected, size):
    if path.suffix == ".zip":
        with zipfile.ZipFile(path) as z:
            info, = z.infolist()
            kind = stat.S_IFMT(info.external_attr >> 16)
            check(info.filename == expected and kind in (0, stat.S_IFREG)
                  and info.file_size == size and not info.is_dir(), "unexpected ZIP member")
            return z.read(info)
    with tarfile.open(path, "r:gz") as t:
        info, = t.getmembers()
        check(info.name == expected and info.isfile() and info.size == size and info.mode & 0o111,
              "unexpected tar member")
        return t.extractfile(info).read()


def readback(root, out):
    receipt = root/"receipt.json"
    staged = json.loads(receipt.read_bytes(), object_pairs_hook=unique)
    compared = compare("aster-acp", VERSION, root/"stage", root/"local-copy")
    check(all(staged[k] == v for k,v in compared.items()), "staged receipt mismatch")
    targets = SPEC["products"]["aster-acp"]["targets"]
    check(set(staged["builds"]) == set(targets), "incomplete builds")
    out.mkdir(parents=True, mode=0o700)
    hashes = {}
    sources = set()
    for target in targets:
        info = staged["builds"][target]
        source = hashlib.sha256(json.dumps(info["sources"], sort_keys=True).encode()).hexdigest()
        sources.add(source)
        check(info["build_id"] == f"aster-k-candidate-v1:{source}:{target}" and info["bundled_embedding"] is True,
              "unexpected build identity")
        win = target.startswith("win32")
        name = "aster-acp.exe" if win else "aster-acp"
        archive = compared["tag"]+"-"+SUFFIX[target]+(".zip" if win else ".tar.gz")
        original = Path(info["path"])
        check(original.is_absolute() and original.name == name and not original.is_symlink()
              and sha(original) == info["sha256"], "changed build")
        build = original.parent/"build.json"
        meta = json.loads(build.read_bytes(), object_pairs_hook=unique)
        check(meta["target"] == target and meta["k"] == info and meta["source_head"] == staged["source_head"]
              and meta["schema"] == "aster.k.transport.v1" and meta["scope"] == "development"
              and meta["product"] == "aster-acp" and meta["release_eligible"] is False, "build mismatch")
        folder = out/target
        folder.mkdir(mode=0o700)
        payload = member(root/"local-copy"/archive, name, original.stat().st_size)
        check(hashlib.sha256(payload).hexdigest() == info["sha256"], "readback mismatch")
        exe = folder/name
        exe.write_bytes(payload)
        exe.chmod(0o700)
        checked_notice(exe)
        (folder/"build.json").write_bytes(build.read_bytes())
        hashes[target] = dict(member=name, binary=sha(exe), archive=archive, build=sha(build))
    check(len(sources)==1, "mixed source sets")
    check(compare("aster-acp", VERSION, root/"stage", root/"local-copy") == compared, "changed archives")
    dump(out/"readback.json", dict(**compared, schema="aster.k.acp-readback.v1", targets=hashes,
         source_head=staged["source_head"], source=sources.pop(), original_receipt=sha(receipt),
         runner=sha(Path(__file__)), remote_readback=False))
    print("Verified standalone ACP archive members", len(hashes))


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("root", type=Path)
    ap.add_argument("out", type=Path)
    args = ap.parse_args()
    readback(args.root, args.out)
