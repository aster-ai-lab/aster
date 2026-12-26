"""Offline ACP tool success probes. Run from the Aster root with Python 3.9+."""
from contextlib import ExitStack
from collections import Counter
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import argparse
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread, Event
from time import monotonic

ROOT = Path.cwd().resolve()
TEST = ROOT / "target/k-quality/tool-positive"
SCRIPTS = ROOT / "scripts/kact"
sys.path.insert(0, str(SCRIPTS))
from command_contracts import TOOLS
from history_contracts import facts_path
from tool_contracts import send
from yolo_replay import Interactive

PIN = "d18da2268d82ca7b735caf733f277f31ad4cfdabb76d2aeffb61b3bdc1c2db9f"
FILE_TOOLS = {"edit", "ls", "patch", "read", "search", "write"}
PUBLIC_ONLY = {"download", "web_fetch"}
SOURCE = "sample/分析 unit.c"
SAMPLE = "sample/示例 marker.txt"
TEXT = "Indigo-624"
PROGRAM = "async function run(ctx,inputs){const s=await ctx.readFile(inputs.file);return {upper:s.trim().toUpperCase()}}"
FORM = {"root":"填写示例","state":{"form":{"owner":"","pieces":1,"ship":False}}}
ANSWER = {"owner":"林","pieces":37,"ship":True}
PLAN = [dict(id="a",step="Collect",status="completed"),dict(id="b",step="Verify",status="in_progress")]
HIT = {"url":"https://example.org/test/cedar","title":"Juniper-742","description":"Public example","markdown":"Full article"}
FIXTURE = {"sample/marker.txt":"raw marker",SAMPLE:TEXT+"\n", SOURCE:
           "int rotate_cedar(int i) { return i+7; }\nint peak(void) { return rotate_cedar(5); }\nint fault(void) { return missing_spruce; }\n"}
CASES = {
    "reference":[("Skill",dict(skill_name="self-awareness"))],
    "question":[("ask_user",dict(question="Select",options=["青", "紫"]))],
    "form":[("ask_user_form",dict(form=json.dumps(FORM,ensure_ascii=False),prompt="Confirm"))],
    "plan":[("update_plan",dict(plan=PLAN))],
    "count":[("output_check",dict(action="text_length",text="e\u0301 👩‍💻林"))],
    "object":[("generate_object",dict(schema={"type":"object","required":["count"],"properties":{"count":{"type":"integer"}}},
                                     prompt="GENERATE_OBJ_58",mode="prompt",max_repair_attempts=0,timeout_ms=10000))],
    "shell":[("bash",dict(command="printf shell_483",timeout=4000))],
    "git":[("git",dict(command="status"))],
    "background":[("background",dict(action="start",name="tiny",command="printf job_536",execution_timeout_ms=5000)),
                  ("background",dict(action="tail",name="tiny",timeout_ms=4500,wait_for="END-OF-STREAM"))],
    "batch":[("batch",dict(invocations=[dict(id="read_a",tool="read",args=dict(file_path=SAMPLE)),
                                        dict(id="read_b",tool="read",args=dict(file_path="sample/marker.txt"))]))],
    "program":[("program",dict(type="script",language="javascript",source=PROGRAM,inputs={"file":SAMPLE},
                               allowed_tools=["read"],limits={"maxToolCalls":1,"timeoutMs":4000}))],
    "symbols":[("code_symbols",dict(operation="outline",path=SOURCE))],
    "navigation":[("code_navigation",dict(operation="definition",path=SOURCE,line=1,character=28))],
    "diagnostic":[("code_diagnostics",dict(path=SOURCE))],
    "search":[("web_search",dict(query="silver cedar",engines=["aster"],format="json",limit=1))],
    "scope":[("scope_open",dict(summary="indigo start")),
             ("scope_next",dict(summary="indigo finish",memory="indigo memory one")),
             ("scope_close",dict(memory="indigo memory two"))],
    "result":[("task",dict(tasks=[dict(agent="explore",background=True,description="Return number",prompt="DETACHED_RESULT")])),
              ("get_task_output",dict(task_id="$task",timeout_ms=8000))],
    "stop":[("task",dict(tasks=[dict(agent="explore",background=True,description="Stop this child",prompt="DETACHED_STOP")])),
            ("kill_task",dict(task_id="$task")),("get_task_output",dict(task_id="$task",timeout_ms=1000))],
    "fetch-denied":[("web_fetch",dict(url="http://127.0.0.1/no-access"))],
    "download-denied":[("download",dict(url="http://127.0.0.1/no-access",file_path="sample/forbidden.bin"))],
}


