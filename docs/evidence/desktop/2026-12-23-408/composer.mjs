import assert from "node:assert/strict";
import {resolve} from "node:path";

const {preview} = await import(resolve("node_modules/vite/dist/node/index.js"));
const {chromium} = await import(process.env.PW);
const server = await preview({
  mode: "mock",
  build: {outDir: resolve(process.env.B, process.argv[2])},
  preview: {port: 0, host: "127.0.0.1"},
});
const browser = await chromium.launch({executablePath: process.env.CHROME_PATH});
try {
  for (const width of [1200, 390]) {
    const page = await browser.newPage({viewport: {width, height: 780}});
    await page.goto(server.resolvedUrls.local[0] + "t/codex%3A019a7f3e-raw-log?lang=en");
    const input = page.locator("textarea[data-composer]:visible").first();
    await input.fill("");
    const cdp = await page.context().newCDPSession(page);
    await cdp.send("Input.imeSetComposition", {text: "lingwai", selectionStart: 7, selectionEnd: 7});
    assert.equal(await input.inputValue(), "lingwai");
    await cdp.send("Input.insertText", {text: "另外"});
    assert.equal(await input.inputValue(), "另外");
    await input.press("ArrowLeft");
    assert.equal(await input.evaluate(el => el.selectionStart), 1);
    await input.press("ArrowRight");
    assert.equal(await input.evaluate(el => el.selectionStart), 2);
    await input.press("ArrowRight");
    assert.equal(await input.inputValue(), "另外");

    const insert = async (data, inputType, cancelable = true) => input.evaluate((el, {data, inputType, cancelable}) => {
      const init = {bubbles: true, data, inputType, isComposing: inputType === "insertCompositionText"};
      if (!el.dispatchEvent(new InputEvent("beforeinput", {...init, cancelable}))) return;
      el.setRangeText(data, el.selectionStart, el.selectionEnd, "end");
      el.dispatchEvent(new InputEvent("input", init));
    }, {data, inputType, cancelable});

    for (let i = 0; i < 5; i++) await insert("\u001d", "insertText");
    assert.equal(await input.inputValue(), "另外");
    assert.equal(await input.evaluate(el => el.selectionStart), 2);
    assert.equal(await input.evaluate(el => JSON.parse(localStorage.getItem("aster:drafts"))[el.dataset.composer].text), "另外");
    await input.press("ArrowLeft");
    await insert("\u001c", "insertText", false);
    assert.equal(await input.inputValue(), "另外");
    assert.equal(await input.evaluate(el => el.selectionStart), 1);
    await insert("中", "insertCompositionText", false);
    assert.equal(await input.inputValue(), "另中外");
    await insert("\u001d", "insertText", false);
    assert.equal(await input.inputValue(), "另中外");
    await insert("文\t\n😀", "insertFromPaste");
    assert.equal(await input.inputValue(), "另中文\t\n😀外");
    await insert("\u001d", "insertFromPaste");
    assert.equal(await input.inputValue(), "另中文\t\n😀\u001d外");
    await input.fill("另外");
    await input.evaluate(el => el.setSelectionRange(0, 1));
    await insert("\u001d", "insertText", false);
    assert.deepEqual(await input.evaluate(el => [el.value, el.selectionStart, el.selectionEnd]), ["另外", 0, 1]);
    await input.fill("/");
    await insert("\u001d", "insertText");
    assert.equal(await input.inputValue(), "/");
    await input.fill("");
    await insert("\u001d", "insertText");
    assert.equal(await input.inputValue(), "");
    await page.close();
    console.log("Passed composer cases at width", width);
  }
} finally {
  await browser.close();
  await server.close();
}
