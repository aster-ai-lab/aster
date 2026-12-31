"""Exercise #442 with real minute boundaries, a restart and an isolated loopback provider."""
import time
from test_desktop_issue_replay import DesktopReplay

case = DesktopReplay()
try:
    case.setUp()
    task = dict(id="", agentId="aster", cwd=str(case.workspace), title="五次提醒", prompt="Drink water",
                model=None, repeat="interval", expression="1", runs=[], paused=False, nextRun=None,
                threadId=None, failed=False, remainingRuns=5)
    started = int(time.time()*1000)
    saved = case.rpc(case.stream, 2, "tasks", {"action": "save", "task": task})["result"]["tasks"][0]
    first = saved["nextRun"]
    assert started+60000 <= first <= int(time.time()*1000)+60000
    print("First due", first, flush=True)
    case.stream.close()
    previous = []
    for n in range(1, 7):
        due = first + (n-1)*60000
        time.sleep(max(0, (due + 6500)/1000 - time.time()))
        assert len(case.model.requests) == min(n, 5), (n, len(case.model.requests))
        case.stop_host(case.host)
        case.connect()
        record, = case.rpc(case.stream, 3, "tasks", {"action": "list"})["result"]["tasks"]
        runs = record["runs"]
        assert len(runs) == min(n, 5)
        assert record["remainingRuns"] == max(0, 5-n)
        assert record["nextRun"] == (due + 60000 if n < 5 else None)
        assert all(not run["manual"] for run in runs)
        assert record["threadId"] == runs[0]["threadId"]
        if n <= 5:
            assert runs[1:] == previous and runs[0]["at"] >= due
        else:
            assert runs == previous
        assert len({run["threadId"] for run in runs}) == len(runs)
        previous = runs
        print(n, "launches", len(runs), "remaining", record["remainingRuns"], "next", record["nextRun"], flush=True)
        case.stream.close()
finally:
    case.doCleanups()
