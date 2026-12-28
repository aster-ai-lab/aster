import { always, eventually } from "@antithesishq/bombadil";
import { actions, extract, getFingerprint } from "@antithesishq/bombadil/browser";

// Parameterized by bombadil_desktop_full.py for both fixture and live kimi-03/k3.2-flash runs.
const CFG = /*CONFIG*/{
  modelMarker: "fixture",
  firstPrompt: "ReadProbe",
  firstReply: "SignalReady42",
  secondPrompt: "RecallProbe",
  secondReply: "RecallReady42",
  fileName: "probe.txt",
  fileToken: "FIREFLY42",
  deadlineSecs: 25
};

function literalRegexp(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function pointOf(el: Element | null) {
  if (!el) return null;
  const r = el.getBoundingClientRect();
  if (r.width <= 0 || r.height <= 0) return null;
  return {
    fingerprint: getFingerprint(el),
    point: { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + Math.min(r.height / 2, 12)) }
  };
}

const ui = extract(({ document, window, errors }) => {
  const text = document.body.innerText;
  const box = document.querySelector<HTMLTextAreaElement>("textarea[data-composer]");
  const list = document.querySelector('[role="listbox"]');
  const option = list?.querySelector('[role="option"]');
  const bounds = option?.getBoundingClientRect();
  const menuVisible = !!bounds && !!list && list.contains(
    document.elementFromPoint(bounds.left + bounds.width / 2, bounds.top + bounds.height / 2)
  );
  const wsBtn = document.querySelector('button[aria-label="Open task workspace"]');
  const wsPane = document.querySelector('[data-workspace-pane]') || document.querySelector('[role="tablist"]');
  const fileRow = Array.from(document.querySelectorAll('button, [role="treeitem"], [role="button"]'))
    .find((el) => (el.textContent || "").trim() === CFG.fileName) ?? null;
  const settingsBtn = Array.from(document.querySelectorAll('a, button'))
    .find((el) => (el.getAttribute("aria-label") === "Settings" || (el.textContent || "").trim() === "Settings")) ?? null;
  const backBtn = Array.from(document.querySelectorAll('button, a'))
    .find((el) => (el.getAttribute("aria-label") || "").toLowerCase().includes("back")) ?? null;
  const threadLinks = document.querySelectorAll('a[href^="/t/"]').length;
  const onThread = window.location.pathname.startsWith("/t/");
  const onSettings = window.location.pathname.startsWith("/settings") || text.includes("Appearance");
  const busy = !!document.querySelector('button[aria-label="Stop"]');
  const overflowX = document.documentElement.scrollWidth > window.innerWidth + 16;

  return {
    ready: !!box && text.includes(CFG.modelMarker),
    brand: box?.placeholder ?? "",
    clickBox: pointOf(box),
    focused: !!box && box === document.activeElement,
    input: box?.value ?? "",
    menu: menuVisible,
    sent: text.includes(CFG.firstPrompt),
    first: text.includes(CFG.firstReply),
    followup: text.includes(CFG.secondPrompt),
    second: text.includes(CFG.secondReply),
    busy,
    wsOpen: !!wsPane && wsPane.getBoundingClientRect().width > 50,
    wsBtn: pointOf(wsBtn),
    fileRow: pointOf(fileRow),
    filePreviewVisible: text.includes(CFG.fileToken),
    settingsBtn: pointOf(settingsBtn),
    onSettings,
    backBtn: pointOf(backBtn),
    onThread,
    threadLinks,
    overflowX,
    failed: errors.uncaughtExceptions.length > 0 || text.includes("JSON-RPC error"),
  };
});

export const healthy = always(() => !ui.current.failed);
export const layoutClean = always(() => !ui.current.overflowX);
export const completed = eventually(() => ui.current.second && ui.current.onThread).within(CFG.deadlineSecs, "seconds");

let stage = 0;
export const interact = actions(() => {
  const v = ui.current;
  if (!v.ready && !v.onSettings) return ["Wait"];

  // Stage 0: Type "/" to open slash command menu
  if (stage === 0) {
    if (!v.focused && v.clickBox) return [{ Click: v.clickBox }];
    stage = 1;
    return [{ TypeText: { text: { Regexp: "/" } } }];
  }
  // Stage 1: Verify slash menu visible, backspace to close
  if (stage === 1) {
    if (!v.menu) return ["Wait"];
    stage = 2;
    return [{ PressKey: { code: 8 } }];
  }
  // Stage 2: Type first prompt (tool read)
  if (stage === 2) {
    if (!v.focused && v.clickBox) return [{ Click: v.clickBox }];
    stage = 3;
    return [{ TypeText: { text: { Regexp: literalRegexp(CFG.firstPrompt) } } }];
  }
  // Stage 3: Submit first prompt
  if (stage === 3) {
    if (!v.input.includes(CFG.firstPrompt)) return ["Wait"];
    stage = 4;
    return [{ PressKey: { code: 13 } }];
  }
  // Stage 4: Wait for first reply and idle state, then type follow-up recall prompt
  if (stage === 4) {
    if (!v.first || v.busy) return ["Wait"];
    if (!v.focused && v.clickBox) return [{ Click: v.clickBox }];
    stage = 5;
    return [{ TypeText: { text: { Regexp: literalRegexp(CFG.secondPrompt) } } }];
  }
  // Stage 5: Submit follow-up prompt
  if (stage === 5) {
    if (!v.input.includes(CFG.secondPrompt) || v.busy) return ["Wait"];
    stage = 6;
    return [{ PressKey: { code: 13 } }];
  }
  // Stage 6: Wait for second reply and idle state, then open task workspace drawer
  if (stage === 6) {
    if (!v.second || v.busy) return ["Wait"];
    if (v.wsOpen) {
      stage = 7;
      return ["Wait"];
    }
    if (v.wsBtn) {
      stage = 7;
      return [{ Click: v.wsBtn }];
    }
    stage = 8;
    return ["Wait"];
  }
  // Stage 7: Open probe.txt in workspace file preview if visible
  if (stage === 7) {
    if (!v.wsOpen) return ["Wait"];
    if (v.filePreviewVisible) {
      stage = 8;
      return ["Wait"];
    }
    if (v.fileRow) {
      stage = 75;
      return [{ Click: v.fileRow }];
    }
    return ["Wait"];
  }
  // Stage 75: Wait briefly for file preview to paint token, then proceed to Reload
  if (stage === 75) {
    if (!v.filePreviewVisible) return ["Wait"];
    stage = 8;
    return ["Wait"];
  }
  // Stage 8: Full page reload to verify K host persistence & restoration
  if (stage === 8) {
    stage = 9;
    return ["Reload"];
  }
  // Stage 9: After reload restores both replies, resize viewport across breakpoints
  if (stage === 9) {
    if (!v.ready || !v.first || !v.second) return ["Wait"];
    return [{ SetViewport: { width: [880, 1440], height: [740, 960] } }, "Wait"];
  }
  return ["Wait"];
});
