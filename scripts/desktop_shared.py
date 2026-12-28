"""Check the standalone desktop products or refresh ToWork's vendored sources."""

import argparse
import json
import plistlib
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DESKTOP = ROOT / "apps/desktop"
WORK = ROOT / "apps/work"
MANIFEST = Path(__file__).with_name("desktop-shared.txt")


def check_brand(repo, name, identifier, other):
    native = repo / "apps/desktop/src-tauri"
    web = repo / "apps/web"
    config = json.loads((native / "tauri.conf.json").read_text(encoding="utf-8"))
    manifest = json.loads((web / "public/manifest.webmanifest").read_text(encoding="utf-8"))
    info = plistlib.loads((native / "Info.plist").read_bytes())
    if info["CFBundleDisplayName"] != name or other in info["NSMicrophoneUsageDescription"]:
        raise SystemExit(f"{name} macOS identity changed")
    if (config["productName"], config["identifier"]) != (name, identifier):
        raise SystemExit(f"{name} native identity changed")
    if (manifest["name"], manifest["short_name"]) != (name, name):
        raise SystemExit(f"{name} web identity changed")
    for path, expected in [
        (native / "Cargo.toml", f'[[bin]]\nname = "{name}"'),
        (web / "index.html", f"<title>{name}</title>"),
        (repo / "crates/aster-core/src/home.rs", f'join(".{name.lower()}/client")'),
        (repo / "crates/aster-core/src/home.rs", f'var_os("{name.upper()}_HOME")'),
        (repo / "crates/aster-agent-acp/src/lib.rs", f'"clientInfo": {{ "name": "{name.lower()}"'),
    ]:
        if expected not in path.read_text(encoding="utf-8"):
            raise SystemExit(f"Check {name} identity in {path}")
    adapter = (repo / "crates/aster-agent-acp/src/lib.rs").read_text(encoding="utf-8")
    updater = (repo / "crates/aster-core/src/updater.rs").read_text(encoding="utf-8")
    if ('"You are ToWork,' in adapter) != (name == "ToWork"):
        raise SystemExit(f"Check {name} model identity")
    if ("aster-ai-lab/aster" in updater) != (name == "Aster"):
        raise SystemExit(f"Check {name} update source")
    for lang in ("de", "en", "es", "fr", "ja", "ko", "zh", "zh-Hant"):
        locale = web / f"src/i18n/{lang}.ts"
        text = locale.read_text(encoding="utf-8")
        if any(other in line.partition(":")[2] for line in text.splitlines()):
            raise SystemExit(f"Unexpected {other} label in {locale}")
        for key in ("app.name", "source.aster"):
            if f'"{key}": "{name}"' not in text:
                raise SystemExit(f"Check {name} translation in {locale}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sync", action="store_true", help="copy changed shared files to a clean destination")
    args = parser.parse_args()
    check_brand(DESKTOP, "Aster", "ai.aster.client", "ToWork")
    check_brand(WORK, "ToWork", "com.toyou.towork.client", "Aster")
    for icon in ("apps/web/public/favicon.svg", "apps/desktop/src-tauri/icons/icon.icns",
                 "apps/desktop/src-tauri/icons/icon.ico", "apps/desktop/src-tauri/icons/icon.png"):
        if (DESKTOP / icon).read_bytes() == (WORK / icon).read_bytes():
            raise SystemExit(f"Both products use the same icon at {icon}")
    count, updates = sync_sources(args.sync)
    print(f"{count} shared sources, {updates} updated. Both product identities verified.")


def sync_sources(sync):
    files = MANIFEST.read_text(encoding="utf-8").splitlines()
    if not files or files != sorted(set(files)):
        raise SystemExit("Expected a sorted, unique shared manifest")
    changed = []
    for entry in files:
        path = Path(entry)
        if (path.anchor or ".." in path.parts or path.as_posix() != entry
                or not entry.startswith(("crates/", "apps/web/src/", "apps/desktop/src-tauri/src/"))
                or entry.startswith(("apps/web/src/api/bindings/", "apps/web/src/i18n/"))
                or (path.suffix not in {".rs", ".ts", ".tsx"}
                    and not (entry.startswith(("crates/aster-agent-acp/k/", "crates/aster-core/k/"))
                             and path.suffix in {".k", ".lock", ".table"})
                    and entry != "crates/aster-core/k/generate.py")):
            raise SystemExit(f"Invalid shared source path {entry}")
        source, target = DESKTOP / path, WORK / path
        if (source.resolve() != source or target.resolve() != target or not source.is_file()
                or (target.exists() and not target.is_file())):
            raise SystemExit(f"Shared sources must be regular files inside each checkout: {entry}")
        data = source.read_bytes()
        if any(value in data for value in (b'ASTER_HOME', b'TOWORK_HOME', b'You are ToWork,',
                                           b'aster-ai-lab/aster', b'"Aster"', b'"ToWork"')):
            raise SystemExit(f"Product-specific source cannot be shared: {entry}")
        if not target.is_file() or target.read_bytes() != data:
            changed.append(entry)
    if changed and not sync:
        raise SystemExit("Shared sources differ:\n" + "\n".join(changed))
    if changed:
        status = subprocess.check_output(
            ["git", "-C", str(WORK), "--literal-pathspecs", "status", "--porcelain",
             "--untracked-files=all", "--ignored=matching", "--", *changed]
        )
        if status:
            raise SystemExit("Preserve local ToWork edits before syncing:\n" + status.decode("utf-8"))
        for entry in changed:
            dest = WORK / entry
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes((DESKTOP / entry).read_bytes())
    return len(files), len(changed)


if __name__ == "__main__":
    main()