def check(ok, reason):
    if not ok:
        raise ValueError(reason)


def sha(path):
    return sha256(path.read_bytes()).hexdigest()


def strip_code(text):
    return text.partition("\n")[2] if text.startswith("Tool exit code: ") else text


class Local(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, body, kind="application/json"):
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Content-Type", kind)
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        try:
            self.receive()
        except Exception as error:
            self.server.errors.append(str(error)[:180])
            self.send_error(400)

    def receive(self):
        s = self.server
        self.connection.settimeout(8)
        n = int(self.headers.get("Content-Length",-1))
        check(0 < n <= 4*1024*1024, "request size")
        req = json.loads(self.rfile.read(n))
        if self.path == "/search" and s.case=="search":
            check(req==dict(query="silver cedar",limit=10,sources=["web"]), "search request")
            s.hits += 1
            return self.reply(json.dumps(dict(success=True,data=dict(results=dict(web=[HIT])))))
        check(self.path=="/v1/chat/completions", "provider route")
        tools = [t["function"]["name"] for t in req.get("tools",[])]
        messages = req["messages"]
        body = json.dumps(messages,ensure_ascii=False)
        usage = dict(prompt_tokens=48, completion_tokens=7, total_tokens=55)
        reason = "stop"
        if "output_check" in tools:
            check(req.get("stream"), "main request streaming")
            s.observed.append(messages)
            i = len(s.observed)-1
            check(i<=len(s.calls), "unexpected extra model request")
            if i==len(s.calls):
                delta=dict(content="DONE-"+s.case)
            else:
                name,args=s.calls[i]
                check(name in tools, "missing "+name)
                if args.get("task_id")=="$task":
                    if i==1:
                        task=json.loads(strip_code(messages[-1]["content"]))
                        s.task=task["task_id"]
                        check(task["status"]=="running" and task["background"] and s.task, "child id")
                    args=dict(args,task_id=s.task)
                    if name=="kill_task":
                        check(s.child.wait(6),"child did not reach model")
                reason="tool_calls"
                call=dict(index=0,id="probe_"+str(i),type="function",
                          function=dict(name=name,arguments=json.dumps(args,ensure_ascii=False)))
                s.sent.append((name,args))
                delta=dict(role="assistant",tool_calls=[call])
        elif s.case=="object" and not tools and "GENERATE_OBJ_58" in body:
            s.nested+=1
            delta=dict(content='{"count":58}')
        elif s.case in ("result","stop") and ("DETACHED_"+s.case.upper()) in body:
            s.child.set()
            s.nested+=1
            if s.case=="stop":
                # Keep the request open until the actual child transport closes.
                try:
                    check(self.connection.recv(1)==b"", "unexpected request bytes")
                except ConnectionResetError:
                    pass
                s.disconnected.set()
                return
            delta=dict(content="CHILD_RESULT_377")
        else:
            check(not tools,"unexpected tool catalog")
            delta=dict(content="[]")
        if req.get("stream"):
            packets = [dict(choices=[dict(index=0,delta=delta)]),
                       dict(choices=[dict(index=0,delta={},finish_reason=reason)]),
                       dict(choices=[],usage=usage)]
            self.reply("".join("data: "+json.dumps(p)+"\n\n" for p in packets)+"data: [DONE]\n\n","text/event-stream")
        else:
            self.reply(json.dumps(dict(id="fixture",object="chat.completion",usage=usage,
                       choices=[dict(index=0,finish_reason=reason,message=dict(role="assistant",**delta))])))


