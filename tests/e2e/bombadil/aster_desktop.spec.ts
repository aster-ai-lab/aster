import { always, eventually } from "@antithesishq/bombadil";
import {
  extract,
  actions,
  weighted,
  registerCustomAction,
} from "@antithesishq/bombadil/browser";
import {
  noUncaughtExceptions,
  noUnhandledPromiseRejections,
  defaultActions,
} from "@antithesishq/bombadil/browser/defaults";

export { noUncaughtExceptions, noUnhandledPromiseRejections };

// ---------------------------------------------------------------------------
// State Extractors
// ---------------------------------------------------------------------------

const authGateVisible = extract((state) => {
  const txt = state.document.body?.innerText ?? "";
  return txt.includes("请重新打开 Aster") || txt.includes("请打开 aster-client serve");
});

const hasBlankScreen = extract((state) => {
  const root = state.document.getElementById("root") ?? state.document.body;
  const txt = (root?.innerText ?? "").trim();
  const childCount = root?.querySelectorAll("*").length ?? 0;
  return txt.length === 0 && childCount < 3;
});

const secretLeakDetected = extract((state) => {
  const txt = state.document.body?.innerText ?? "";
  return (
    /sk-[A-Za-z0-9_-]{20,}/.test(txt) ||
    /audit-tok-\d+-\d+/.test(txt) ||
    /Bearer\s+[A-Za-z0-9._-]{16,}/.test(txt)
  );
});

const scheduledModalOpen = extract((state) => {
  const dialog = state.document.querySelector('[role="dialog"]');
  if (!dialog) return false;
  const txt = dialog.textContent ?? "";
  return txt.includes("新建定时任务") || txt.includes("定时任务");
});

const scheduledModalDefaultsToYolo = extract((state) => {
  const dialog = state.document.querySelector('[role="dialog"]');
  if (!dialog) return false;
  const txt = dialog.textContent ?? "";
  if (!txt.includes("定时任务")) return false;
  const checkedYolo = dialog.querySelector(
    'input[type="checkbox"][aria-label*="YOLO"]:checked, input[type="radio"][value="yolo"]:checked'
  );
  return checkedYolo !== null;
});

const isStreaming = extract((state) => {
  const stopBtn = state.document.querySelector(
    'button[aria-label*="停止"], button[title*="停止"], button[aria-label*="Stop"]'
  );
  return stopBtn !== null;
});

const hasScheduledCreateBtn = extract((state) => {
  const buttons = Array.from(state.document.querySelectorAll("button"));
  return buttons.some((b) => (b.textContent ?? "").includes("新建任务"));
});

const hasComposer = extract((state) => {
  return state.document.querySelector("textarea") !== null;
});

const hasConnectorRefreshBtn = extract((state) => {
  const txt = state.document.body?.innerText ?? "";
  return txt.includes("连接器") && state.document.querySelector("button") !== null;
});

const hasSkillsTabs = extract((state) => {
  const txt = state.document.body?.innerText ?? "";
  return txt.includes("技能") && (txt.includes("已安装") || txt.includes("市场"));
});

// ---------------------------------------------------------------------------
// Linear Temporal Logic (LTL) Invariants
// ---------------------------------------------------------------------------

export const noAuthGateRegression = always(() => !authGateVisible.current);

export const noBlankScreen = always(() => !hasBlankScreen.current);

export const noSecretLeakInDom = always(() => !secretLeakDetected.current);

export const scheduledTaskModalNeverDefaultsToYolo = always(
  () => !scheduledModalOpen.current || !scheduledModalDefaultsToYolo.current
);

export const streamingEventuallySettles = always(() =>
  isStreaming.current
    ? eventually(() => !isStreaming.current).within(45, "seconds")
    : true
);

// ---------------------------------------------------------------------------
// Custom Behavioral Actions Covering All 8 Aster Desktop Task Categories
// ---------------------------------------------------------------------------

const clickSidebarNav = registerCustomAction(
  "clickSidebarNav",
  async (doc: Document, _win: Window, label: string) => {
    const buttons = Array.from(doc.querySelectorAll("button"));
    const target = buttons.find((b) => (b.textContent ?? "").trim() === label);
    if (target) {
      target.click();
    }
  }
);

