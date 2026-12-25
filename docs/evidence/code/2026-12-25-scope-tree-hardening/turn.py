"""Run the same fact assertions as the live exercise with scripted provider steps."""
from http.server import ThreadingHTTPServer
from pathlib import Path
import sys
import tempfile
import threading

from fork import Provider
from live import exercise


def run(binary):
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server, tempfile.TemporaryDirectory() as tmp:
        server.background = False
        server.parents = []
        server.children = []
        server.answer = "SCOPE_OK"
        server.started = threading.Event()
        server.steps = [
            ("scope_open", dict(summary="Alpha")),
            ("write", dict(file_path="alpha.txt", content="alpha")),
            ("read", dict(file_path="alpha.txt")),
            ("read", dict(file_path="absent.txt")),
            ("scope_next", dict(memory="Alpha completed", summary="Beta")),
            ("write", dict(file_path="beta.txt", content="beta")),
            ("read", dict(file_path="beta.txt")),
            ("task", dict(tasks=[dict(agent="explore", description="Observe beta", prompt="Read beta",
                                      context_mode="prefix_fork", background=False)])),
            ("scope_close", dict(memory="Beta completed")),
        ]
        acl = f'''default_model="mock/test"
import_accounts=[]
project_doc_max_bytes=0
memory {{ llm_extraction=false }}
providers "mock" {{
 protocol="openai"
 base_url="http://127.0.0.1:{server.server_port}/v1"
 api_key="synthetic"
 models "test" {{}}
}}
'''
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            receipt = exercise(binary, Path(tmp).resolve(), acl)
            child, = server.children
            assert "[Forked subtask from parent scope s_2;" in child
            assert "Kernel Facts for scope s_1" in child and receipt in child
            assert len(server.parents) == 11
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions required")
    run(Path(sys.argv[1]).resolve(strict=True))
