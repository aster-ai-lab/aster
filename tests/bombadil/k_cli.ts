// The external driver removes a command only after verifying the real process.
import { eventually } from "@antithesishq/bombadil";
import { actions, extract } from "@antithesishq/bombadil/external";

type Snapshot = {
  pending: string[];
  total: number;
  completed: number;
  last: string | null;
  receipt: string | null;
};

const state = extract((value: Snapshot) => value);
export const command = actions(() => state.current.pending);

// Remember every invalid transition. A later complete state cannot erase it.
let valid = true;
let previous: Snapshot | undefined;
export const coverage = eventually(() => {
  const s = state.current;
  valid = valid && s.total > 0 && s.pending.length + s.completed === s.total &&
    new Set(s.pending).size === s.pending.length;
  if (!previous) {
    valid = valid && s.completed === 0 && s.last === null && s.receipt === null;
  } else {
    const expected = previous.pending.filter(name => name !== s.last);
    valid = valid && s.total === previous.total && s.completed === previous.completed + 1 &&
      expected.length === s.pending.length && expected.every((name, i) => s.pending[i] === name) &&
      typeof s.receipt === "string" && /^[0-9a-f]{64}$/.test(s.receipt);
  }
  previous = s;
  return valid && s.completed === s.total;
});
