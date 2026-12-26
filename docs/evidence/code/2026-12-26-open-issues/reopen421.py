from pathlib import Path
s = Path('docs/evidence/desktop/2026-12-25-release-083/mcp.py').read_text(encoding='utf-8')
extension = '''
            from urllib.parse import urlsplit, urlunsplit
            box.fill("remember this test")
            box.press("Enter")
            page.get_by_text("已收到请求",exact=True).first.wait_for(timeout=45000)
            assert len(calls) == 1
            path = urlsplit(page.url).path
            assert path.startswith("/t/")
            page.close()
            first_pid = proc.pid
            proc.send_signal(signal.SIGINT)
            proc.wait(timeout=10)
            proc=subprocess.Popen([root/"aster-client","serve","--port","0"],cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True)
            assert proc.pid != first_pid
            addr = urlsplit(proc.stdout.readline().strip())
            assert addr.hostname == "127.0.0.1"
            page=pw.chromium.launch().new_page(locale="en-US")
            page.set_default_timeout(20000)
            page.goto(urlunsplit(addr._replace(path=path,query="lang=en")))
            page.get_by_text("已收到请求",exact=True).first.wait_for(timeout=45000)
            box = page.locator("textarea:visible").last
            box.fill("/mcp")
            option = page.get_by_role("option").get_by_text("/mcp",exact=True)
            expect(option).to_have_count(1)
            expect(page.get_by_text("won’t run here",exact=False)).to_have_count(0)
            results = page.get_by_text("MCP: 1 server(s), 1 tool(s)",exact=False)
            before = results.count()
            option.click()
            expect(box).to_have_value("/mcp ")
            box.press("Enter")
            expect(results).to_have_count(before + 1,timeout=30000)
            assert len(calls)==1
            print(app,"PASS persisted thread and new /mcp receipt, same profile, fresh service, no extra model request")
'''
marker='            sys.exit(0)'
assert s.count(marker)==1
exec(compile(s.replace(marker, extension+'\n'+marker), "reopen-421", "exec"))