def ask(msg, case, sid):
    data=msg["params"]
    check(data["sessionId"]==sid, "wrong question session")
    if case=="question" and msg["method"]=="session/request_permission":
        check(data["toolCall"]["title"]=="Select", "wrong question")
        check([(a["optionId"],a["name"]) for a in data["options"]]==[("question-0","青"),("question-1","紫")], "options")
        return {"outcome":{"outcome":"selected","optionId":"question-1"}}
    if case=="form" and msg["method"]=="_aster/form/request":
        check(data["format"]=="json-render" and json.loads(data["spec"])["state"]==FORM["state"],"wrong form")
        return {"values":ANSWER}
    raise ValueError("unexpected permission or method")


def run(peer,s):
    result=peer.rpc("session/new",dict(cwd=str(peer.workspace),mcpServers=[]))["result"]
    sid=result["sessionId"]
    peer.request+=1
    send(peer,dict(id=peer.request,method="session/prompt",params=dict(sessionId=sid,
         prompt=[dict(type="text",text="Perform the synthetic check: "+s.case)])))
    events=[]
    deadline=monotonic()+30
    while True:
        message=peer.messages.get(timeout=max(0.01,deadline-monotonic()))
        check(message is not None and monotonic()<deadline,"ACP timeout")
        if "method" in message:
            if "id" in message:
                reply=ask(message,s.case,sid)
                s.replies+=1
                send(peer,dict(id=message["id"],result=reply))
            elif message["method"]=="session/update":
                params=message["params"]
                check(params["sessionId"]==sid,"cross-session update")
                events.append(params["update"])
            else:
                if message["method"]=="_aster/session/scope_tree/update":
                    check(message["params"]["sessionId"]==sid,"scope session")
                    s.scopes.append(message["params"]["scopeTree"])
        elif message.get("id")==peer.request:
            check(message.get("result",{}).get("stopReason")=="end_turn","turn did not finish")
            break
    file=facts_path(peer.workspace,sid)
    facts=[json.loads(line) for line in file.read_bytes().splitlines()]
    return sid,events,facts,file


def execute(case,binary):
    with ExitStack() as stack:
        parent = ROOT/".orchestra/tmp" if case=="git" else TEST
        check(parent.resolve()==parent and parent.is_dir(), "missing isolated parent")
        root=Path(stack.enter_context(TemporaryDirectory(dir=parent,prefix="tool-fixture-")))
        work=root/"workspace"
        work.mkdir()
        if case=="git":
            env=dict(PATH="/usr/bin:/bin",HOME=str(root),GIT_CONFIG_NOSYSTEM="1",GIT_CONFIG_GLOBAL="/dev/null")
            subprocess.run(["/usr/bin/git","init","-q","--template="],cwd=work,env=env,check=True,timeout=5)
            check((work/".git/HEAD").is_file(),"missing fixture repository")
            (work/"indigo-git-marker").write_bytes(b"fixture")
        for name,data in FIXTURE.items():
            file=work/name
            file.parent.mkdir(exist_ok=True)
            file.write_text(data,encoding="utf-8")
        server=stack.enter_context(ThreadingHTTPServer(("127.0.0.1",0),Local))
        server.case,server.calls=case,CASES[case]
        server.sent,server.observed,server.scopes,server.errors=[],[],[],[]
        server.nested,server.hits,server.replies=0,0,0
        server.child,server.disconnected=Event(),Event()
        Thread(target=server.serve_forever,args=(0.04,),daemon=True).start()
        stack.callback(server.shutdown)
        acl=('default_model="unused/disabled"\nproviders "unused" { api_key="synthetic" '
             'base_url="http://127.0.0.1:%d/v1" models "disabled" {} }\n' % server.server_port)
        if case=="search":
            acl+='search { engine { aster { endpoint="http://127.0.0.1:%d/search" api_key="synthetic" } } }\n' % server.server_port
        with Interactive(binary,root,acl=acl) as peer:
            peer.mode="yolo"
            sid,events,facts,file=run(peer,server)
            if case=="stop":
                check(server.disconnected.wait(4), "child transport remained active")
        return grade(server,sid,events,facts,file,work)


