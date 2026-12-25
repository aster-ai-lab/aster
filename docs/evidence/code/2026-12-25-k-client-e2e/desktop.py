"""Run the existing isolated Desktop scenarios with an explicit local ACP."""
import os
from pathlib import Path
import subprocess
import sys
import time

root = Path(__file__).resolve().parents[4]
fixtures = root / "docs/evidence/desktop"
paths = {
    "models": "2026-12-23-e2e-models/browser.py",
    "office": "2026-12-23-e2e-office/office_e2e.py",
    "forms": "2026-12-23-cross-client-forms/run.py",
    "mcp": "2026-12-24-issue-e2e/mcp.py",
}
if sys.argv[1] in paths:
    path = fixtures / paths[sys.argv.pop(1)]
    sys.argv[0] = str(path)
    sys.path.insert(0, str(path.parent))
    source = path.read_text(encoding="utf-8")
    old = 'ROOT / "target/debug/aster-acp"' if path.name == "office_e2e.py" else 'Path("target/debug/aster-acp")'
    assert source.count(old) == 1
    source = source.replace(old, f'Path({os.environ["TEST_ACP"]!r})')
    if path.name == "mcp.py" and os.environ.get("TEST_CONFIRM", "1") == "1":
        wait = '        page.get_by_text("已完成检索",exact=True).first.wait_for(timeout=30000)'
        assert source.count(wait) == 1
        source = source.replace(wait, '        page.get_by_role("button",name="Yes, proceed").first.click(timeout=15000)\n' + wait)
    exec(compile(source, str(path), "exec"), {"__name__": "__main__", "__file__": str(path)})
    sys.exit()

out = Path(sys.argv[1]).resolve()
acp = Path(sys.argv[2]).resolve(strict=True)
os.chdir(root)
out.mkdir(parents=True, exist_ok=True)
driver = [sys.executable, "-Bu", str(Path(__file__).resolve())]
failed = 0


def run(name, command, **env):
    global failed
    start = time.monotonic()
    with (out / f"{app}-{name}.log").open("xb") as log:
        result = subprocess.run(command, env=dict(os.environ, TEST_ACP=str(acp), **env),
                                stdout=log, stderr=subprocess.STDOUT)
    print(app, name, result.returncode, round(time.monotonic() - start, 2), flush=True)
    failed += result.returncode != 0


for app in ["desktop", "work"]:
    host = root / "apps" / app / "target/debug/aster-client"
    if "models" in sys.argv[3:]:
        options = ["--reject " + str(i) for i in (402, 403, 400, 401, 404, 413, 422, 429, 503)]
        options += ["--transient 429", "--transient 503", "--single-retry", "--notice empty",
                    "--notice diagnostic", "--notice protocol", "--queue control", "--queue revoke", ""]
        for option in options:
            run(option[2:].replace(" ", "-") or "branches", driver + ["models", "--app", app] + option.split())
    if "office" in sys.argv[3:]:
        for mode in ("DOCUMENT", "BATCH", "LINKS", "TOOLS"):
            run(mode.lower(), driver + ["office"], OFFICE_TEST_APP=app,
                OFFICE_CHAT_LINKS=str(int(mode != "TOOLS")), OFFICE_BATCH=str(int(mode == "BATCH")),
                OFFICE_DOCUMENT=str(int(mode == "DOCUMENT")))
    if "interaction" in sys.argv[3:]:
        run("forms", driver + ["forms", app])
        run("mcp", driver + ["mcp", app])
        run("interaction", [sys.executable, "-Bu", fixtures / "2026-12-23-e2e-interaction/run.py", host, acp])
        run("service", ["node", fixtures / "2026-12-24-issue-e2e/service.mjs", host, acp])
        run("queue", ["node", fixtures / "2026-12-23-412-client/client.mjs", host, acp, "--service"])
sys.exit(bool(failed))
