// Each action is consumed only after the real process returns a checked receipt.
import { eventually } from "@antithesishq/bombadil";
import { extract, actions } from "@antithesishq/bombadil/external";

type Snapshot = { remaining: string[], passed: string[], total: number };
const state = extract((s: Snapshot) => s);
export const operation = actions(() => state.current.remaining);
// External drivers stop when every property is decided. Accumulate prefix
// violations so an invalid intermediate state cannot be hidden by a later one.
let valid = true;
export const complete = eventually(() => {
  const { remaining, passed, total } = state.current;
  valid = valid && total > 0 && remaining.length + passed.length === total &&
    new Set([...remaining, ...passed]).size === total;
  return valid && passed.length === total;
});
