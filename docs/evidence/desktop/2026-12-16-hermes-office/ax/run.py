"""Run from the repository root after building Desktop. Requires macOS and Chinese locale."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import sys
from fixtures import prepare

root = Path.cwd()
src = Path(__file__).resolve().parent
target = root / "apps/desktop/target"
out = Path(tempfile.mkdtemp(prefix="office-ax-", dir=target))
print(out)
os.chdir(out)
prepare(root)
subprocess.run(["swiftc", src / "AXAster.swift", "-o", "AXAster"], check=True)
ad = os.environ.get("AGENT_DESKTOP", "agent-desktop")
proc = subprocess.Popen(["node", src / "scenario.cjs", target / "release/bundle/macos/Aster.app/Contents/MacOS/aster-acp",
                         target / "debug/aster-client"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def query(cmd):
    print(cmd, file=proc.stdin, flush=True)
    value = proc.stdout.readline().strip()
    assert value and value != "ACTIVATED", value
    return value


def agent(*args):
    for _ in range(4):
        res = json.loads(subprocess.run([ad, *args], stdout=subprocess.PIPE).stdout)
        if res["ok"] or args[0] not in ("snapshot", "list-windows") or res["error"]["code"] != "TIMEOUT":
            break
        time.sleep(1)
    assert res["ok"], res.get("error")
    return res["data"]


def nodes(tree):
    yield tree
    for child in tree.get("children", []):
        yield from nodes(child)


def wait(expr):
    for _ in range(80):
        if query("(()=>{const a=document.querySelector('[data-workspace-pane=editor]:not(.hidden)');return (" +
                 expr + ")?'yes':'no'})()") == "yes":
            return
        time.sleep(.25)
    raise AssertionError((expr, query("document.body.innerText.split('\\n').slice(-18).join('|')")))


def snapshot(key):
    for attempt in range(6):
        data = agent("snapshot", "--window-id", wid, "--max-depth", "45", "--compact", "--timeout-ms", "95000")
        if data["complete"] and any(n.get("role") == "webarea" for n in nodes(data["tree"])):
            Path(key+".json").write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
            return list(nodes(data["tree"]))
        print("AX incomplete",key,attempt, list(data.keys()), data.get("warnings"))
        time.sleep(1.5)
    raise AssertionError("AX snapshot incomplete")


def step(key, name, text, expr="true", role="button"):
    global state
    hits = [n for n in state if n.get("role")==role and n.get("name")==name and n.get("ref_id")]
    assert len(hits)==1, (key, name, [(n["role"], n.get("name")) for n in state if n.get("ref_id")])
    action = agent("click", "--timeout-ms", "60000", hits[0]["ref_id"])
    assert all(s["mechanism"]=="semantic_api" and s["outcome"]=="succeeded" for s in action["steps"])
    assert any(s["label"]=="AXPress" for s in action["steps"])
    Path(key+"-action.json").write_text(json.dumps(action), encoding="utf-8")
    wait(expr)
    query("(()=>{document.querySelector('[data-right-drawer]')?.getAnimations().forEach(x=>x.finish());return 'ready'})()")
    time.sleep(.4)
    state = snapshot(key)
    assert text in json.dumps(state, ensure_ascii=False), (key,text)
    assert not next(w for w in agent("list-windows","--app","AXAster") if w["id"]==wid)["is_focused"]
    agent("screenshot","--window-id",wid,key+".png")
    assert query("snap-"+key)=="SAVED"
    assert Path("snap-"+key+".pdf").stat().st_size > 1000
    print("PASS", key, name, text)


try:
    row = proc.stdout.readline().strip()
    assert row.isdigit(), row
    wid = "w-"+row
    wait("document.querySelector('textarea[data-composer]') && document.body.innerText.includes('快速对话')")
    print("locale", query("navigator.language"))
    query("""(()=>{const el=document.querySelector('textarea[data-composer]');Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype,'value').set.call(el,'test-message-1');el.dispatchEvent(new Event('input',{bubbles:true}));return el.value})()""")
    time.sleep(.8)
    state = snapshot("draft")
    step("01","发送","reply-1","document.body.innerText.includes('large.xlsx')")
    step("02","report.docx","Formatted report","a?.innerText.includes('满江红') && a.querySelectorAll('article td').length===2")
    step("03","sheet.xlsx","General numeric","a?.querySelector('tbody td:nth-of-type(4)')?.textContent==='General numeric' && a.innerText.includes('12000')")
    if "--tabs" not in sys.argv:
        detail = "a?.querySelector('tbody td:nth-of-type(3)')?.textContent==='00123' && a.querySelector('tbody th').textContent==='3'"
        step("04","ledger.xlsx","00123",detail)
        if "--overflow" not in sys.argv:
            step("05","汇总","123","a?.querySelector('tbody td')?.textContent==='123'","switch")
            step("06","空表","没有可预览的内容","a?.innerText.includes('没有可预览的内容')","switch")
            step("07","明细","00123",detail,"switch")
        first = """a?.innerText.includes('First slide') && a.innerText.includes('第 1 张，共 2 张') && a.querySelector('[aria-label="上一页"]').disabled"""
        step("08","deck.pptx","First slide",first)
        if "--overflow" not in sys.argv:
            step("09","下一页","Second slide","""a?.innerText.includes('Second slide') && a.innerText.includes('第 2 张，共 2 张') && a.querySelector('[aria-label="下一页"]').disabled""")
            step("10","上一页","First slide",first)
        step("11","broken.docx","无法预览此文档","a?.innerText.includes('无法预览此文档')")
        if "--overflow" not in sys.argv:
            assert query("repair")=="changed"
            step("12","重试","Formatted report","a?.innerText.includes('Formatted report') && !a.querySelector('[role=alert]')")
        step("13","large.xlsx","文档过大","a?.innerText.includes('文档过大') && !a.querySelector('table')")
    if "--tabs" not in sys.argv:
        tab = next(n for n in state if n.get("role")=="radiobutton" and n.get("name")=="report.docx")
        action = json.loads(subprocess.run([ad, "scroll-to", "--timeout-ms", "60000", tab["ref_id"]], stdout=subprocess.PIPE).stdout)
        Path("14-scroll.json").write_text(json.dumps(action), encoding="utf-8")
        time.sleep(.6)
        state = snapshot("14-visible")
        if query("""document.querySelector('[role="tablist"]').scrollLeft > 5 ? 'clipped':'visible'""") == "clipped":
            step("14-expand","最大化工作区","关闭工作区","""document.querySelector('[role="tablist"]').scrollLeft < 5""")
    step("14","report.docx","Formatted report","a?.innerText.includes('report.docx') && a.innerText.includes('Formatted report')","radiobutton")
    if "--overflow" in sys.argv:
        sys.exit(0)
    assert query("replace")=="changed"
    changed = "a?.innerText.includes('Updated report') && !a.innerText.includes('Formatted report')"
    step("15","刷新","Updated report",changed)
    step("16","关闭 report.docx","关闭工作区","""a && !document.querySelector('[aria-label="关闭 report.docx"]') && !a.innerText.includes('report.docx')""")
    step("17","report.docx","Updated report",changed+""" && document.querySelectorAll('[aria-label="关闭 report.docx"]').length===1""")
finally:
    if proc.poll() is None:
        print("quit", file=proc.stdin, flush=True)
        result = proc.communicate(timeout=25)[0].strip()
        print(result)
        assert proc.returncode==0 and "ACTIVATED" not in result
