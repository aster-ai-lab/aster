"""Check that a delayed model selection cannot dispatch a paused retry to the old provider."""
import argparse
import os
from pathlib import Path
import runpy
import sys
import tempfile
from unittest.mock import patch

from playwright.sync_api import Browser

from candidate import dump
from live_cli import identity, require
from toolchain import ROOT, sha

DRIVER = ROOT / "docs/evidence/code/2026-12-25-k-client-e2e/desktop.py"
PREFIX = "model-switch-test:"
# Delay the outgoing selection. The real renderer, host and ACP still handle
# every request and response, including the queued retry.
PROBE = """
(() => {
  const send = WebSocket.prototype.send;
  WebSocket.prototype.send = function(data) {
    const request = JSON.parse(data);
    if (request.method === "threads.setOption" && request.params.value === "mock/flash") {
      console.info("model-switch-test:held");
      const observe = event => {
        const reply = JSON.parse(event.data);
        if (reply.id !== request.id) return;
        this.removeEventListener("message", observe);
        console.info(reply.error ? "model-switch-test:rejected" : "model-switch-test:confirmed");
      };
      this.addEventListener("message", observe);
      setTimeout(() => {
        const guarded = document.querySelector('button[aria-label="继续发送"]:disabled')
          && document.querySelector('button[aria-label="发送"]:disabled')
          && document.querySelector('textarea[data-composer]')?.value === "separate draft";
        console.info(guarded ? "model-switch-test:guarded" : "model-switch-test:unsafe");
        console.info("model-switch-test:released");
        send.call(this, data);
      }, 850);
      return;
    }
    if (request.method === "threads.updateQueue" && request.params.action.type === "pause"
        && request.params.action.paused === false) {
      console.info("model-switch-test:resume");
    }
    send.call(this, data);
  };
})();
"""


def run(app):
    events = []
    create = Browser.new_context

    def record(message):
        if message.text.startswith(PREFIX):
            events.append(message.text[len(PREFIX):])
            print(app, events[-1], flush=True)

    def instrument(browser, **options):
        context = create(browser, **options)
        context.on("page", lambda page: page.on("console", record))
        context.add_init_script(PROBE)
        return context

    host = ROOT / "apps" / app / "target/debug/aster-client"
    before = sha(host)
    argv = [str(DRIVER), "models", "--app", app, "--notice", "protocol"]
    with patch.object(sys, "argv", argv), patch.object(sys, "path", list(sys.path)), \
            patch.object(Browser, "new_context", instrument):
        try:
            runpy.run_path(str(DRIVER), run_name="__main__")
        except SystemExit as exit_status:
            require(exit_status.code in (0, None), "model retry fixture failed")
    require(events == ["held", "guarded", "released", "confirmed", "resume"],
            f"{app} unsafe model transition {events}")
    require(before == sha(host), "host changed")
    return dict(app=app, host=before, events=events)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    pair = args.pair.resolve(strict=True)
    before = identity(pair / "aster")
    temp = ROOT / ".orchestra/tmp"
    temp.mkdir(parents=True, exist_ok=True)
    with patch.object(tempfile, "tempdir", str(temp)), patch.dict(os.environ, TEST_ACP=str(pair / "aster-acp")):
        rows = [run(app) for app in ("desktop", "work")]
    require(before == identity(pair / "aster"), "pair changed")
    dump(args.out, dict(pair=before, results=rows, release_eligible=False))


if __name__ == "__main__":
    main()
