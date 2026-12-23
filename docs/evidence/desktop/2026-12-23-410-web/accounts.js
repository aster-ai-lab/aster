const q = selector => document.querySelector(selector);
const button = label => q('[role="switch"][aria-label="' + label + '"]');
const accounts = () => q('button[aria-label="Subscription accounts"]');
const deny = () => button("Block all account imports");
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function waitFor(test, name) {
  for (let i = 0; i < 160; i++) {
    if (test()) return;
    await sleep(35);
  }
  throw new Error(name + " " + document.body.innerText.slice(0, 620));
}
function disabled(el) {
  return el.disabled || el.getAttribute("aria-disabled") === "true";
}
function checked(el) {
  return el.getAttribute("aria-checked") === "true";
}
await waitFor(accounts, "accounts");
if (accounts().getAttribute("aria-expanded") !== "true") accounts().click();
await waitFor(() => button("Cursor") && !disabled(button("Cursor")), "individual enabled");
if (checked(deny())) throw new Error("unexpected initial deny");
button("Cursor").click();
await waitFor(() => checked(button("Cursor")) && !disabled(deny()), "Cursor selected");
deny().click();
await waitFor(() => checked(deny()) && !disabled(deny()), "block saved");
for (const label of ["Cursor", "Codex", "Grok"]) {
  if (!disabled(button(label)) || checked(button(label))) throw new Error("active " + label);
}
deny().click();
await waitFor(() => !checked(deny()) && !disabled(button("Cursor")), "unblocked");
if (checked(button("Cursor"))) throw new Error("request was restored");
return "enabled Cursor, blocked all three switches, cleared grant retained after unblocking";
