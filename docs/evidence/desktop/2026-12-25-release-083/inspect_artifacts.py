"""Verify local release inputs on the signing Mac before Apple submission."""
import base64
import hashlib
import json
import plistlib
import subprocess
import tempfile
from pathlib import Path

from publish_desktop import inventory
from replay import probe


def check(condition, message):
    if not condition:
        raise ValueError(message)


def run(*args):
    return subprocess.check_output(args, stderr=subprocess.STDOUT)


def digest(file):
    with file.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def item(file, role):
    return dict(filename=file.name, role=role, bytes=file.stat().st_size, sha256=digest(file))


def verify_installer(client, file, original):
    entry = item(file, "installer")
    check(entry["sha256"] == digest(original), "installer mismatch")
    check(Path(str(file) + ".sha256").read_text().split() == [entry["sha256"], file.name], "wrong checksum")
    entry.update(verify_installer_signature(client, file))
    return entry


def verify_installer_signature(client, file):
    pub = Path("apps") / client / "apps/desktop/src-tauri/updater.pub"
    sig = Path(str(file) + ".sig")
    with tempfile.TemporaryDirectory() as tmp:
        key, signature = Path(tmp) / "public", Path(tmp) / "signature"
        key.write_bytes(base64.b64decode(pub.read_bytes()))
        signature.write_bytes(base64.b64decode(sig.read_bytes()))
        comment = run(BASE / "verify-sign", key, signature, file)
        fields = comment.decode().strip().split("\t")
        check("version:0.8.3" in fields and "file:" + file.name in fields, "wrong updater identity")
    return dict(updater_signature_sha256=digest(sig), updater_key_sha256=digest(pub))


def verify_zip(product, bundle_id, arch):
    source = BASE / "candidates" / arch
    archive = source / f"{product}-0.8.3-macos-{arch}.zip"
    entry = item(archive, "notary submission input")
    with tempfile.TemporaryDirectory(prefix="signed apps ") as tmp:
        run("ditto", "-x", "-k", archive, tmp)
        app = Path(tmp) / (product + ".app")
        check(list(Path(tmp).iterdir()) == [app], "unexpected archive contents")
        run("codesign", "--verify", "--deep", "--strict", app)
        metadata = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        expected = dict(CFBundleName=product, CFBundleExecutable=product, CFBundleIdentifier=bundle_id,
                        CFBundleVersion="0.8.3", CFBundleShortVersionString="0.8.3")
        check(all(metadata[k] == v for k, v in expected.items()), "unexpected branding")
        rights = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", app],
                                         stderr=subprocess.DEVNULL)
        check(plistlib.loads(rights)["com.apple.security.device.audio-input"] is True, "missing entitlement")
        files = app / "Contents/MacOS"
        check({p.name for p in files.iterdir()} == {product, "aster-acp", "asterdive"}, "wrong payload")
        entry.update(bundle=bundle_id, executables={})
        for binary in sorted(files.iterdir()):
            binary_hash = digest(binary)
            check(binary_hash == digest(source / binary.relative_to(tmp)), "archive drift")
            check(run("lipo", "-archs", binary).decode().strip() == {"x64": "x86_64", "arm64": "arm64"}[arch],
                  "CPU mismatch")
            run("codesign", "--verify", "--strict", binary)
            info = run("codesign", "-dvvv", binary)
            check(all(v in info for v in [b"Authority=Developer ID Application:", b"Timestamp=", b"(runtime)"]),
                  "signature metadata missing")
            entry["executables"][binary.name] = binary_hash
        acp = files / "aster-acp"
        stamp = json.loads((Path("target/desktop-acp") / ("darwin-" + arch) / "agent.json").read_bytes())
        entry["build_id"] = run(acp, "--build-id").decode().strip()
        check(entry["build_id"] == stamp["build_id"] and stamp["agent"] == "K", "wrong agent identity")
        check(probe(acp, True)["sha256"] == entry["executables"]["aster-acp"], "wrong ACP tested")
        entry["acp_probe"] = True
    return entry


BASE = Path("target/k-ga/083")
if __name__ == "__main__":
    entries = []
    for product, client, identifier in (("Aster", "desktop", "ai.aster.client"),
                                        ("ToWork", "work", "com.toyou.towork.client")):
        folder = BASE / "release" / product
        expected, updates = inventory(product, "0.8.3")
        packages = {f for f in updates.values() if f.endswith((".deb", ".exe"))}
        files = {p.name for p in folder.iterdir()}
        check(files <= expected and len(packages) == 4, "foreign release member")
        for name in sorted(packages):
            matches = list(Path("dist").glob("*/" + name))
            check(len(matches) == 1, "missing or ambiguous original")
            entries.append(verify_installer(client, folder / name, matches[0]))
        for arch in ("arm64", "x64"):
            entries.append(verify_zip(product, identifier, arch))
    print(json.dumps(dict(release_eligible=False, version="0.8.3", artifacts=entries), indent=2))
