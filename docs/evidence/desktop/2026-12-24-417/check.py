"""Run against the desktop web mock's existing long-thread fixture."""
from playwright.sync_api import sync_playwright, expect
import sys

with sync_playwright() as playwright:
    browser = playwright.chromium.launch()
    for port in sys.argv[1:]:
        for width, theme in [(1280, "light"), (660, "dark")]:
            page = browser.new_page(viewport={"width": width, "height": 880}, color_scheme=theme)
            page.goto(f"http://127.0.0.1:{port}/t/codex%3A0199e0aa-index-hardening?lang=en")
            page.get_by_text("Step 90:", exact=False).last.wait_for()
            group = page.get_by_role("button", name="1 failed").last
            group.wait_for(timeout=6000)
            danger = ".text-error, .text-destructive-foreground, .text-error-foreground"
            expect(group.locator(danger)).to_have_count(0)
            expect(group.locator("svg.lucide-circle-alert")).to_have_count(1)
            group.click()
            row = page.get_by_role("button", name="exit 101").last
            expect(row.locator(danger)).to_have_count(0)
            expect(row.get_by_label("Failed")).to_have_count(1)
            row.press("Enter")
            expect(page.get_by_text("error[E0277]", exact=False).last).to_be_visible()
            row.press("Enter")
            expect(row).to_have_attribute("aria-expanded", "false")
            print(port, width, theme, "passed")
            page.close()
    browser.close()
