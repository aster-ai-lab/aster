const wait = () => new Promise(resolve => setTimeout(resolve, 20));
let area;
for (let i = 0; i < 300; i++) {
  area = document.querySelector("textarea[data-composer]:not(:disabled)");
  if (area) break;
  await wait();
}
area.focus();
function insert(data, inputType) {
  area.setRangeText(data, area.selectionStart, area.selectionEnd, "end");
  area.dispatchEvent(new InputEvent("input", {bubbles: true, inputType, data}));
}
insert("另外", "insertText");
await wait();
for (let i = 0; i < 5; i++) insert("\u001d", "insertText");
await wait();
const codes = Array.from(area.value, ch => ch.codePointAt(0));
if (area.value !== "另外" || area.selectionStart !== 2) throw new Error(JSON.stringify(codes));
if (JSON.parse(localStorage.getItem("aster:drafts"))[area.dataset.composer].text !== "另外") throw new Error("draft corruption");
area.setSelectionRange(0, 1);
insert("\u001c", "insertText");
if (area.selectionStart !== 0 || area.selectionEnd !== 1 || area.value !== "另外") throw new Error("selection lost");
insert("新", "insertCompositionText");
if (area.value !== "新外") throw new Error("composition lost");
insert("\u001d", "insertFromPaste");
if (area.value !== "新\u001d外") throw new Error("paste altered");
return "Passed system WebKit composer cases";
