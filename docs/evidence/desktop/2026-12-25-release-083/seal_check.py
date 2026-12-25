from datetime import datetime, timezone
import json
from pathlib import Path
from subprocess import check_output
from publish_desktop import inventory, receipt
from inspect_artifacts import BASE, digest, check, verify_installer_signature

VERSION = "0.8.3"


def seals():
    inputs = {row["filename"]: row["sha256"] for row in json.loads(
        (BASE / "artifacts.json").read_bytes())["artifacts"]}
    inputs.update(json.loads((BASE / "dmg-inputs.json").read_bytes()))
    tickets = {}
    for product in ("Aster", "ToWork"):
        for arch in ("arm64", "x64"):
            root = BASE / "candidates" / arch
            name = f"{product}-{VERSION}-macos-{arch}"
            for kind, suffix in [("app", ".zip"), ("dmg", ".dmg")]:
                response = json.loads((root / f"{name}.{kind}.json").read_bytes())
                check(response["status"] == "Accepted", "not accepted")
                log = json.loads(check_output(["xcrun", "notarytool", "log", response["id"],
                                               "--keychain-profile", "aster-notary"]))
                check(log["jobId"] == response["id"] and log["status"] == "Accepted" and
                      log["archiveFilename"] == name + suffix and log["statusCode"] == 0 and
                      log["sha256"] == inputs[name + suffix] and log["ticketContents"], "ticket mismatch")
                tickets[name + suffix] = dict(id=response["id"], status=log["status"],
                                              submitted_sha256=log["sha256"],
                                              upload_time=log["uploadDate"],
                                              ticket_entries=len(log["ticketContents"]))
    check(len({row["id"] for row in tickets.values()}) == 8, "missing job")
    return tickets


def stage(product, client):
    folder = BASE / "release" / product
    names, updates = inventory(product, VERSION)
    notes = (BASE / (product + ".md")).read_text(encoding="utf-8")
    check(product in notes and ("ToWork" if product == "Aster" else "Aster") not in notes, "wrong notes")
    check(len(names) == 21 and len(updates) == 6, "wrong expected count")
    for asset in updates.values():
        row = verify_installer_signature(client, folder / asset)
        if not row:
            raise ValueError("bad updater signature")
    for file in sorted(folder.glob("*.sha256")):
        package = file.with_suffix("")
        check(file.read_text().split() == [digest(package), package.name], "invalid checksum")
    if product == "Aster":
        data = (BASE / "compat-latest.json").read_bytes()
        check(digest(BASE / "compat-latest.json") ==
              "68132f75f91b0debc59c25edf4677030284e8961f3084d187592366d2de3cdad", "CLI drift")
        check(json.loads(data)["tag"].startswith("aster-cli-v"), "bad CLI manifest")
        target = folder / "latest.json"
    else:
        target = folder / "desktop-latest.json"
        published = (json.loads(target.read_bytes())["pub_date"] if target.exists() else
                     datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
        platforms = {
            key: dict(url=f"https://github.com/kense-labs/towork/releases/download/v{VERSION}/{asset}",
                      signature=(folder / (asset + ".sig")).read_text("ascii").strip())
            for key, asset in updates.items()
        }
        data = (json.dumps(dict(version=VERSION, notes=notes, pub_date=published, platforms=platforms),
                           ensure_ascii=False, indent=2) + "\n").encode()
    if not target.exists():
        target.write_bytes(data)
    check(target.read_bytes() == data, "local manifest mismatch")
    check({item.name for item in folder.iterdir()} == names, "incomplete or extra release members")
    hashes = {name: digest(folder / name) for name in sorted(names)}
    check(len(list(folder.glob("*.sha256"))) == 6, "wrong checksum count")
    return dict(receipt=receipt(hashes), files=hashes, notes_sha256=digest(BASE / (product + ".md")))


if __name__ == "__main__":
    result = dict(release_eligible=False, version=VERSION, apple=seals())
    for product, client in (("Aster", "desktop"), ("ToWork", "work")):
        result[product] = stage(product, client)
    print(json.dumps(result, indent=2))
