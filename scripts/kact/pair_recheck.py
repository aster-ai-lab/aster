"""Repeat a failed Windows runtime probe in a new directory without changing either executable."""
import argparse
from pathlib import Path
import shutil

from candidate import checked_notice, dump
from cli_pair import cargo_command
from stage_cli import checked, read, runtime, validate_pair, verify_source
from toolchain import ROOT, sha


def pinned_binary(path, digest):
    checked(path.is_file() and not path.is_symlink() and sha(path) == digest, "Changed pair executable")
    return digest


def recheck(source, out, cli_sha, acp_sha):
    target = "win32-x64"
    checked(not (source/"pair.json").exists(), "Use normal validation for a completed pair")
    checked(not (source/"bin").is_symlink(), "Linked input directory")
    agent = read(source/"agent.json")
    stamp = agent["build_id"]
    digest, pin = verify_source(source, target, stamp)
    manifest = read(source/"cli-input.json")
    checked(agent["sources"] == manifest["k_sources"] and agent["bundled_embedding"] is True
            and agent["compiler"] == manifest["compiler"], "Agent provenance mismatch")
    cached = ROOT/"target/k-cli-cargo/x86_64-pc-windows-msvc/release-dist/aster.exe"
    pinned_binary(cached, cli_sha)
    out.mkdir(mode=0o700, parents=True)
    folder = out/"bin"
    folder.mkdir()
    for name in ("agent.json", "cli-input.json", "sources.bin"):
        checked(not (source/name).is_symlink(), "Linked pair metadata")
        shutil.copyfile(source/name, out/name)
    result = dict(schema="aster.k.cli-pair.v1", build_id=stamp, profile="release-dist", agent="K", target=target,
                  cargo=cargo_command(target, "release-dist"), input_manifest_sha256=pin,
                  runtime_rechecked=True, release_eligible=False)
    for key, name, expected in (("aster","aster.exe",cli_sha),("acp","aster-acp.exe",acp_sha)):
        pinned_binary(source/"bin"/name, expected)
        path = folder/name
        shutil.copy2(source/"bin"/name, path)
        result[key] = dict(path=str(path), sha256=pinned_binary(path, expected), bytes=path.stat().st_size)
    checked_notice(folder/"aster-acp.exe")
    result["runtime"] = runtime(target, folder, stamp)
    checked(verify_source(out,target,stamp) == (digest,pin), "Pair inputs changed during probe")
    pinned_binary(folder/"aster.exe",cli_sha)
    pinned_binary(folder/"aster-acp.exe",acp_sha)
    dump(out/"pair.json", result)
    validate_pair(out)
    print("Windows pair rechecked", stamp)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("cli_sha")
    parser.add_argument("acp_sha")
    args = parser.parse_args()
    recheck(args.source.resolve(strict=True),args.out.resolve(),args.cli_sha,args.acp_sha)
