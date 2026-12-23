"""Desktop production browser -> ACP -> native Office tools, with a loopback model."""

import hashlib
import json
import os
import queue
import subprocess
import tempfile
import threading
import time
import traceback
import xml.etree.ElementTree as ET
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlencode, urlsplit

from playwright.sync_api import sync_playwright

NATIVE_WINDOWS = os.name == "nt"
ROOT = Path(__file__).resolve().parent if NATIVE_WINDOWS else Path(__file__).resolve().parents[4]
WEBVIEW = os.environ.get("OFFICE_WEBVIEW2") == "1"
APP = os.environ.get("OFFICE_TEST_APP", "desktop")
assert APP in ("desktop", "work")
HOST = ROOT / f"{APP}.exe" if NATIVE_WINDOWS else ROOT / "apps" / APP / "target/debug/aster-client"
CHAT = os.environ.get("OFFICE_CHAT_LINKS") == "1"
BATCH = CHAT and os.environ.get("OFFICE_BATCH") == "1"
DOCUMENT = CHAT and os.environ.get("OFFICE_DOCUMENT") == "1"
WINDOWS_PREVIEW = os.environ.get("OFFICE_WINDOWS_PREVIEW") == "1"
ACP = ROOT / "aster-acp.exe" if NATIVE_WINDOWS else ROOT / "target/debug/aster-acp"
MODEL = "Qwen4-35B-A3B"
DONE = "文档验证完成"
BOOK = "销售汇总.xlsx"
DOC = "销售 说明.docx" if CHAT else "销售说明.docx"
DECK = "通友科技介绍.pptx" if CHAT else "销售展示.pptx"
FILES = {
    BOOK: dict(sheets=[dict(name="销售", rows=[
        ["合计", 37, 58, 5, {"formula": "SUM(B1:D1)"}],
    ])]),
    DOC: dict(blocks=[dict(type="paragraph", text="销售报告一百件"),
                      dict(type="table", rows=[["产品", "数量"], ["铅笔", "100"]])]),
    DECK: dict(slides=[dict(title="销售概览", body=["本期一百件"]),
                       dict(title="后续工作", body=["核对库存"])]),
}
CALLS = [call for name, data in FILES.items() for call in (
    ("office_file", dict(file_path=name, kind=Path(name).suffix[1:], **data)),
    ("office_read", dict(file_path=name)),
)]


def require(condition, name):
    if not condition:
        raise AssertionError(name)


def chunk(delta, finish=None):
    return dict(id="chatcmpl-office", object="chat.completion.chunk", model=MODEL,
                choices=[dict(index=0, delta=delta, finish_reason=finish)])