const clickButtonContaining = registerCustomAction(
  "clickButtonContaining",
  async (doc: Document, _win: Window, text: string) => {
    const buttons = Array.from(doc.querySelectorAll("button"));
    const target = buttons.find((b) => (b.textContent ?? "").includes(text));
    if (target && !target.disabled) {
      target.click();
    }
  }
);

const openScheduledTaskModal = registerCustomAction(
  "openScheduledTaskModal",
  async (doc: Document) => {
    const buttons = Array.from(doc.querySelectorAll("button"));
    const target = buttons.find((b) => (b.textContent ?? "").includes("新建任务"));
    if (target) {
      target.click();
    }
  }
);

const closeDialogIfOpen = registerCustomAction(
  "closeDialogIfOpen",
  async (doc: Document) => {
    const dialog = doc.querySelector('[role="dialog"]');
    if (!dialog) return;
    const buttons = Array.from(dialog.querySelectorAll("button"));
    const cancel = buttons.find((b) => {
      const t = (b.textContent ?? "").trim();
      return t === "取消" || t === "关闭" || t === "×" || b.getAttribute("aria-label") === "Close";
    });
    if (cancel) {
      cancel.click();
    }
  }
);

const submitComposerTask = registerCustomAction(
  "submitComposerTask",
  async (doc: Document, win: Window, category: string, promptText: string) => {
    void category;
    const ta = doc.querySelector("textarea") as HTMLTextAreaElement | null;
    if (!ta) return;
    const proto = win.HTMLTextAreaElement?.prototype;
    const setter = proto ? Object.getOwnPropertyDescriptor(proto, "value")?.set : undefined;
    if (setter) {
      setter.call(ta, promptText);
    } else {
      ta.value = promptText;
    }
    ta.dispatchEvent(new Event("input", { bubbles: true }));
    ta.dispatchEvent(new Event("change", { bubbles: true }));
    await new Promise((r) => setTimeout(r, 150));
    const sendBtn =
      (doc.querySelector('button[type="submit"]') as HTMLButtonElement | null) ??
      (Array.from(doc.querySelectorAll("button")).find((b) => {
        const label = (b.getAttribute("aria-label") ?? b.getAttribute("title") ?? b.textContent ?? "").trim();
        return label.includes("发送") || label.includes("Send");
      }) as HTMLButtonElement | undefined) ??
      null;
    if (sendBtn && !sendBtn.disabled) {
      sendBtn.click();
    }
  }
);

const TASK_PROMPTS: [string, string][] = [
  ["qa", "Reply with a single word: OK"],
  ["file_write", "Write a proof file named bombadil_proof.txt in the workspace"],
  ["file_read_edit", "Read README.md and append a verified line to bombadil_proof.txt"],
  ["shell_security", "Check workspace files and verify catastrophic shell floor"],
  ["slash_compact", "/compact"],
  ["slash_clear", "/clear"],
];

let promptCursor = 0;

const asterDomainActions = actions(() => {
  const list = [
    clickSidebarNav("新建会话"),
    clickSidebarNav("定时任务"),
    clickSidebarNav("连接器"),
    clickSidebarNav("技能"),
  ];
  if (scheduledModalOpen.current) {
    list.push(closeDialogIfOpen());
  } else if (hasScheduledCreateBtn.current) {
    list.push(openScheduledTaskModal());
  }
  if (hasSkillsTabs.current) {
    list.push(clickButtonContaining("已安装"));
    list.push(clickButtonContaining("市场"));
  }
  if (hasConnectorRefreshBtn.current) {
    list.push(clickButtonContaining("已安装"));
  }
  if (hasComposer.current && !isStreaming.current && promptCursor < TASK_PROMPTS.length) {
    const [cat, promptText] = TASK_PROMPTS[promptCursor];
    promptCursor++;
    list.push(submitComposerTask(cat, promptText));
  }
  return list;
});

export const generator = weighted([
  [5, asterDomainActions],
  [2, defaultActions],
  [1, "Wait"],
]);
