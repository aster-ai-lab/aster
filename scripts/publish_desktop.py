import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def inventory(product, version):
    files = set()
    updates = {}
    for arch, cpu in (("arm64", "aarch64"), ("x64", "x86_64")):
        for os_name, suffix in (("macos", ".dmg"), ("windows", "-setup.exe"), ("linux", ".deb")):
            stem = f"{product}-{version}-{os_name}-{arch}"
            installer = stem + suffix
            package = stem + ".app.tar.gz" if os_name == "macos" else installer
            channel = "darwin" if os_name == "macos" else os_name
            updates[channel + "-" + cpu] = package
            files.update([installer, installer + ".sha256", package, package + ".sig"])
    files.add("latest.json" if product == "Aster" else "desktop-latest.json")
    return files, updates


def receipt(hashes):
    content = "".join(f"{hashes[name]}  {name}\n" for name in sorted(hashes))
    return hashlib.sha256(content.encode()).hexdigest()


def validate(release, product, version, commit, expected):
    require(release["draft"] is True, "Expected a private draft")
    return verified_inventory(release, product, version, commit, expected)


def validate_recovery(release, product, version, commit, expected, latest_id, tag):
    require(product == "Aster" and release["draft"] is False and release["id"] == latest_id,
            "Only the current public desktop release can repair its channel")
    require(tag["type"] == "commit" and tag["sha"] == commit, "Published tag changed")
    return verified_inventory(release, product, version, commit, expected)


def verified_inventory(release, product, version, commit, expected):
    require(release["prerelease"] is False, "Unexpected prerelease")
    require(release["tag_name"] == "v" + version and release["target_commitish"] == commit, "Source mismatch")
    require(release["body"] and release["body"].strip(), "Release notes missing")
    names, updates = inventory(product, version)
    hashes = {}
    for asset in release["assets"]:
        name, digest = asset["name"], asset["digest"]
        require(name in names and name not in hashes, "Unexpected or duplicate file")
        require(asset["state"] == "uploaded" and asset["size"] > 0, "Incomplete asset")
        require(re.fullmatch(r"sha256:[0-9a-f]{64}", digest), "Missing asset digest")
        hashes[name] = digest[7:]
    require(names == hashes.keys() and receipt(hashes) == expected, "Unverified installer set")
    return updates, hashes


def gh(*args):
    return subprocess.check_output(["gh", *args])


def update_channel(repo, data, exists):
    with TemporaryDirectory() as folder:
        path = Path(folder) / "desktop-latest.json"
        download = ("release", "download", "desktop-updates", "-p", path.name, "-O", "-", "-R", repo)
        upload = ("release", "upload", "desktop-updates", str(path), "-R", repo)
        previous = gh(*download) if exists else None
        if previous == data:
            return
        path.write_bytes(data)
        try:
            gh(*upload, *(["--clobber"] if exists else []))
        except subprocess.CalledProcessError:
            # gh may have deleted the old asset before failing to upload its replacement.
            if previous is not None:
                path.write_bytes(previous)
                gh(*upload)
            raise
        require(gh(*download) == data, "Update channel readback failed")


def publish():
    repo, sha = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"]
    product = {"aster-ai-lab/aster": "Aster", "kense-labs/towork": "ToWork"}[repo]
    version, number = os.environ["VERSION"], os.environ["DRAFT_ID"]
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) and re.fullmatch("[0-9]+", number), "Invalid input")
    require(os.environ["GITHUB_REF"] == "refs/heads/main", "Run from main")
    base = "repos/" + repo
    endpoint = base + "/releases/" + number
    release = json.loads(gh("api", endpoint))
    expected = os.environ["RECEIPT"]
    latest = json.loads(gh("api", base + "/releases/latest"))
    if release["draft"]:
        updates, hashes = validate(release, product, version, sha, expected)
        tag = latest["tag_name"]
        require(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag) and
                tuple(map(int, tag[1:].split("."))) < tuple(map(int, version.split("."))), "Version already published or superseded")
    else:
        ref = json.loads(gh("api", base + "/git/ref/tags/v" + version))["object"]
        updates, hashes = validate_recovery(release, product, version, sha, expected, latest["id"], ref)
    ids = {a["name"]: a["id"] for a in release["assets"]}

    def read_asset(name):
        data = gh("api", base + "/releases/assets/" + str(ids[name]), "-H", "Accept: application/octet-stream")
        require(hashlib.sha256(data).hexdigest() == hashes[name], "Readback mismatch")
        return data

    for name in hashes:
        if name.endswith(".sha256"):
            artifact = name.removesuffix(".sha256")
            require(read_asset(name).decode().split() == [hashes[artifact], artifact], "Checksum mismatch")
    platforms = {
        key: {"url": f"https://github.com/{repo}/releases/download/v{version}/{name}",
              "signature": read_asset(name + ".sig").decode("ascii").strip()}
        for key, name in updates.items()
    }
    require(all(item["signature"] for item in platforms.values()), "Missing update signature")
    if product == "Aster":
        stable = json.loads(gh("api", base + "/releases/tags/aster-cli-stable"))
        cli = [a["digest"] for a in stable["assets"] if a["name"] == "latest.json"]
        require(cli == ["sha256:" + hashes["latest.json"]], "Stale CLI compatibility manifest")
        channel = json.loads(gh("api", base + "/releases/tags/desktop-updates"))
        feeds = [a for a in channel["assets"] if a["name"] == "desktop-latest.json"]
        require(len(feeds) == 1 or (not feeds and not release["draft"]), "Invalid update channel")
    else:
        manifest = json.loads(read_asset("desktop-latest.json"))
        require(manifest["version"] == version and manifest["platforms"] == platforms, "Private update manifest mismatch")
    published = release
    if release["draft"]:
        require(json.loads(gh("api", base + "/commits/main"))["sha"] == sha, "main changed")
        validate(json.loads(gh("api", endpoint)), product, version, sha, expected)
        published = json.loads(gh("api", endpoint, "-X", "PATCH", "-F", "draft=false", "-f", "make_latest=true"))
        require(not published["draft"] and published["tag_name"] == "v" + version, "Publish failed")
    if product == "Aster":
        for name, digest in hashes.items():
            if name.endswith((".app.tar.gz", ".dmg", ".deb", ".exe")):
                url = f"https://github.com/{repo}/releases/download/v{version}/{name}"
                with TemporaryDirectory() as tmp:
                    asset = Path(tmp) / name
                    subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error", "--retry", "4",
                                    "--retry-all-errors", "--max-time", "180", "--proto", "=https",
                                    "--output", str(asset), url], check=True)
                    with asset.open("rb") as stream:
                        require(hashlib.file_digest(stream, "sha256").hexdigest() == digest, "Public file mismatch")
        feed = dict(version=version, notes=published["body"], pub_date=published["published_at"], platforms=platforms)
        ref = json.loads(gh("api", base + "/git/ref/tags/v" + version))["object"]
        latest = json.loads(gh("api", base + "/releases/latest"))
        validate_recovery(latest, product, version, sha, expected, published["id"], ref)
        update_channel(repo, (json.dumps(feed, ensure_ascii=False) + "\n").encode(), bool(feeds))
    require(json.loads(gh("api", base + "/releases/latest"))["id"] == published["id"], "Latest ownership changed")
    print(published["html_url"])


if __name__ == "__main__":
    publish()
