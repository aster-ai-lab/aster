import os, runpy, subprocess, sys
from pathlib import Path
from playwright.sync_api import BrowserType
path = str(Path(os.environ["ISSUE_BUILD"]) / "bin")
launch, popen = BrowserType.launch, subprocess.Popen
def local(self, *args, **kwargs):
    kwargs["args"] = [*kwargs.get("args", []), "--single-process","--no-zygote","--disable-gpu","--disable-background-networking",
                      "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
                      "--proxy-server=http://127.0.0.1:1", "--proxy-bypass-list=127.0.0.1"]
    class Isolated:
        def __init__(browser):
            browser.current = launch(self, *args, **kwargs)
            browser.version = browser.current.version
            browser.used = False
        def new_page(browser, *a, **kw):
            if browser.used:
                browser.close()
                browser.current = launch(self, *args, **kwargs)
            browser.used = True
            return browser.current.new_page(*a, **kw)
        def close(browser):
            if browser.current.is_connected():
                browser.current.close()
    return Isolated()
class Process(popen):
    def __init__(self, *args, **kwargs):
        if kwargs.get("env"):
            env = kwargs["env"]
            kwargs["env"] = dict(env, PATH=path + os.pathsep + env["PATH"],
                                 GIT_CEILING_DIRECTORIES=os.environ["TMPDIR"])
        super().__init__(*args, **kwargs)
BrowserType.launch, subprocess.Popen = local, Process
sys.argv.pop(0)
runpy.run_path(sys.argv[0], run_name="__main__")