def encode(obj):
    return json.dumps(obj,ensure_ascii=False,separators=(",",":")).encode()


def digest(domain, obj):
    return "sha256:"+sha256(domain.encode()+b"\x00"+encode(obj)).hexdigest()


def verify_cut(file,facts):
    check(facts[-1]["type"]=="turn.complete", "missing completion")
    end=facts[-1]["payload"]
    check(end["forced_stop"] is None, "forced stop")
    raw=file.read_bytes().splitlines(keepends=True)
    check(len(raw)==len(facts), "journal length")
    state=sha256()
    for i,row in enumerate(facts[:-1],start=1):
        check(i==row["seq"], "fact sequence")
        state.update((str(i)+row["type"]+row["key"]+(row["cause"] or "")).encode())
        state.update(encode(row["payload"]))
        state.update(b"\xff")
    check(end["log_cut"]=={"seq":len(facts)-1,"digest":state.hexdigest()}, "log cut")
    check(end["log_byte_len"]==sum(map(len,raw[:-1])), "cut byte offset")
    return end


def verify_calls(s,sid,events,facts,file):
    check(not s.errors and len(s.observed)==len(s.calls)+1 and len(s.sent)==len(s.calls), "model exchanges")
    check(s.replies==int(s.case in ("form","question")), "unexpected elicitation count")
    check(s.nested==int(s.case in ("object","result","stop")), "nested model count")
    check(s.hits==int(s.case=="search"),"search endpoint count")
    check(len(s.scopes)==(3 if s.case=="scope" else 0),"scope snapshot count")
    starts,ends={},{}
    for e in events:
        kind=e["sessionUpdate"]
        if kind=="tool_call":
            key=e["toolCallId"]
            check(key and key not in starts,"duplicate start")
            starts[key]=e["title"]
        elif kind=="tool_call_update" and e.get("status") in ("completed","failed"):
            key=e["toolCallId"]
            check(key in starts and key not in ends, "unpaired terminal event")
            ends[key]=e
    expected=["Updating plan" if name=="update_plan" else name for name,_ in s.calls]
    expected+=["read"]*{"batch":2,"program":1}.get(s.case,0)
    check(list(starts.values())==expected and starts.keys()==ends.keys(), "wrong ACP calls")
    good=s.case not in ("fetch-denied","download-denied")
    check(all(e["status"]==("completed" if good else "failed") for e in ends.values()),"wrong ACP status")
    check("".join(e["content"]["text"] for e in events if e["sessionUpdate"]=="agent_message_chunk")=="DONE-"+s.case,
          "incomplete user response")
    end=verify_cut(file,facts)
    plan=[f for f in facts if f["type"]=="tool.prepared"]
    outputs=[f for f in facts if f["type"]=="tool.result"]
    model=[f for f in facts if f["type"]=="model.turn" and "call" in f["payload"]]
    check(len(plan)==len(outputs)==len(model)==len(s.sent), "2PC count")
    keys,results=[],[]
    for i,(name,args) in enumerate(s.sent):
        check(model[i]["seq"]<plan[i]["seq"]<outputs[i]["seq"], "2PC order")
        pre=plan[i]["payload"]["prepared"]
        outcome=outputs[i]["payload"]
        rec=outcome["receipt"]
        uid=outcome["toolCallId"]
        check(model[i]["payload"]["call"]==dict(id=uid,name=name,args=args,needs_confirmation=False), "durable arguments")
        check(pre["tool_name"]==name and pre["identity"]==rec["identity"] and uid==rec["identity"]["tool_call_id"], "identity")
        check(rec["identity"]["admission"]["thread_id"]==sid, "wrong admitted session")
        check(rec["prepared_digest"]==digest("aster.code.tool-prepared-digest.v1",pre),"prepared digest")
        keys.append(digest("aster.code.tool-invocation.v1",rec["identity"]))
        payload=json.loads(rec["output"])
        check(outcome["ok"] is good and payload["is_error"] is not good and not payload["observation_incomplete"],"result")
        check(rec["outcome"]==("succeeded" if good else "failed") and rec["exit_code"]==int(not good),"terminal receipt")
        value=payload["text"]
        check(value and ends[uid]["content"][0]["content"]["text"]==value,"ACP output")
        results.append(value)
        protocol=s.observed[i+1]
        if name in ("scope_next","scope_close"):
            continue
        msg=protocol[-1]
        call=protocol[-2]["tool_calls"][0]
        check(msg["role"]=="tool" and msg["tool_call_id"]==uid==call["id"] and call["function"]["name"]==name,
              "model pairing")
        expected_args={"question":args["question"]} if name=="ask_user" else args
        check(json.loads(call["function"]["arguments"])==expected_args, "model call replay")
        prefix="" if name=="ask_user" else "Tool exit code: "+str(int(not good))+"\n"
        check(msg["content"]==prefix+value, "model result")
    check(end["receipt_keys"]==keys, "terminal receipt order")
    return results,end["log_cut"]


