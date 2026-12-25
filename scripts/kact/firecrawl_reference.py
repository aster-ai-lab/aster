"""Build a test-only Rust ACP with provider URLs pinned to loopback fixtures."""
import argparse
import os
from pathlib import Path
import subprocess

import firecrawl_live
from candidate import dump


def build(out, fixture=firecrawl_live):
    out = out.resolve()
    out.mkdir(mode=0o700,parents=True,exist_ok=False)
    head = subprocess.check_output(["git","rev-parse","HEAD"],text=True).strip()
    (out/"head").write_text(head+"\n")
    with subprocess.Popen(["git","archive",head,"--","Cargo.toml","Cargo.lock",".cargo","crates",
                           "apps","rust-toolchain.toml","scripts/cli_pair_build.rs"],stdout=subprocess.PIPE) as git:
        subprocess.run(["tar","xf","-","-C",out],stdin=git.stdout,check=True)
        if git.wait():
            raise RuntimeError("source archive failed")
    # Cargo reads the workspace member manifests even for a single selected package.
    for sub in ("src-tauri","native"):
        rel = Path("apps/studio")/sub
        (out/rel).symlink_to(rel.resolve(strict=True),target_is_directory=True)
    if fixture is firecrawl_live:
        routes = [("crates/search/src/providers/firecrawl.rs", b"https://api.firecrawl.dev/v2/search", fixture.ENDPOINT)]
    elif hasattr(fixture, "routes"):
        routes = fixture.routes()
    else:
        routes = [(fixture.SOURCE, fixture.ORIGINAL, fixture.ENDPOINT)]
    for rel, original, endpoint in routes:
        p = out/rel
        raw = p.read_bytes()
        if raw.count(original)!=1 or not endpoint.startswith("http://127.0.0.1:"):
            raise ValueError("unexpected provider route")
        p.write_bytes(raw.replace(original,endpoint.encode()))
    sources = out/"pair.sources"
    sources.write_bytes(subprocess.check_output(["git","ls-tree","-r","-z","--name-only",head,"--",
        "apps/aster","crates","Cargo.toml","Cargo.lock","rust-toolchain.toml",".cargo/config.toml",
        "scripts/cli_pair_build.rs"]))
    env = dict(os.environ,ASTER_CLI_PAIR_SOURCES=str(sources),CARGO_TARGET_DIR=str(out/"target"),CARGO_PROFILE_DEV_DEBUG="0",
               CARGO_INCREMENTAL="0",CARGO_BUILD_JOBS="3")
    subprocess.run(["cargo","build","--offline","--locked","-p","aster-acp","--bin","aster-acp"],
                   cwd=out,env=env,check=True)
    binary = out/"target/debug/aster-acp"
    dump(out/"reference.json",fixture.reference(binary))
    print(binary)


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out",type=Path)
    build(parser.parse_args().out)
