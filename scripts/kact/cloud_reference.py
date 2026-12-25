"""Two endpoint substitutions in one archived Rust reference build."""
import argparse
import hashlib
from pathlib import Path
import sys

from live_cli import require
from toolchain import sha

PROVIDERS = {
    "aliyun": b"https://cloud-iqs.aliyuncs.com/search/unified",
    "tencent": b"https://api.wsa.cloud.tencent.com/SearchPro",
}
PORT = 48935


def endpoint(name):
    return f"http://127.0.0.1:{PORT}/{name}"


def routes():
    return [(Path("crates/search/src/providers")/(name+".rs"), original, endpoint(name))
            for name, original in PROVIDERS.items()]


def reference(binary):
    root = binary.parents[2]
    data = binary.read_bytes()
    records = []
    for rel, original, local in routes():
        raw = rel.read_bytes()
        require(raw.count(original)==1 and (root/rel).read_bytes()==raw.replace(original,local.encode()),
                "reference_source")
        require(local.encode() in data and original not in data, "reference_binary")
        records.append(dict(source=str(rel),original=hashlib.sha256(raw).hexdigest(),patched=sha(root/rel),
                            endpoint=local))
    return dict(head=(root/"head").read_text().strip(),binary=sha(binary),routes=records)


if __name__ == "__main__":
    from firecrawl_reference import build
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out",type=Path)
    build(parser.parse_args().out,sys.modules[__name__])
