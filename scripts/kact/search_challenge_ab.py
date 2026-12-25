"""Offline differential checks of interactive challenge classification only."""
import argparse
import json
from pathlib import Path
import subprocess

from candidate import dump
from toolchain import ROOT, EXE, install, sha


ADAPTERS = ROOT / "k/verification/search_challenge"
COMMON = [
    '<script src="https://challenges.cloudflare.com/a"></script>',
    '<iframe src="https://challenges.cloudflare.com/"></iframe>',
    '<form action="/cdn-cgi/challenge-platform/check"></form>',
    '<div class="box cf-turnstile"></div>', '<input name="cf-turnstile-response">',
    '<div id="cf-chl-test"></div>',
]
BRAVE = ['<title>Captcha - Brave</title>', '<div class="captcha-wrapper"></div>',
         '<form action="/challenge"></form>', '<iframe src="/captcha"></iframe>',
         '<div data-testid="captcha-bar"></div>', '<script>schedule a captcha</script>',
         '<script>page:"/captcha"</script>']
MARKERS = {
    "ddg": ['<form id="challenge-form"></form>', '<div data-testid="anomaly-modal"></div>',
            '<form action="/anomaly.js"></form>'],
    "brave": BRAVE, "brave_browser": BRAVE,
    "g": ['<a href="/sorry/">x</a>', '<form action="/sorry/"></form>',
          '<iframe src="/recaptcha"></iframe>', '<script src="/recaptcha"></script>',
          '<form action="/consent"></form>'],
    "bing_browser": ['<div id="b_captcha"></div>', '<div class="b_captcha"></div>',
                     '<form action="/captcha"></form>', '<iframe src="/captcha"></iframe>'],
    "baidu": ['<script src="/mkdjump"></script>', '<a href="/captcha/">x</a>',
              '<iframe src="/captcha/"></iframe>', '<form action="/captcha/"></form>'],
    "so360": ['<form action="/verify"></form>', '<iframe src="/captcha"></iframe>',
              '<script src="/captcha"></script>'],
    "sogou": ['<div id="seccodeForm"></div>', '<script src="/antispider"></script>'],
}
CARD = '<div class="result snippet" data-type="web"><a class="result__a" href="https://example.org/">Card</a></div>'


def corpus():
    for engine, markers in MARKERS.items():
        for marker in COMMON + markers:
            for html in (marker, CARD+marker, marker+CARD, marker.split(">", 1)[0].replace('"', "'")+">"+marker.split(">", 1)[1]+'No results found'):
                yield dict(engine=engine, html=html), True
        # Rust checks a literal double-quoted page marker in script text.
        # Vary attribute quotes only, and retain the single-quoted script as a negative.
        if engine in ("brave", "brave_browser"):
            yield dict(engine=engine, html="<script>page:'/captcha'</script>No results found"), False
        for html in (CARD, 'no results found', '<!-- <form id="challenge-form"> -->',
                     '<script>let a = \'<div class="cf-turnstile">\';</script>',
                     '<div class="prefix-cf-turnstile">challenge captcha</div>',
                     '<a href="https://example.org/">captcha</a>'):
            yield dict(engine=engine, html=html), False


def build(anchor, out):
    # The default SDK anchor excludes the Google and Baidu parsers.
    # Require an isolated headless search build for the reference driver.
    deps = anchor.parent / "deps"
    lib, = deps.glob("libaster_search-*.rlib")
    serde, = deps.glob("libserde_json-*.rlib")
    fp = anchor.parent/".fingerprint"/lib.stem.replace("libaster_search-", "aster-search-")
    info = json.loads((fp/"lib-aster_search.json").read_bytes())
    if sha(lib) != sha(anchor) or "headless" not in json.loads(info["features"]):
        raise ValueError("expected headless aster-search library")
    options = ["rustc", "--edition=2021", "-C", "debuginfo=0", "-L", "dependency="+str(deps),
               "--extern", "serde_json="+str(serde)]
    binaries = {a: out/(a+EXE) for a in "AB"}
    subprocess.run([*options, "--extern", "aster_search="+str(lib), ADAPTERS/"reference.rs",
                    "-o", binaries["A"]], cwd=ROOT, check=True)
    compiler = install()
    subprocess.run([compiler, "lock", "--locked", "--offline"], cwd=ROOT/"k", check=True)
    subprocess.run([compiler, "build", "verification/search_challenge/main.k", "--offline",
                    "-o", binaries["B"]], cwd=ROOT/"k", check=True)
    return binaries, dict(library=sha(lib), compiler=sha(compiler), anchor=sha(anchor))


def run(anchor, out):
    out.mkdir(parents=True)
    sources = [Path(__file__).resolve(), ADAPTERS/"main.k", ADAPTERS/"reference.rs", ROOT/"k/k.lock",
               *sorted((ROOT/"k/packages/aster_web").glob("*.k"))]
    pins = {str(p.relative_to(ROOT)): sha(p) for p in sources}
    binaries, build_info = build(anchor, out)
    inputs = list(corpus())
    data = "".join(json.dumps(r)+"\n" for r, _ in inputs).encode()
    answers = {a: subprocess.check_output([b], input=data, timeout=60).splitlines() for a,b in binaries.items()}
    rows = []
    for (r, expected), a, b in zip(inputs, answers["A"], answers["B"], strict=True):
        if a not in (b"true", b"false") or b not in (b"true", b"false"):
            raise ValueError("invalid parser response")
        rows.append(dict(**r, expected=expected, A=json.loads(a), B=json.loads(b)))
    if any(sha(ROOT/k) != v for k,v in pins.items()):
        raise ValueError("changed sources")
    dump(out/"trials.json", rows)
    matched = sum(r["expected"] == r["A"] == r["B"] for r in rows)
    dump(out/"report.json", dict(schema="aster.k.search-challenge.v1", offline=True,
         release_eligible=False, sources=pins, build=build_info, arms={k:sha(p) for k,p in binaries.items()},
         trials=sha(out/"trials.json"), total=len(rows), matched=matched))
    print("Challenge classifications", matched, "/", len(rows))
    if matched != len(rows):
        raise SystemExit(1)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--anchor", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    run(args.anchor.resolve(strict=True), args.out.resolve())
