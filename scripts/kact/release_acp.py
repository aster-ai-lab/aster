"""Build and probe a standalone K ACP archive on the target host. No upload."""
import argparse
from pathlib import Path
import tempfile

from acp_readback import member
from candidate import build, checked_notice, output, source_identity
from release import SUFFIX
from replay import probe
from stage_acp import pack
from toolchain import SPEC, TARGET, engine_version, sha


def native_target(platform, host=TARGET):
    targets = [t for t in SPEC["products"]["aster-acp"]["targets"] if SUFFIX[t] == platform]
    if len(targets) != 1 or targets[0] not in (host, host + "-musl"):
        raise ValueError("Expected a supported ACP target matching the native OS and CPU")
    return targets[0]


def verify_binary(binary, info, target, digest):
    identity = f"aster-k-acp-v1:{digest}:{target}"
    if info["build_id"] != identity or info["bundled_embedding"] is not True:
        raise ValueError("Unexpected standalone ACP provenance")
    if binary.is_symlink() or not binary.is_file():
        raise ValueError("Expected a regular standalone ACP executable")
    checked_notice(binary)
    if output(binary, "--build-id") != identity or output(binary, "--version") != engine_version():
        raise ValueError("Standalone ACP identity or version mismatch")


def release(platform, directory):
    return build_archive(native_target(platform), directory, native=True)


def build_archive(target, directory, *, native):
    directory.mkdir(parents=True)
    binary, info = build(directory, None if target == TARGET else target, standalone=True)
    sources, digest = source_identity()
    if info["sources"] != sources:
        raise ValueError("ACP source drift")
    if native:
        verify_binary(binary, info, target, digest)
    else:
        checked_notice(binary)
        stamp = f"aster-k-acp-v1:{digest}:{target}"
        if not info["bundled_embedding"] or info["build_id"] != stamp or stamp.encode() not in binary.read_bytes():
            raise ValueError("Invalid cross-built standalone identity")
    checksum = sha(binary)
    with tempfile.TemporaryDirectory(dir=directory) as temp:
        staging = Path(temp)
        archive = pack(binary, target, staging)
        restored = staging / binary.name
        restored.write_bytes(member(archive, binary.name, binary.stat().st_size))
        restored.chmod(0o700)
        if sha(restored) != checksum:
            raise ValueError("ACP archive content mismatch")
        if native:
            verify_binary(restored, info, target, digest)
            if probe(restored, True)["sha256"] != checksum:
                raise ValueError("ACP probe mismatch")
        if source_identity()[0] != sources or sha(restored) != checksum:
            raise ValueError("ACP probe or source drift")
        archive.rename(directory / archive.name)
    print(info["build_id"], checksum, archive.name, sha(directory / archive.name))
    return directory / archive.name


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    release(args.platform, args.output.resolve())
