"""Extend the 0.8.3 browser test to observe one real local scheduler tick."""
from pathlib import Path

source = Path("docs/evidence/desktop/2026-12-25-release-083/task419.py")
code = source.read_text(encoding="utf-8")
# Save an every-minute edit after the real restart. Avoid changing the clock,
# writing the application store, or using the manual Run button.
assert code.count("20 * * * *") == 2
code = code.replace("20 * * * *", "* * * * *")
provider = "            if not self.server.task:"
assert code.count(provider) == 1
code = code.replace(provider, '''            if any(m["role"] == "user" and DRAFT["prompt"] in str(m.get("content")) for m in req["messages"]):
                delta = dict(content="Scheduled water reminder received.")
            elif not self.server.task:''')
marker = '                button(page, "Delete").click()'
assert code.count(marker) == 1
code = code.replace(marker, '''                due = tasks()[task_id]["nextRun"]
                assert 0 < due - time.time() * 1000 <= 60000
                deadline = time.monotonic() + 100
                while time.monotonic() < deadline:
                    state = tasks()[task_id]
                    if state.get("runs") and len(provider.calls) > 2:
                        break
                    page.wait_for_timeout(250)
                assert len(provider.calls) == 3, len(provider.calls)
                assert any(m["role"] == "user" and DRAFT["prompt"] in str(m.get("content"))
                           for m in provider.calls[-1][1])
                assert len(state["runs"]) == 1
                run = state["runs"][0]
                assert not run.get("manual", False) and run["threadId"]
                assert due <= run["at"] < state["nextRun"]
                assert not state.get("failed", False)
                assert state["draftSource"] == task["draftSource"]
                print("PASS automatic scheduled run, next time advanced, one model turn, delay ms", run["at"] - due)
''' + marker)
exec(compile(code, str(source), "exec"))
