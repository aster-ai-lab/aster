// Materialize a single scenario per process. The offline auditor checks the
// actual actions and grid observations, independently of this generator.
import { always, eventually } from "@antithesishq/bombadil";
import { actions, extract } from "@antithesishq/bombadil/terminal";

type Step = { all: string[], none: string[], keys: string, resize: boolean, wait?: number };
const plan: Step[] = /*SCENARIO*/[];
const ui = extract(({ grid, cursor, exitStatus }) => {
  const { rows, columns } = grid.size;
  const text = Array.from({ length: rows }, (_, i) => grid.rowText(i).trimEnd()).join("\n").trim();
  const point = cursor.position;
  return {
    text, rows, columns, exit: exitStatus,
    cursorOK: !cursor.visible || (point.row >= 0 && point.row < rows && point.column >= 0 && point.column < columns),
    noRawEscapeLeak: !/\x1b\[[0-9;?]*[a-zA-Z]|\[38;2;[0-9;]+m|\[\?1049[hl]|\[200~/.test(text),
    failed: /panicked at|JSON-RPC error|Segmentation fault|fatal error|Traceback \(most recent call last\)/i.test(text),
  };
});

let index = 0;
let quiet = 0;
export const healthy = always(() => {
  const view = ui.current;
  return view.cursorOK && view.noRawEscapeLeak && !view.failed && (!view.exit || view.exit.code === 0);
});
export const completed = eventually(() => index === plan.length && ui.current.exit?.code === 0);
export const interact = actions(() => {
  const step = plan[index];
  const { text, exit } = ui.current;
  if (!exit && step && step.all.every(s => text.includes(s)) && !step.none.some(s => text.includes(s))) {
    if (quiet++ < (step.wait ?? 0)) return [{ Wait: {} }];
    quiet = 0;
    ++index;
    if (step.resize) return [{ Resize: { rows: [28, 44], columns: [93, 145] } }];
    return [{ TypeText: { Regexp: step.keys } }];
  }
  return [{ Wait: {} }];
});