class Gateway(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if body.get("stream") and body.get("tools"):
            if body.get("model") != MODEL:
                self.send_error(400)
                return
            tools = {item["function"]["name"] for item in body["tools"]}
            frames = self.server.frames
            index = len(frames)
            print("request", index, "office tools", len(tools & {"office_file", "office_read"}), flush=True)
            frames.append((tools, body["messages"][-1], body["messages"][-2]))
            delta = {"role": "assistant"}
            if index < len(CALLS) and {"office_file", "office_read"} <= tools:
                name, args = CALLS[index]
                function = dict(name=name, arguments=json.dumps(args, ensure_ascii=False))
                delta["tool_calls"] = [dict(index=0, id=f"office{index}", type="function", function=function)]
                finish = "tool_calls"
            elif CHAT and index > len(CALLS):
                prompt = body["messages"][-1]["content"]
                if isinstance(prompt, list):
                    prompt = "".join(part.get("text", "") for part in prompt)
                proposal = json.loads(prompt.split("```json")[1].split("```")[0])
                change, = proposal["changes"]
                targets = json.loads(prompt.split("```json")[0].split("\n", 3)[-1])
                if BATCH or DOCUMENT:
                    edits = {DOC: ("销售报告一百件", "已售出一百件")}
                    if BATCH:
                        edits[DECK] = ("销售概览", "销售概况")
                    proposal["changes"] = []
                    require(all(any(t["label"].startswith(name + " · ") for name in edits)
                                for t in targets), "unexpected scope")
                    for name, (before, after) in edits.items():
                        target, = [t for t in targets if t["label"].startswith(name + " · ") and t["before"] == before]
                        proposal["changes"].append(dict(change, targetId=target["targetId"], after=after))
                else:
                    selection, = targets
                    require(selection["before"] == "销售报告一百件" and
                            selection["targetId"] == change["targetId"], "unexpected selection")
                    change["after"] = "已售出一百件"
                delta["content"] = "```json\n" + json.dumps(proposal, ensure_ascii=False) + "\n```"
                finish = "stop"
            else:
                delta["content"] = DONE
                if CHAT:
                    delta["content"] += " " + "、".join(f"`{name}`" for name in FILES) + " `foo.bar`"
                finish = "stop"
            rows = [chunk(delta), chunk({}, finish)]
            payload = "".join(f"data: {json.dumps(row)}\n\n" for row in rows) + "data: [DONE]\n\n"
            mime = "text/event-stream"
        else:
            message = dict(role="assistant", content="Office verification")
            payload = json.dumps(dict(id="aux", model=MODEL, object="chat.completion",
                                      choices=[dict(index=0, message=message, finish_reason="stop")]))
            mime = "application/json"
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(payload.encode())))
        self.end_headers()
        self.wfile.write(payload.encode())


def verify_files(project, frames):
    require(len(frames) == len(CALLS) + 1, "round count")
    for tools, _, _ in frames:
        require({"office_file", "office_read"} <= tools, "office tools missing")
    receipts = []
    for log in (project / ".aster/sessions").rglob("*.jsonl"):
        for line in log.read_text(encoding="utf-8").splitlines():
            fact = json.loads(line)
            if fact["type"] == "tool.result":
                receipts.append(fact["payload"]["receipt"])
    require(len(receipts) == len(CALLS), "unexpected tool execution")
    for index, (tool, args) in enumerate(CALLS):
        message = frames[index + 1][1]
        require(message["role"] == "tool", "tool result missing")
        call, = frames[index + 1][2]["tool_calls"]
        require(call["function"]["name"] == tool and call["id"] == message["tool_call_id"], "call mismatch")
        receipt = receipts[index]
        require(receipt["identity"]["tool_call_id"] == call["id"], "receipt mismatch")
        require(receipt["outcome"] == "succeeded" and receipt["exit_code"] == 0, "receipt error")
        head, payload = message["content"].split("\n", 1)
        require(head == "Tool exit code: 0", "tool failed")
        # The host may append a verification note after the tool JSON.
        result, _ = json.JSONDecoder().raw_decode(payload)
        filename = args["file_path"]
        artifact = project / filename
        digest = hashlib.sha256(artifact.read_bytes()).hexdigest()
        if tool == "office_file":
            require(result["validated"] and result["bytes"] == artifact.stat().st_size, "size")
            require(result["artifact_relative_path"] == filename, "path")
            require(result["artifact_content_digest"] == digest, "write digest")
        else:
            require(result["source_sha256"] == digest, "read digest")
            contents = [entry["text"] for entry in result["entries"]]
            expected = {BOOK: ["合计", "100"], DOC: ["销售报告一百件", "铅笔"],
                        DECK: ["销售概览", "核对库存"]}
            require(all(text in contents for text in expected[filename]), "readback mismatch")
    for name in FILES:
        file = project / name
        with zipfile.ZipFile(file) as package:
            names = package.namelist()
            require(len(names) == len(set(names)) and package.testzip() is None, "corrupt package")
            require({"[Content_Types].xml", "_rels/.rels"} <= set(names), "missing OPC parts")
            xml = {n: ET.fromstring(package.read(n)) for n in names if n.endswith((".xml", ".rels"))}
        if name == BOOK:
            cells = {x.attrib["r"]: x for x in xml["xl/worksheets/sheet1.xml"].findall(".//{*}c")}
            require(cells["E1"].findtext("{*}f") == "SUM(B1:D1)", "formula")
            require([float(cells[c].findtext("{*}v")) for c in ("B1", "C1", "D1", "E1")]
                    == [37, 58, 5, 100], "cached values")
        if name == DOC:
            values = xml["word/document.xml"].findall(".//{*}t")
            require([v.text for v in values if v.text] == ["销售报告一百件", "产品", "数量", "铅笔", "100"], "Word")
        if name == DECK:
            require(len(xml["ppt/presentation.xml"].findall(".//{*}sldId")) == 2, "slide count")
            for number, expected in enumerate([["销售概览", "本期一百件"], ["后续工作", "核对库存"]], 1):
                spans = xml[f"ppt/slides/slide{number}.xml"].findall(".//{*}t")
                require([v.text for v in spans if v.text] == expected, "slide")
        print("verified", name, file.stat().st_size, flush=True)


