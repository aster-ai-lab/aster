// Every transition consumes one scenario and appends its verified receipt.
import { eventually } from "@antithesishq/bombadil";
import { actions, extract } from "@antithesishq/bombadil/external";

type State = {pending: string[], completed: string[], receipts: string[]};
const state = extract((s: State) => s);
export const scenario = actions(() => state.current.pending);

let previous: State | undefined;
let valid = true;
export const complete = eventually(() => {
  const s = state.current;
  const n = s.completed.length;
  valid = valid && n === s.receipts.length &&
    new Set([...s.pending, ...s.completed]).size === s.pending.length + n;
  if (previous) {
    const last = s.completed[n - 1];
    const remaining = previous.pending.filter(x => x !== last);
    valid = valid && n === previous.completed.length + 1 && previous.pending.includes(last) &&
      remaining.length === s.pending.length && remaining.every((v, i) => s.pending[i] === v) &&
      previous.completed.every((v, i) => s.completed[i] === v) &&
      previous.receipts.every((v, i) => s.receipts[i] === v) && /^[a-f0-9]{64}$/.test(s.receipts[n - 1]);
  } else {
    valid = valid && n === 0 && s.pending.length > 0;
  }
  previous = s;
  return valid && s.pending.length === 0;
});
