import json
import os
import subprocess
import sys
import threading

acp = os.environ["ASTER_METADATA_REAL_ACP"]
child = subprocess.Popen([acp, *sys.argv[1:]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
lock = threading.Lock()

def emit(message):
    with lock:
        sys.stdout.buffer.write(message)
        sys.stdout.buffer.flush()

def notify(session, title):
    emit(json.dumps({
        "jsonrpc": "2.0", "method": "_aster/session_notification",
        "params": {"sessionId": session, "update": {
            "sessionUpdate": "session_summary_generated", "session_summary": title
        }}
    }).encode() + b"\n")

def forward_input():
    for line in sys.stdin.buffer:
        req = json.loads(line)
        method = req.get("method")
        if method and method.endswith("aster/suggestPrompt"):
            notify(req["params"]["sessionId"], "Review the settled recovery test")
            emit(json.dumps({
                "jsonrpc": "2.0", "id": req["id"],
                "result": {"suggestion": "Validate the focused recovery test?"}
            }).encode() + b"\n")
            continue
        child.stdin.write(line)
        if method == "session/prompt":
            notify(req["params"]["sessionId"], "Verify queue recovery")
    child.stdin.close()

threading.Thread(target=forward_input, daemon=True).start()
for line in child.stdout:
    emit(line)
sys.exit(child.wait())
