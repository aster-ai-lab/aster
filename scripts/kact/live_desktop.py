"""Exercise Desktop's actual web build and aster-client host against a real ACP.

Playwright drives only the isolated loopback origin. No mock transport, page
injection, screenshots, raw frames, account home or user threads are used.
This runner tests the web/host path and does not claim native Tauri coverage.
"""
import argparse
from collections import Counter
import contextlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import subprocess
import tempfile
import time
from urllib.parse import urlencode, urlsplit, urlunsplit

from playwright.sync_api import sync_playwright

import kimi
from candidate import dump
from live_cli import answer_digests, metered, require, stop_client, verify_child
from paired_run import now, ms, utc
from paired_tasks import tasks, grade, fingerprint
from toolchain import ROOT, sha, EXE


class Monitor:
    def __init__(self, row):
        row.update(methods=Counter(), events=Counter(), items=Counter(), tool_kind=Counter(),
                   rpc_errors=0, frame_errors=0, page_errors=0, loaded=False, child_verified=False, sequences=0)
        self.row = row
        self.sequence = {}
        self.message_id = None
        self.message = None

    def watch(self, ws):
        ws.on("framesent", lambda data: self.frame(data, True))
        ws.on("framereceived", lambda data: self.frame(data, False))

    def frame(self, data, sent):
        row = self.row
        try:
            msg = json.loads(data)
            if sent:
                name = msg.get("method", "")
                if re.fullmatch(r"[A-Za-z.]{1,64}", name):
                    row["methods"][name] += 1
                return
            if msg.get("error"):
                row["rpc_errors"] += 1
            name = msg.get("event", "")
            if re.fullmatch(r"[A-Za-z.]{1,64}", name):
                row["events"][name] += 1
            if name != "thread.event":
                return
            data = msg["data"]
            seq = data["seq"]
            key = data["threadId"]
            if key in self.sequence and seq != self.sequence[key] + 1:
                row["sequences"] += 1
            self.sequence[key] = seq
            event = data["event"]
            item = event.get("item", {})
            kind = item.get("type") or event["type"]
            # Follow the same added/updated item and streamed deltas as
            # the client store. Persist only hashes and grading outcomes.
            if kind == "agent_message" and event["type"] in ("item_added", "item_updated"):
                self.message_id = item["id"]
                self.message = item["text"]
            elif (event["type"] == "text_delta" and self.message_id is not None
                  and event["itemId"] == self.message_id):
                self.message += event["delta"]
            if re.fullmatch(r"[a-z_]{1,50}", kind):
                row["items"][kind] += 1
            if kind == "tool_call" and item.get("status") == "completed":
                category = item.get("kind")
                if isinstance(category, str) and re.fullmatch(r"[a-z_]{1,30}", category):
                    row["tool_kind"][category] += 1
        except (ValueError, KeyError, AttributeError, TypeError):
            row["frame_errors"] += 1


@contextlib.contextmanager
def served(host, agent, root, work, env, row, prompt, app="desktop"):
    profile = Path(env["ASTER_HOME"])
    profile.mkdir(mode=0o700, exist_ok=True)
    env.update(PATH=os.pathsep.join([str(agent.parent), "/usr/bin", "/bin"]), ASTER_HOME=str(profile / "client"))
    if "aster-desktop-host" in Path(host).name:
        env["ASTER_WEB_ROOT"] = str(ROOT / "apps" / app / "apps/web/dist")
        env["ASTER_DESKTOP_PRODUCT"] = "ToWork" if app == "work" else "Aster"
        env["ASTER_DESKTOP_STATE"] = str(profile / "client")
        env["ASTER_ACP_BIN"] = str(agent)
    with metered(root, env, row, prompt) as (settings, meter):
        acl = profile / "config.acl"
        shutil.copy2(settings["ASTER_CONFIG"], acl)
        proc = subprocess.Popen([host, "serve", "--port", "0"], cwd=work, env=settings, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, start_new_session=True)
        try:
            require(select.select([proc.stdout], [], [], 30)[0], "host_not_ready")
            endpoint = urlsplit(proc.stdout.readline(8192).decode().strip())
            require(endpoint.scheme == "http" and endpoint.hostname in ("127.0.0.1", "localhost", "::1")
                    and endpoint.port and endpoint.fragment and not endpoint.username, "bad_host_origin")
            yield endpoint, proc, meter
        finally:
            stop_client(proc)
            proc.stdout.close()
            row["host_exit"] = proc.returncode
            acl.unlink()


