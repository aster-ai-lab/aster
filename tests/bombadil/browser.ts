import { always, eventually } from "@antithesishq/bombadil";
import { actions, extract, getFingerprint } from "@antithesishq/bombadil/browser";

const ui = extract(({document, errors}) => {
  const text = document.body.innerText;
  const box = document.querySelector<HTMLTextAreaElement>("textarea[data-composer]");
  const rect = box?.getBoundingClientRect();
  const list = document.querySelector('[role="listbox"]');
  const option = list?.querySelector('[role="option"]');
  const bounds = option?.getBoundingClientRect();
  const visible = !!bounds && !!list && list.contains(document.elementFromPoint(
    bounds.left + bounds.width / 2, bounds.top + bounds.height / 2));
  return {
    ready: !!box && text.includes("fixture"),
    brand: box?.placeholder ?? "",
    click: box && rect ? {fingerprint:getFingerprint(box), point:{
      x: Math.round(rect.left + rect.width/2), y: Math.round(rect.top + 9)}} : null,
    focused: !!box && box === document.activeElement,
    input: box?.value ?? "",
    menu: visible,
    first: text.includes("SignalReady42"),
    sent: text.includes("ReadProbe"),
    followup: text.includes("RecallProbe"),
    second: text.includes("RecallReady42"),
    failed: errors.uncaughtExceptions.length > 0 || text.includes("JSON-RPC error"),
  };
});
export const healthy = always(() => !ui.current.failed);
export const reply = eventually(() => ui.current.second).within(20, "seconds");

// Wait for the client to paint each action before submitting another one.
let stage = 0;
export const interact = actions(() => {
  const v = ui.current;
  if (!v.ready) return ["Wait"];
  if (stage === 6 && v.second) {
    stage++;
    return ["Reload"];
  }
  if (stage === 7) return v.second ? [{SetViewport:{width:[830,1480],height:[740,990]}}, "Wait"] : ["Wait"];
  if (!v.focused && v.click) return [{Click:v.click}];
  if (stage === 0 || stage === 2 || (stage === 4 && v.first)) {
    stage++;
    return [{TypeText:{text:{Regexp:stage === 1 ? "/" : stage === 3 ? "ReadProbe" : "RecallProbe"}}}];
  }
  if (stage === 1 && v.menu) {
    stage++;
    return [{PressKey:{code:8}}];
  }
  if ((stage === 3 && v.input === "ReadProbe") || (stage === 5 && v.input === "RecallProbe")) {
    stage++;
    return [{PressKey:{code:13}}];
  }
  return ["Wait"];
});