def verify_language(case,raw):
    doc=json.loads(raw)
    check(doc["document"]["stale"] is False and doc["document"]["content_hash"]==sha256(FIXTURE[SOURCE].encode()).hexdigest(),
          "LSP document identity")
    items=doc["items"]
    check(doc["files_scanned"]==1 and not doc["truncated"],"LSP response size")
    pos={"line":0,"character":4}
    if case=="symbols":
        check([(it["name"],it["kind"]) for it in items]==[(x,"function") for x in ["rotate_cedar","peak","fault"]]
              and items[0]["selection_range"]["start"]==pos,"outline")
        return "clangd identified all three definitions and the first selection range"
    if case=="navigation":
        item,=items
        check(item["path"]==SOURCE and item["range"]["start"]==pos and
              item["declaration_line"]==FIXTURE[SOURCE].splitlines()[0],"resolved definition")
        return "clangd resolved the call on line 1 to line 0, column 4"
    item,=items
    check(item["location"]["path"]==SOURCE and item["location"]["range"]["start"]=={"line":2,"character":25}
          and item["severity"]=="error" and "missing_spruce" in item["message"],"diagnostic")
    return "clangd identified the undeclared missing_spruce on line 2, column 25"


def verify_scope(s,facts):
    opened,advanced,closed=[f["payload"] for f in facts if f["type"].startswith("scope.")]
    check(opened["scope_id"]=="s_1" and advanced["opened"]["scope_id"]=="s_2", "scope identities")
    for i,r in enumerate([advanced["closed"],closed],start=1):
        check(r["scope_id"]=="s_"+str(i) and r["memory"]==s.calls[i][1]["memory"] and r["verified"]
              and r["changed_paths"]==r["failed_receipts"]==[], "closed scope facts")
    check([t.get("active_scope_id") for t in s.scopes]==["s_1","s_2",None],"active scope projection")
    check([t["active_depth"] for t in s.scopes]==[1,1,0],"scope depth")
    check([(n["scope_id"],n["status"],n["memory"]) for n in s.scopes[-1]["nodes"]]==[
          ("s_1","closed","indigo memory one"),("s_2","closed","indigo memory two")], "scope memory projection")
    for i,ids in [(2,["s_1"]),(3,["s_1","s_2"])]:
        protocol=s.observed[i]
        check(not any(m.get("tool_calls") or m["role"]=="tool" for m in protocol),"orphan tool pair")
        for j,uid in enumerate(ids,1):
            check(any(m["role"]=="user" and "[Kernel Facts for scope "+uid+"]" in m["content"] and
                      "verified=true" in m["content"] for m in protocol),"folded facts")
            check(any(m["role"]=="assistant" and s.calls[j][1]["memory"] in m["content"] for m in protocol),"folded memory")
    return "s_1 opened then advanced to s_2 then closed, both verified memories folded and projected"