def exercise(page, endpoint, project, frames):
    page.route("**/*", lambda route: route.continue_()
               if urlsplit(route.request.url).netloc == endpoint.netloc else route.abort())
    query = urlencode({"agent": "aster", "project": str(project), "lang": "en"})
    page.goto(endpoint._replace(path="/new", query=query).geturl(), wait_until="domcontentloaded")
    page.get_by_text("qwen4 · " + MODEL, exact=True).first.wait_for()
    composer = page.locator("textarea[data-composer]").first
    composer.fill("请使用内置工具生成销售汇总表、文档与演示，再读回检查。")
    page.get_by_role("button", name="Send", exact=True).click()
    answer = page.locator("[data-quote-source][data-find-text]").filter(has_text=DONE).first
    approvals = 0
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline and not answer.is_visible():
        allow = page.get_by_role("button", name="Yes, proceed", exact=True).first
        if allow.is_visible():
            allow.click()
            approvals += 1
        page.wait_for_timeout(200)
    require(answer.is_visible(), "no reply")
    print("one-time approvals", approvals)
    verify_files(project, frames)
    pane = page.locator('[data-workspace-pane="editor"]:visible').first
    page.get_by_role("tab", name=BOOK, exact=True).wait_for()
    pane.locator(".fortune-sheet-canvas").first.wait_for()
    print("auto-edit", BOOK, flush=True)
    cards = page.locator("[data-office-delivery]")
    cards.nth(2).wait_for()
    require(cards.evaluate_all("(nodes) => nodes.map(n => n.dataset.officeDelivery)") == list(FILES), "delivery order")
    if CHAT:
        answer.locator("code").filter(has_text="foo.bar").wait_for()
        require(answer.locator("button.chat-file-ref").count() == 3, "Office references missing")
    # Close the editor, leaving the same sheet open for the preview checks.
    pane.get_by_role("button", name="Close", exact=True).click()
    pane.get_by_text("合计", exact=True).wait_for()
    require(pane.locator("tbody td").all_text_contents() == ["合计", "37", "58", "5", "100"], "cells")
    for name in (DECK, DOC):
        if CHAT:
            answer.locator(f'button.chat-file-ref[title="{name}"]').click()
        else:
            page.locator(f'[data-office-delivery="{name}"]').get_by_role("button", name="Open " + name).click()
        page.get_by_role("tab", name=name, exact=True).wait_for()
        if name == DECK:
            pane.locator("[data-slide-index='0']").first.wait_for()
            if BATCH:
                continue
            pane.get_by_role("button", name="Close", exact=True).click()
            pane.get_by_text("销售概览", exact=True).wait_for()
            pane.get_by_role("button", name="Next", exact=True).click()
            pane.get_by_text("核对库存", exact=True).wait_for()
        else:
            pane.locator(".ProseMirror[contenteditable=true]").first.wait_for()
        print("direct edit", name, flush=True)
    paragraph = pane.locator('[contenteditable="true"] p').filter(has_text="销售报告一百件").first
    expected = "销售报告一百件"
    if BATCH:
        before = {name: (project / name).read_bytes() for name in (DOC, DECK)}
        page.locator("[data-office-batch]").click()
        docs = page.locator("[data-office-batch-doc]")
        require(docs.count() == 2 and docs.evaluate_all("xs => xs.filter(x => x.checked).map(x => x.value)") == [DOC],
                "invalid default scope")
        page.locator(f'[data-office-batch-doc][value="{DECK}"]').check()
        page.locator("[data-office-batch-review]").click()
        pane.locator('textarea[aria-label="Improve with AI"]').wait_for()
        require(len(frames) == len(CALLS) + 1, "early batch send")
        pane.get_by_role("button", name="Send", exact=True).click()
        apply = pane.get_by_role("button", name="Apply all changes (2)", exact=True)
        apply.wait_for()
        apply.click()
        expected = "已售出一百件"
        paragraph = pane.locator('[contenteditable="true"] p').filter(has_text=expected).first
        paragraph.wait_for()
        require(all((project / name).read_bytes() == data for name, data in before.items()), "early batch save")
        page.get_by_role("tab", name=DECK, exact=True).click()
        pane.get_by_role("button", name="Save", exact=True).click()
        pane.get_by_role("button", name="Close", exact=True).click()
        pane.get_by_text("销售概况", exact=True).wait_for()
        with zipfile.ZipFile(project / DECK) as package:
            slide = ET.fromstring(package.read("ppt/slides/slide1.xml"))
            require("销售概况" in "".join(slide.itertext()), "saved slide content")
        pane.get_by_role("button", name="Next", exact=True).click()
        page.get_by_role("tab", name=DOC, exact=True).click()
        print("Batch review and slide save verified", flush=True)
    elif CHAT:
        before = (project / DOC).read_bytes()
        if not DOCUMENT:
            paragraph.click()
            paragraph.select_text()
            page.locator('[data-office-selection-tools="word"]').first.wait_for()
        context = page.locator("[data-office-context]")
        context.get_by_text(DOC, exact=True).wait_for()
        instruction = "精简全文，保留数量。" if DOCUMENT else "精简选区，保留数量。"
        composer.fill(instruction)
        context.get_by_role("button", name="Review edit", exact=True).click()
        panel = pane.locator('textarea[aria-label="Improve with AI"]')
        panel.wait_for()
        require(panel.input_value() == instruction and len(frames) == len(CALLS) + 1, "review before send")
        pane.get_by_role("button", name="Send", exact=True).click()
        apply = pane.get_by_role("button", name="Use suggestion", exact=True)
        apply.wait_for()
        original = paragraph.evaluate("""node => {
            const copy = node.cloneNode(true);
            copy.querySelectorAll('.ProseMirror-widget').forEach(widget => widget.remove());
            return copy.textContent;
        }""")
        require(original == expected and (project / DOC).read_bytes() == before, "premature write")
        apply.click()
        expected = "已售出一百件"
        paragraph = pane.locator('[contenteditable="true"] p').filter(has_text=expected).first
        paragraph.wait_for()
    paragraph.click()
    page.keyboard.press("End" if WEBVIEW else "Meta+ArrowRight")
    page.keyboard.insert_text("已核对")
    page.get_by_role("tab", name=DECK, exact=True).click()
    pane.get_by_text("核对库存", exact=True).wait_for()
    page.get_by_role("tab", name=DOC, exact=True).click()
    pane.locator('[contenteditable="true"] p').filter(has_text=expected + "已核对").first.wait_for()
    pane.get_by_role("button", name="Save", exact=True).click()
    pane.get_by_role("button", name="Close", exact=True).click()
    pane.get_by_text(expected + "已核对", exact=True).wait_for()
    pane.get_by_text("铅笔", exact=True).wait_for()
    with zipfile.ZipFile(project / DOC) as package:
        document = ET.fromstring(package.read("word/document.xml"))
        require(expected + "已核对" in "".join(document.itertext()), "saved Word content")
    print("Word edit and save verified")


