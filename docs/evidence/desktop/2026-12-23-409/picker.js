async function waitFor(selector) {
  for (let i = 0; i < 250; ++i) {
    const element = [...document.querySelectorAll(selector)].find(el => el.getClientRects().length);
    if (element) return element;
    await new Promise(resolve => setTimeout(resolve, 20));
  }
  throw new Error("Could not find " + selector + " in " + document.body.innerText.slice(-350));
}
await waitFor('textarea[data-composer="aster:019a7f3e-raw-log"]');
await new Promise(resolve => setTimeout(resolve, 600));
const trigger = await waitFor('button[aria-label="Model"]:not(:disabled)');
if (!trigger.title.includes("Atlas")) throw new Error("Wrong initial model");
trigger.focus();
await new Promise(resolve => setTimeout(resolve, 300));
for (const type of ["pointerdown", "mousedown", "pointerup", "mouseup", "click"]) {
  const EventType = type.startsWith("pointer") ? PointerEvent : MouseEvent;
  trigger.dispatchEvent(new EventType(type, {bubbles: true, cancelable: true, button: 0, pointerType: "mouse", detail: 1}));
}
const added = await waitFor('button[role="option"][title="two/nova"]');
const choices = [...document.querySelectorAll('button[role="option"]')].map(button => button.title);
if (choices.length !== 3 || !document.querySelector('[title="one/atlas"][aria-selected="true"]')) {
  throw new Error(JSON.stringify(choices));
}
added.click();
await waitFor('button[aria-label="Model"]:not(:disabled)[title*="nova" i]');
return choices;