def operate(browser, endpoint, proc, agent, work, task, row, meter, view, reload_page=True):
    monitor = Monitor(row)
    width, height = view
    page = browser.new_page(viewport={"width": width, "height": height}, locale="en-US",
                            service_workers="block")
    try:
        page.route("**/*", lambda route: route.continue_() if urlsplit(route.request.url).netloc == endpoint.netloc
                   else route.abort())
        page.on("websocket", monitor.watch)
        page.on("pageerror", lambda _: row.update(page_errors=row["page_errors"] + 1))
        query = dict(agent="aster", lang="en")
        if task["files"]:
            query["project"] = str(work)
        page.goto(urlunsplit(endpoint._replace(path="/new", query=urlencode(query))), wait_until="domcontentloaded")
        composer = page.locator("textarea[data-composer]").first
        page.get_by_text("kimi-03 · k3.2-flash", exact=True).first.wait_for(timeout=20000)
        composer.fill(task["prompt"], timeout=15000)
        row["loaded"] = True
        start = now()
        page.get_by_role("button", name="Send", exact=True).click(timeout=15000)
        answer = page.locator("[data-quote-source][data-find-text]").last
        deadline = time.monotonic() + 105
        while time.monotonic() < deadline and proc.poll() is None:
            page.wait_for_timeout(150)
            if ms(start) > 5000 and not row["methods"]["threads.start"]:
                break
            if not row["child_verified"] and row["methods"]["threads.start"]:
                row["child_verified"] = verify_child(proc.pid, agent)
            if row["events"]["thread.completed"] and answer.is_visible():
                break
            if ms(start) > 15000 and (row["rpc_errors"] or row["events"]["thread.completed"]):
                break
        row["visible_ms"] = ms(start)
        require(row["methods"]["threads.start"] == 1 and row["methods"]["threads.open"] >= 1, "thread_not_started")
        require(row["child_verified"], "wrong_companion")
        require(row["events"]["thread.completed"] == 1 and answer.is_visible(), "missing_reply")
        visible = answer.inner_text().strip()
        row.update(answer_digests(visible))
        row["rendered_sha256"] = kimi.digest(visible.encode())
        row.update(grade(task, visible, row["tool_kind"]["read"] > 0))
        if monitor.message is not None:
            source = monitor.message.strip()
            source_hashes = answer_digests(source)
            row.update(source_sha256=source_hashes["answer_sha256"],
                       source_compact_sha256=source_hashes["compact_sha256"],
                       source_raw_sha256=kimi.digest(source.encode()),
                       source_correct=grade(task, source, row["tool_kind"]["read"] > 0)["correct"],
                       source_matches_display=source == visible,
                       rendered_as_list=answer.locator("li").count() > 0)
        require(monitor.message is not None, "missing_message_source")
        if reload_page:
            require(urlsplit(page.url).path.startswith("/t/"), "no_thread_route")
            page.reload(wait_until="domcontentloaded")
            answer.wait_for(state="visible", timeout=15000)
            row["reload"] = answer.inner_text().strip() == visible and row["methods"]["threads.open"] >= 2
            require(row["reload"], "reload_changed_message")
        require(not row["page_errors"] and not row["frame_errors"] and not row["rpc_errors"], "renderer_error")
        require(row["correct"], "wrong_visible_answer")
        limit = time.monotonic() + 5
        while time.monotonic() < limit:
            page.wait_for_timeout(200)
            with meter.lock:
                if all("model_ms" in item for item in meter.rows):
                    break
    finally:
        page.context.close()


def run(browser, host, source, digest, task, row, size, app="desktop"):
    with tempfile.TemporaryDirectory(prefix="aster-desktop-") as tmp:
        root = Path(tmp).resolve()
        work, env = kimi.isolated(root)
        for name, content in task["files"].items():
            path = work / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
        agent = root / "bin" / ("aster-acp" + EXE)
        agent.parent.mkdir()
        shutil.copy2(source, agent)
        require(sha(agent) == digest, "changed_acp")
        with served(host, agent, root, work, env, row, task["prompt"], app=app) as (endpoint, process, meter):
            operate(browser, endpoint, process, agent, work, task, row, meter, size)
        require(all((work / path).read_text(encoding="utf-8") == content
                    for path, content in task["files"].items()), "input_changed")
        require(sha(agent) == digest, "mutated_acp")


def main():
    if os.name != "posix":
        raise SystemExit("Desktop executable lineage checks require a POSIX host")
    pool = {x["id"]: x for x in tasks()}
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--arm", nargs=2, action="append", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--cases", nargs="+", default=["python-01", "read_file-01"])
    parser.add_argument("--app", choices=("desktop", "work"), default="desktop")
    parser.add_argument("--view", nargs=2, type=int, default=[1320, 850])
    args = parser.parse_args()
    if len(set(args.cases)) != len(args.cases) or not set(args.cases) <= pool.keys():
        parser.error("Use distinct challenge IDs from paired_tasks.py")
    host = args.host.resolve(strict=True)
    arms = {a: Path(path).resolve(strict=True) for a, path in args.arm}
    hashes = {a: sha(path) for a, path in arms.items()}
    require(len(set(hashes.values())) == len(args.arm), "duplicate_arm")
    args.out.mkdir(parents=True)
    report = dict(model=kimi.spec(), host=sha(host), arms=hashes, suite_sha256=fingerprint(), view=args.view,
                  scope="desktop_web_with_real_host", release_eligible=False, rows=[])
    with sync_playwright() as pw:
        browser = pw.chromium.launch(headless=True, args=["--disable-background-networking", "--disable-sync",
                                                         "--disable-component-update", "--no-first-run"])
        report["chromium"] = browser.version
        try:
            for index, name in enumerate(args.cases):
                for arm in (list(arms) if index % 2 == 0 else reversed(arms)):
                    row = dict(arm=arm, case=name, utc=utc(), ok=False)
                    report["rows"].append(row)
                    try:
                        run(browser, host, arms[arm], hashes[arm], pool[name], row, args.view, app=args.app)
                        row["ok"] = True
                    except Exception as error:
                        code = str(error)
                        row["failure"] = code if type(error) is ValueError and code.isidentifier() else type(error).__name__
                    print(name, arm, row["ok"], row.get("failure", ""), row.get("visible_ms"), flush=True)
                    dump(args.out / "report.json", report)
        finally:
            browser.close()
    require(report["host"] == sha(host) and hashes == {a: sha(p) for a, p in arms.items()}, "changed_executable")
    if not all(row["ok"] for row in report["rows"]):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