def run(root, gateway):
    project = root / "项目 396"
    project.mkdir()
    profile = root / (".towork" if APP == "work" else ".aster")
    profile.mkdir()
    acl = profile / "config.acl"
    acl.write_text(f'''default_model = "qwen4/{MODEL}"
import_accounts = []
project_doc_max_bytes = 0
providers "qwen4" {{
  protocol = "openai"
  base_url = "http://127.0.0.1:{gateway.server_port}/v1"
  api_key = "synthetic"
  models "{MODEL}" {{}}
}}
''', encoding="utf-8")
    env = dict(PATH=f"{ACP.parent}:/usr/bin:/bin", HOME=str(root), ASTER_CONFIG=str(acl),
               ASTER_HOME=str(profile / "client"), ASTER_STATE_HOME=str(root / "state"),
               ASTER_DEFAULT_MODEL=f"qwen4/{MODEL}", LANG="en_US.UTF-8", TMPDIR=str(root))
    if NATIVE_WINDOWS:
        require(WEBVIEW and ACP.is_file(), "expected native ACP and WebView2")
        system = Path(os.environ["SystemRoot"])
        env.update(SystemRoot=str(system), USERPROFILE=str(root), APPDATA=str(root / "Roaming"),
                   LOCALAPPDATA=str(root / "Local"), TEMP=str(root), TMP=str(root),
                   PATH=os.pathsep.join(map(str, [ACP.parent, system / "System32", system])),
                   PATHEXT=".COM;.EXE;.BAT;.CMD")
    if os.environ.get("OFFICE_RENDERER_DIST"):
        env["ASTER_WEB_DIR"] = os.environ["OFFICE_RENDERER_DIST"]
    if APP == "work":
        env["TOWORK_HOME"] = env.pop("ASTER_HOME")
    with sync_playwright() as pw, subprocess.Popen(
        [HOST, "serve", "--port", "19403" if WEBVIEW and not NATIVE_WINDOWS else "0"], env=env, cwd=project,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ) as process:
        try:
            # Windows select() accepts sockets only. Bound the pipe read on both hosts.
            ready = queue.Queue()
            threading.Thread(target=lambda: ready.put(process.stdout.readline(1024)), daemon=True).start()
            url = urlsplit(ready.get(timeout=30).decode().strip())
            require(url.hostname == "127.0.0.1" and url.fragment.startswith("token="), "login")
            browser = pw.chromium.connect_over_cdp("http://127.0.0.1:19386") if WEBVIEW else pw.chromium.launch(headless=True)
            try:
                page = browser.contexts[0].pages[0] if WEBVIEW else browser.new_page(locale="en-US", service_workers="block",
                                        viewport={"width": 1480, "height": 950})
                page.set_default_timeout(12000)
                if WINDOWS_PREVIEW:
                    page.add_init_script('window.__ASTER_DESKTOP__ = {platform: "windows", chrome: "custom"}')
                exercise(page, url, project, gateway.frames)
            finally:
                if not WEBVIEW:
                    browser.close()
        finally:
            process.terminate()
            process.wait(timeout=15)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=ROOT if NATIVE_WINDOWS else None) as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Gateway) as gateway:
        gateway.frames = []
        threading.Thread(target=gateway.serve_forever, daemon=True).start()
        try:
            run(Path(tmp).resolve(), gateway)
        except AssertionError:
            raise
        except Exception as error:
            # Browser errors may include a URL fragment carrying a local login token.
            line = next(f.lineno for f in reversed(traceback.extract_tb(error.__traceback__)) if f.filename == __file__)
            raise SystemExit(f"Office E2E failed ({type(error).__name__} at line {line})") from None
        finally:
            gateway.shutdown()