def verify_case(s,sid,events,facts,file,work,results):
    case=s.case
    value=results[0]
    if case=="reference":
        check(all(p in value for p in ["Shared Core and ACP","Terminal only","Safe ACL editing","config.acl","backup","/btw"]),
              "self-awareness reference")
        return "read-only built-in guide included Core, terminal, ACL backup and btw"
    if case in ("question","form"):
        answer=json.loads(value)
        fields={"schema":"aster.code.user-answer.v1","answer":"紫"} if case=="question" else {"schema":"aster.code.user-form.v1","values":ANSWER}
        check(answer==dict(status="answered",question_id=next(e["toolCallId"] for e in events if e["sessionUpdate"]=="tool_call"),
                           permission_grant=False,**fields), "elicitation semantics")
        check([f["payload"]["text"] for f in facts if f["type"]=="question.answered"]==[value], "answer fact")
        return "selected 紫 without a grant" if case=="question" else "returned 林, 37 and true as typed values without a grant"
    if case=="plan":
        checklist,=[e for e in events if e["sessionUpdate"]=="plan"]
        check([dict(id=r["_meta"]["id"],step=r["content"],status=r["status"]) for r in checklist["entries"]]==PLAN, "plan event")
        check(json.loads((file.parent/"checklist.k.json").read_bytes())["plan"]==PLAN,"persisted plan")
        check("1/2 done" in value and "in progress: Verify" in value,"plan summary")
        return "two checklist entries persisted, one completed and one in progress"
    if case=="count":
        check(json.loads(value)==dict(characters=4,nonWhitespaceCharacters=3,whitespaceDelimitedWords=2), "Unicode count")
        return "combining mark and ZWJ emoji produced 4 graphemes, 3 nonblank, 2 words"
    if case=="object":
        response=json.loads(value)
        check(response["object"]=={"count":58} and response["repair_rounds"]==0 and response["usage"]["total_tokens"]==55,
              "validated object and usage")
        return "tool-free nested response matched integer schema on first attempt"
    if case=="shell":
        check(value=="shell_483","shell stdout")
        return "printf returned shell_483 and exited 0"
    if case=="git":
        check("Workspace: "+str(work)+"\n" in value and "3 uncommitted change(s)" in value and "no (main)" in value,
              "isolated git status")
        check(not any(p.is_file() for p in (work/".git/refs").rglob("*")) and not (work/".git/index").exists(),"Git changed")
        check((work/"indigo-git-marker").read_bytes()==b"fixture","fixture changed")
        return "status identified the synthetic repository, three untracked entries and no linked worktree"
    if case=="background":
        a,b=[r["payload"] for r in facts if r["type"]=="background.output"]
        check(value.endswith(a["task_id"]) and a["task_id"]==b["task_id"] and a["stream"]=="stdout" and a["line"]=="job_536",
              "background job identity")
        check(results[1]=="tiny completed\njob_536" and b["exit_code"]==0 and b["process_settled"] and b["output_complete"],
              "background settlement")
        return "started and tailed the same job to complete output and exit 0"
    if case=="batch":
        check(value.index("read_a")<value.index(TEXT)<value.index("read_b")<value.index("raw marker"),"batch order")
        return "two nested reads returned the two file markers in requested order"
    if case=="program":
        check("Tool calls: 1" in value and json.loads(value.split("Result:\n",1)[1])=={"upper":TEXT.upper()}, "script output")
        return "JavaScript read one scoped file and returned its uppercase marker"
    if case in ("symbols","navigation","diagnostic"):
        return verify_language(case,value)
    if case=="search":
        hit,=json.loads(value)
        check(hit["title"]==HIT["title"] and hit["url"]==HIT["url"] and hit["engines"]==["Aster"]
              and hit["content"]==HIT["description"], "search projection")
        return "one request to the local configured search endpoint returned Juniper-742"
    if case=="scope":
        return verify_scope(s,facts)
    if case in ("result","stop"):
        head,last=json.loads(value),json.loads(results[-1])
        check(last["parent_session_id"]==sid and last["child_session_id"]==head["child_session_id"]
              and last["task_id"]==head["task_id"] and last["agent"]=="explore","task identity")
        if case=="result":
            check(last["status"]=="completed" and last["output"]=="CHILD_RESULT_377" and last["success"], "child output")
            return "returned the successful detached child result by its actual task ID"
        stop=json.loads(results[1])
        check(stop["cancellation_requested"] and stop["task"]["task_id"]==head["task_id"] and
              stop["task"]["status"]==last["status"]=="cancelled" and not last.get("success",False),"child cancellation")
        return "cancelled the live child request, observed socket close and re-read its cancelled state"
    if case=="fetch-denied":
        check("Invalid web fetch request" in value,"local fetch rejection")
        return "loopback fetch rejected, no positive public fetch attempted"
    if case=="download-denied":
        check("Invalid public download URL" in value,"local download rejection")
        return "loopback download rejected, no output file created"
    raise ValueError("unknown probe")


