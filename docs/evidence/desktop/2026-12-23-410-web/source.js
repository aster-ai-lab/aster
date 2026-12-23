const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function waitFor(test, name) {
  for (let i = 0; i < 150; i++) {
    const result = test();
    if (result) return result;
    await sleep(35);
  }
  throw new Error(name + " " + document.body.innerText.slice(-500));
}
const trigger = () => document.querySelector('button[aria-label="Model"]:not(:disabled)');
const choice = id => document.querySelector('button[role="option"][title="' + id + '"]');
const loaded = "Last loaded model details. Reload models after changing settings.";
const check = (node, value) => {
  if (!node.getAttribute("aria-description")?.includes(value)) throw new Error("Missing accessible description " + value);
};
await waitFor(() => trigger()?.title.includes("one/atlas"), "current model");
await sleep(500);
check(trigger(), "Credentials from configuration · one.example");
check(trigger(), loaded);
trigger().focus();
for (const type of ["pointerdown", "mousedown", "pointerup", "mouseup", "click"]) {
  const EventType = type.startsWith("pointer") ? PointerEvent : MouseEvent;
  trigger().dispatchEvent(new EventType(type, {bubbles: true, cancelable: true, button: 0, pointerType: "mouse", detail: 1}));
}
await waitFor(() => choice("two/atlas"), "model list");
if (!document.body.innerText.includes(loaded)) throw new Error("Missing reload guidance");
for (const [id, text] of [
  ["one/atlas", "Credentials from configuration · one.example"],
  ["two/atlas", "Imported Cursor account · two.example"],
  ["two/nova", "Credential source not reported · Host not reported"]
]) {
  check(choice(id), text);
  if (!choice(id).innerText.includes(text)) throw new Error("Missing visible details for " + id);
}
choice("two/atlas").click();
await waitFor(() => trigger()?.title.includes("two/atlas"), "updated selection");
check(trigger(), "Imported Cursor account · two.example");
if (trigger().title.includes("one.example")) throw new Error("Old endpoint retained");
return trigger().title;
