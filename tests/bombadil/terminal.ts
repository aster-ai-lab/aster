import { always, eventually } from "@antithesishq/bombadil";
import { actions, extract } from "@antithesishq/bombadil/terminal";

const ui = extract(({ grid, exitStatus }) => {
  const text = Array.from({length: grid.size.rows}, (_, i) => grid.rowText(i)).join("\n");
  return {
    ready: text.includes("Add a follow-up") || text.includes("Enter:send"),
    menu: text.includes("/help") || text.includes("/model") || text.includes("/compact"),
    first: text.includes("SignalReady42"),
    second: text.includes("RecallReady42"),
    sent: text.includes("RecallProbe"),
    failed: exitStatus !== null || text.includes("panicked at") || text.includes("JSON-RPC error"),
  };
});
export const healthy = always(() => !ui.current.failed);
export const reply = eventually(() => ui.current.second).within(20, "seconds");
let stage = 0;
export const interact = actions(() => {
  const v = ui.current;
  if (v.first && v.ready && stage === 0) {
    stage++;
    return [{TypeText: {Regexp:"/"}}];
  }
  if (v.menu && stage === 1) {
    stage++;
    return [{TypeText: {Regexp:"\\x7f"}}];
  }
  if (v.ready && stage === 2 && !v.menu) {
    stage++;
    return [{TypeText: {Regexp:"RecallProbe"}}];
  }
  if (v.sent && v.ready && stage === 3) {
    stage++;
    return [{TypeText: {Regexp:"\\r"}}];
  }
  if (v.second) return [{Resize:{rows:[32,46],columns:[106,154]}}, {Wait:{}}];
  return [{Wait:{}}];
});