def grade(s,sid,events,facts,file,work):
    results,cut=verify_calls(s,sid,events,facts,file)
    check({f.relative_to(work).as_posix():f.read_bytes() for f in (work/"sample").rglob("*") if f.is_file()}
          =={k:v.encode() for k,v in FIXTURE.items()}, "fixture data changed")
    observation=verify_case(s,sid,events,facts,file,work,results)
    return dict(case=s.case,tools=[k for k,_ in s.calls],expected="rejected" if s.case.endswith("-denied") else "completed",
                verified=observation,model_requests=len(s.observed),nested_requests=s.nested,log_cut=cut,
                input_sha256=sha256(encode(s.calls)).hexdigest(),
                output_sha256=[sha256(v.encode()).hexdigest() for v in results])


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("binary",type=Path)
    parser.add_argument("--out",type=Path,required=True)
    params=parser.parse_args()
    exe=params.binary.resolve(strict=True)
    check(sha(exe)==PIN,"unexpected ACP binary")
    check(not params.out.exists() and params.out.resolve().parent==TEST,"use a fresh report under the test root")
    check(len(TOOLS)==29 and set(TOOLS)==FILE_TOOLS|{name for rows in CASES.values() for name,_ in rows},"tool drift")
    runs=[]
    for case in CASES:
        try:
            run=execute(case,exe)
            print(case,run["expected"],run["verified"],flush=True)
            runs.append(run)
        except Exception as err:
            print(case,type(err).__name__,str(err)[:140],flush=True)
    check(len(runs)==len(CASES),"one or more probes failed")
    check(sha(exe)==PIN, "ACP drift")
    tally=Counter(tool for row in runs if row["expected"]=="completed" for tool in row["tools"])
    denied=Counter(tool for row in runs if row["expected"]=="rejected" for tool in row["tools"])
    check(set(tally)==set(TOOLS)-FILE_TOOLS-PUBLIC_ONLY and set(denied)==PUBLIC_ONLY, "coverage drift")
    report=dict(schema="aster.k.acp-tool-probes.v1",release_eligible=False,live=False,acp_sha256=PIN,
                harness_sha256=sha(Path(__file__)),imports={p:sha(SCRIPTS/p) for p in (
                    "command_contracts.py","history_contracts.py","session_contracts.py","tool_contracts.py","yolo_replay.py")},
                completed=tally,expected_rejections=denied,existing_file_suite=sorted(FILE_TOOLS),runs=runs)
    with params.out.open("x",encoding="utf-8") as f:
        print(json.dumps(report,ensure_ascii=False,indent=2),file=f)
    print("passed",len(runs),"cases,",sum(tally.values()),"successful invocations covering",len(tally),
          "tools,",sum(denied.values()),"expected rejections")


if __name__=="__main__":
    main()
