"""Exercise publish_desktop with actual local files and simulated GitHub responses."""
import json
import os
from pathlib import Path
from unittest.mock import patch

import publish_desktop as delivery
from inspect_artifacts import BASE, check, digest

VERSION = "0.8.3"
SHA = "a" * 40


def exercise(product, repo, failure=False):
    folder = BASE / "release" / product
    record = json.loads((BASE / "seal.json").read_bytes())[product]
    delivery.require(record["files"] == {p.name: digest(p) for p in folder.iterdir()}, "changed inventory")
    rows = [dict(id=i, name=name, size=(folder / name).stat().st_size, state="uploaded",
                 digest="sha256:" + value) for i, (name, value) in enumerate(record["files"].items())]
    draft = dict(id=8, draft=True, prerelease=False, assets=rows, body=(BASE / (product + ".md")).read_text(),
                 target_commitish=SHA, tag_name="v" + VERSION, html_url="local/" + product)
    latest = dict(id=7, tag_name="v0.8.2")
    state = {"releases/8": draft, "releases/latest": latest, "commits/main": dict(sha=SHA),
             "releases/tags/desktop-updates": dict(assets=[dict(name="desktop-latest.json")]),
             "releases/tags/aster-cli-stable": dict(assets=[a for a in rows if a["name"] == "latest.json"])}
    actions = []
    downloads = []
    feed = [b"old"]

    def api(*args):
        if args[0] == "api":
            route = args[1].removeprefix("repos/" + repo + "/")
            if route.startswith("releases/assets/"):
                return (folder / rows[int(route.split("/")[-1])]["name"]).read_bytes()
            if "-X" in args:
                check(route == "releases/8" and "PATCH" in args and "make_latest=true" in args and
                      "draft=false" in args and not actions, "unexpected release mutation")
                actions.append("publish")
                state["releases/8"] = state["releases/latest"] = draft | dict(
                    draft=False, published_at="2026-12-25T14:00:00Z")
                state["git/ref/tags/v" + VERSION] = dict(object=dict(type="commit", sha=SHA))
            return json.dumps(state[route]).encode()
        check(args[0] == "release" and args[2] == "desktop-updates" and
              product == "Aster" and args[-1 if "--clobber" not in args else -2] == repo,
              "not an Aster feed operation")
        if args[1] == "download":
            return feed[0]
        check(args[1] == "upload" and Path(args[3]).name == "desktop-latest.json", "asset replacement")
        actions.append("feed")
        feed[0] = Path(args[3]).read_bytes()
        return b""

    def fetch(args, **kwargs):
        url = args[-1]
        check(args[0] == "curl" and url.startswith(
            f"https://github.com/{repo}/releases/download/v{VERSION}/"), "wrong download")
        if failure and not downloads:
            downloads.append("failed")
            raise ConnectionError("interrupted after publication")
        path = Path(args[args.index("--output") + 1])
        check(path.name == url.rsplit("/", 1)[-1], "mismatched public URL")
        path.write_bytes((folder / path.name).read_bytes())
        downloads.append(path.name)

    env = dict(GITHUB_REPOSITORY=repo, GITHUB_SHA=SHA, GITHUB_REF="refs/heads/main",
               VERSION=VERSION, DRAFT_ID="8", RECEIPT=record["receipt"])
    with patch.dict(os.environ, env), patch.object(delivery, "gh", side_effect=api), \
            patch.object(delivery.subprocess, "run", side_effect=fetch):
        if failure:
            try:
                delivery.publish()
            except ConnectionError:
                check(actions == ["publish"] and feed == [b"old"], "premature feed write")
            else:
                raise ValueError("unexpected success after interruption")
        delivery.publish()
        if product == "Aster":
            check(actions == ["publish", "feed"] and len(set(downloads) - {"failed"}) == 8, "missing step")
            manifest = json.loads(feed[0])
            check(manifest["version"] == VERSION and manifest["notes"] == draft["body"], "wrong content")
            updates = delivery.inventory(product, VERSION)[1]
            check(set(manifest["platforms"]) == set(updates), "missing platforms")
            for os_key, package in updates.items():
                entry = manifest["platforms"][os_key]
                check(entry["url"] == f"https://github.com/{repo}/releases/download/v{VERSION}/{package}"
                      and entry["signature"] == (folder / (package + ".sig")).read_text().strip(), "wrong update")
        else:
            check(actions == ["publish"] and not downloads, "public mutation during private job")


if __name__ == "__main__":
    exercise("Aster", "aster-ai-lab/aster")
    exercise("Aster", "aster-ai-lab/aster", failure=True)
    exercise("ToWork", "kense-labs/towork")
    print("3/3 local simulations")
