// Refusals are a separate property of the terminal, never successful commands.
import { eventually } from "@antithesishq/bombadil";
import { extract, actions } from "@antithesishq/bombadil/external";

type Snapshot = {
  remaining: string[];
  passed: string[];
  total: number;
  receipt: string | null;
  outcome: "local" | "agent" | "rejected" | null;
};
const view = extract((s: Snapshot) => s);
export const command = actions(() => view.current.remaining);

let valid = true;
let local = 0, agent = 0, rejected = 0;
export const covered = eventually(() => {
  const { remaining, passed, total, receipt, outcome } = view.current;
  if (outcome === "local") local++;
  if (outcome === "agent") agent++;
  if (outcome === "rejected") rejected++;
  valid = valid && total === 110 && passed.length + remaining.length === total &&
    new Set([...passed, ...remaining]).size === total &&
    (outcome === "rejected") === (passed[passed.length - 1] === "share") &&
    passed.length === local + agent + rejected &&
    (passed.length === 0 ? receipt === null && outcome === null :
      typeof receipt === "string" && /^[0-9a-f]{64}$/.test(receipt));
  return valid && local === 71 && agent === 38 && rejected === 1;
});
