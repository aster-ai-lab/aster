import sys,os,threading,subprocess,time,shutil,tempfile,platform,json,runpy
from pathlib import Path
from http.server import ThreadingHTTPServer
root=Path.cwd()
sys.path.insert(0,str(root/"docs/evidence/desktop/2026-12-25-release-083"))
import task419 as task
agent=root/"aster-acp.exe"
assert os.name=="nt" and platform.machine()=="AMD64"
print(platform.version(),subprocess.check_output([agent,"--build-id"],text=True).strip())
def main():
    with tempfile.TemporaryDirectory(dir=root) as tmp, ThreadingHTTPServer(("127.0.0.1",0),task.Provider) as server:
        server.calls=[]
        server.task=True
        threading.Thread(target=server.serve_forever,daemon=True).start()
        folder=Path(tmp)
        env=task.test_environment(folder,server.server_port)
        env.update(PATH=str(root)+os.pathsep+env["SystemRoot"]+"\\System32",ASTER_DISABLE_CODEX_ACCOUNT="1",ASTER_DISABLE_QUARK_ACCOUNT="1")
        task.acp(agent,folder,env,server)
        server.shutdown()
    if not any((root/a).is_dir() for a in ("desktop","work")):
        sys.argv=["tools.py",str(agent),"boundary"]
        runpy.run_path("docs/evidence/code/2026-12-26-open-issues/tools.py",run_name="__main__")
    for app in ("desktop","work"):
        if (root/app).is_dir():check(app)

class Timer(task.Provider):
    def do_POST(self):
        if len(self.server.calls) < 2:
            return super().do_POST()
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if request.get("stream") is True:
            assert any(m["role"]=="user" and task.DRAFT["prompt"] in str(m.get("content")) for m in request["messages"])
            self.server.calls.append(([],request["messages"]))
            data = b'data: {"choices":[{"delta":{"content":"Timer delivered."}}]}\n\ndata: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n'
        else:
            data=b'{"id":"aux","object":"chat.completion","choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":"[]"}}]}'
        self.send_response(200)
        self.send_header("Content-Type","text/event-stream" if request.get("stream") else "application/json")
        self.send_header("Content-Length",str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def check(app):
    with tempfile.TemporaryDirectory(dir=root) as tmp, ThreadingHTTPServer(("127.0.0.1",0),Timer) as server:
        server.calls=[]
        server.task=True
        threading.Thread(target=server.serve_forever,daemon=True).start()
        folder=Path(tmp)
        profile=folder/"profile"
        project=folder/"Docs Δ"
        profile.mkdir()
        project.mkdir()
        env=task.test_environment(folder,server.server_port)
        env.update(PATH=str(root)+os.pathsep+env["SystemRoot"]+"\\System32",ASTER_DISABLE_CODEX_ACCOUNT="1",ASTER_DISABLE_QUARK_ACCOUNT="1",
                   ASTER_HOME=str(profile),TOWORK_HOME=str(profile),ASTER_WEB_DIR=str(root/app/"web"),
                   APPDATA=str(folder/"roaming"),LOCALAPPDATA=str(folder/"local"),LANG="en_US.UTF-8")
        for name in ["APPDATA","LOCALAPPDATA"]:Path(env[name]).mkdir()
        shutil.copyfile(env["ASTER_CONFIG"],folder/"config.acl")
        shutil.copyfile(env["ASTER_CONFIG"],profile/"towork.acl")
        host=root/app/"aster-client.exe"
        print(app, task.sha(host), task.sha(root/app/"web/index.html"))
        subprocess.run([shutil.which('node'),str(root/"timer.cjs"),str(host),str(project),task.PROMPT,task.TITLE],env=env,cwd=root,check=True,timeout=230)
        assert len(server.calls)==3, len(server.calls)
        assert task.TOOL in server.calls[0][0]
        assert any(m["role"]=="tool" and "Nothing is scheduled" in str(m["content"]) for m in server.calls[1][1])
        print(app,"PASS real automatic trigger, 1 scheduled prompt, 1 persisted task")
        server.shutdown()


main()
