const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function waitFor(test, name) {
  for (let i = 0; i < 120; i++) {
    const value = test();
    if (value) return value;
    await sleep(30);
  }
  throw new Error(name + ": " + document.body.innerText.slice(0, 480));
}
const q = selector => document.querySelector(selector);
const turnButtons = () => [...document.querySelectorAll('button[aria-label="Fork from here"]')];
const source = "codex:019a7f3e-raw-log";
const composer = () => q("textarea[data-composer]")?.dataset.composer;
await waitFor(() => composer() === source && turnButtons().length === 2, "source turns");
const first = turnButtons()[0].closest("[data-item-id]").dataset.itemId;
turnButtons()[0].click();
await waitFor(() => composer() && composer() !== source && turnButtons().length === 1, "branch prefix");
const child = composer();
q("h1").dispatchEvent(new MouseEvent("dblclick", {bubbles:true}));
const rename = await waitFor(() => q('input[aria-label="Rename thread"]'), "rename");
rename.value = "Trial 412";
rename.dispatchEvent(new KeyboardEvent("keydown", {key:"Enter", bubbles:true}));
await waitFor(() => q('h1')?.innerText === "Trial 412", "renamed");
const group = await waitFor(() => q('[aria-label="Branches"][aria-expanded="true"]'), "sidebar group");
const childRow = () => q('button[title="Trial 412"][aria-current="page"]');
await waitFor(childRow, "branch row");
group.click();
await waitFor(() => !childRow(), "collapsed");
q('[aria-label="Branches"][aria-expanded="false"]').click();
await waitFor(childRow, "expanded");
q('button[title="Open parent session"]').click();
await waitFor(() => composer() === source && turnButtons().length === 2, "source intact");
const branchLink = await waitFor(() => q(`[data-item-id="${first}"] button[title="Trial 412"]`), "fork link");
await sleep(500);
const rect = branchLink.getBoundingClientRect();
if (rect.top < 0 || rect.bottom > window.innerHeight) throw new Error("source not visible " + rect.top);
branchLink.click();
await waitFor(() => composer() === child, "forward navigation");
const branch = await waitFor(childRow, "reopened");
branch.querySelector('[aria-label="Archive"]').click();
await waitFor(() => !q('[aria-label="Branches"]'), "archived only branch");
return "prefix, rename, fold, source, branch, archive";
