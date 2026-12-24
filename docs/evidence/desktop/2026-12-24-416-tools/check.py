from playwright.sync_api import sync_playwright, expect
import sys
def inject(route):
    response = route.fetch()
    body = response.text()
    assert "commands: base.commands" in body
    route.fulfill(response=response, body=body.replace("commands: base.commands", 'commands: [...base.commands, {name:"mcp__books__search",native:false,description:null,inputHint:null}]'))
with sync_playwright() as p:
    b=p.chromium.launch()
    for port in sys.argv[1:]:
        page=b.new_page(viewport={"width":660,"height":850})
        page.set_default_timeout(5000)
        page.route("**/src/mock/MockTransport.ts*",inject)
        page.goto(f"http://127.0.0.1:{port}/new?agent=aster&lang=en")
        box=page.locator("textarea:visible").last
        box.fill("fixture")
        box.press("Enter")
        page.wait_for_url("**/t/**")
        box.fill("/search")
        page.get_by_text("/mcp:books:search",exact=True).click()
        expect(box).to_have_value("Use the mcp__books__search MCP tool to ")
        print(port,"passed")
        page.close()
    b.close()
