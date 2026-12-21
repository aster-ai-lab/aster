import type { Editor } from '@tiptap/core';
import { closeHistory } from '@tiptap/pm/history';
import type { Transaction } from '@tiptap/pm/state';
import type {
  MarkdownSourceEdit,
  MarkdownSourceSelection,
} from './editors/markdown-source-commands';
import { replaceMarkdownSourceSelection } from './editors/markdown-source-commands';
import { replaceDocumentPlainTextRange } from './work-document-selection-menu';
import type {
  WorkAgentAnchorRect,
  WorkAgentPresence,
} from './work-agent-request';
import type { WorkDocumentSelectionMenuIcon } from './work-document-selection-menu';
import type { WorkMarkdownContent } from './work-types';

const SURROUNDING_TEXT_LIMIT = 2_000;

export type WorkMarkdownSelectionMenuIcon = WorkDocumentSelectionMenuIcon;

export type WorkMarkdownSelectionCommandFailure =
  | 'command-rejected'
  | 'editor-unavailable'
  | 'invalid-text'
  | 'read-only'
  | 'stale-selection';

export type WorkMarkdownSelectionCommandResult =
  | { applied: true }
  | {
      applied: false;
      reason: WorkMarkdownSelectionCommandFailure;
    };

export interface WorkMarkdownSelectionCommands {
  captureCurrentText?():
    | {
        text: string;
        replaceText(text: string): WorkMarkdownSelectionCommandResult;
      }
    | undefined;
  setAgentPresence?(presence: WorkAgentPresence | null): void;
  getAnchorRect?(): WorkAgentAnchorRect | null;
  subscribeAnchor?(listener: () => void): () => void;
  locateText?(): boolean;
  restoreFocus?(): void;
  copyText(): Promise<boolean>;
  insertAfter(text: string): WorkMarkdownSelectionCommandResult;
  insertBefore(text: string): WorkMarkdownSelectionCommandResult;
  replaceText(text: string): WorkMarkdownSelectionCommandResult;
}

export interface MarkdownSourceMutation {
  from: number;
  to: number;
  delta: number;
}

/**
 * Computes the exact edited span in `previous` anchored by the post-edit
 * collapsed caret. Returns `null` whenever the edit is ambiguous or non-local
 * so callers fail closed instead of guessing across duplicate paragraphs.
 */
export function computeMarkdownSourceEditRange(
  previous: string,
  next: string,
  selection: MarkdownSourceSelection,
): MarkdownSourceMutation | null {
  if (previous === next) return { from: selection.start, to: selection.start, delta: 0 };
  if (selection.start !== selection.end) return null;
  const cursor = selection.end;
  if (cursor < 0 || cursor > next.length) return null;
  const delta = next.length - previous.length;
  const prevTailStart = cursor - delta;
  if (prevTailStart < 0 || prevTailStart > previous.length) return null;
  if (previous.slice(prevTailStart) !== next.slice(cursor)) return null;
  const maxPrefix = Math.min(prevTailStart, cursor);
  let prefix = 0;
  while (prefix < maxPrefix && previous.charCodeAt(prefix) === next.charCodeAt(prefix)) {
    prefix += 1;
  }
  return {
    from: prefix,
    to: prevTailStart,
    delta,
  };
}

export interface WorkMarkdownSelectionSnapshot {
  selection: {
    surface: 'source' | 'visual';
    from: number;
    to: number;
    text: string;
    rawText: string;
    beforeText: string;
    afterText: string;
  };
  document: {
    content: WorkMarkdownContent;
    markdown: string;
    text: string;
  };
}

export interface WorkMarkdownSelectionContext
  extends WorkMarkdownSelectionSnapshot {
  commands: WorkMarkdownSelectionCommands;
}

export interface WorkMarkdownSelectionMenuItem {
  id: string;
  label: string;
  icon?: WorkMarkdownSelectionMenuIcon;
  shortcut?: string;
  ariaKeyShortcut?: string;
  danger?: boolean;
  disabled?: boolean;
  separatorBefore?: boolean;
  onSelect(context: WorkMarkdownSelectionContext): void | Promise<void>;
}

export type WorkGetMarkdownSelectionMenuItems = (
  context: WorkMarkdownSelectionSnapshot,
) => readonly WorkMarkdownSelectionMenuItem[];

export interface WorkMarkdownSelectionAction {
  context: WorkMarkdownSelectionContext;
  dispose(): void;
}

export function createWorkMarkdownSourceSelectionSnapshot(
  markdown: string,
  selection: MarkdownSourceSelection,
  content: WorkMarkdownContent,
): WorkMarkdownSelectionSnapshot | null {
  const from = Math.max(0, Math.min(markdown.length, selection.start));
  const to = Math.max(from, Math.min(markdown.length, selection.end));
  const rawText = markdown.slice(from, to);
  const text = rawText.trim();
  if (!text) return null;
  return {
    selection: {
      surface: 'source',
      from,
      to,
      text,
      rawText,
      beforeText: markdown.slice(0, from).slice(-SURROUNDING_TEXT_LIMIT),
      afterText: markdown.slice(to).slice(0, SURROUNDING_TEXT_LIMIT),
    },
    document: {
      content:
        content.markdown === markdown ? content : { ...content, markdown },
      markdown,
      text: markdown,
    },
  };
}

export function createWorkMarkdownVisualSelectionSnapshot(
  editor: Editor,
  content: WorkMarkdownContent,
): WorkMarkdownSelectionSnapshot | null {
  const { from, to, empty } = editor.state.selection;
  if (empty) return null;
  const rawText = editor.state.doc.textBetween(from, to, '\n');
  const text = rawText.trim();
  if (!text) return null;
  const markdown = editor.getMarkdown();
  return {
    selection: {
      surface: 'visual',
      from,
      to,
      text,
      rawText,
      beforeText: editor.state.doc
        .textBetween(0, from, '\n')
        .slice(-SURROUNDING_TEXT_LIMIT),
      afterText: editor.state.doc
        .textBetween(to, editor.state.doc.content.size, '\n')
        .slice(0, SURROUNDING_TEXT_LIMIT),
    },
    document: {
      content:
        content.markdown === markdown ? content : { ...content, markdown },
      markdown,
      text: editor.state.doc.textBetween(
        0,
        editor.state.doc.content.size,
        '\n',
      ),
    },
  };
}

export function createWorkMarkdownSourceSelectionAction(
  snapshot: WorkMarkdownSelectionSnapshot,
  getMarkdown: () => string,
  applyEdit: (edit: MarkdownSourceEdit) => boolean,
  options?: {
    subscribeSourceChange?: (
      listener: (mutation: MarkdownSourceMutation | null) => void,
    ) => () => void;
    locateRange?: (from: number, to: number) => boolean;
    restoreFocus?: () => void;
    setPresence?: (
      range: { from: number; to: number } | null,
      presence: WorkAgentPresence | null,
    ) => void;
    getAnchorRect?: (range: { from: number; to: number }) => WorkAgentAnchorRect | null;
    subscribeAnchor?: (listener: () => void) => () => void;
  },
): WorkMarkdownSelectionAction {
  let from = snapshot.selection.from;
  let to = snapshot.selection.to;
  const original = { text: snapshot.selection.rawText };
  let current = original;
  let lost = false;
  let applyingSelf = false;
  let disposed = false;
  const unsubscribe = options?.subscribeSourceChange?.((mutation) => {
    if (applyingSelf || lost || disposed) return;
    if (!mutation) {
      lost = true;
      return;
    }
    if (mutation.from === mutation.to && mutation.delta === 0) return;
    if (mutation.to < from) {
      from += mutation.delta;
      to += mutation.delta;
      if (from < 0 || to < from || getMarkdown().slice(from, to) !== current.text) {
        lost = true;
      }
      return;
    }
    if (mutation.from > to) {
      if (getMarkdown().slice(from, to) !== current.text) {
        lost = true;
      }
      return;
    }
    // Strictly inside [from, to] without crossing either boundary: advance the
    // revision so the old proposal can never apply (even if edited back), while
    // allowing explicit "Use current text" recovery. Boundary-crossing edits fail
    // closed so a sliding identical paragraph can never enter [from, to].
    if (mutation.from >= from && mutation.to <= to) {
      to += mutation.delta;
      const markdown = getMarkdown();
      if (from < 0 || from >= to || to > markdown.length) {
        lost = true;
        return;
      }
      const nextText = markdown.slice(from, to);
      if (!nextText.trim()) {
        lost = true;
        return;
      }
      current = { text: nextText };
      return;
    }
    lost = true;
  });
  const currentSelection = (
    expected: typeof original,
  ): MarkdownSourceSelection | WorkMarkdownSelectionCommandFailure => {
    if (disposed) return 'editor-unavailable';
    if (lost || expected !== current) return 'stale-selection';
    const markdown = getMarkdown();
    if (from < 0 || to < from || to > markdown.length || markdown.slice(from, to) !== expected.text) {
      return 'stale-selection';
    }
    return { start: from, end: to, direction: 'none' };
  };
  const editText = (
    text: string,
    placement: 'after' | 'before' | 'replace',
    expected = original,
  ): WorkMarkdownSelectionCommandResult => {
    if (typeof text !== 'string' || (placement !== 'replace' && !text)) {
      return { applied: false, reason: 'invalid-text' };
    }
    const selection = currentSelection(expected);
    if (typeof selection === 'string') {
      return { applied: false, reason: selection };
    }
    const editSelection =
      placement === 'before'
        ? { ...selection, end: selection.start }
        : placement === 'after'
          ? { ...selection, start: selection.end }
          : selection;
    const edit = replaceMarkdownSourceSelection(
      getMarkdown(),
      editSelection,
      text,
    );
    applyingSelf = true;
    let applied = false;
    try {
      applied = applyEdit(edit);
    } finally {
      applyingSelf = false;
    }
    if (!applied) {
      return { applied: false, reason: 'command-rejected' };
    }
    if (placement === 'before') {
      from += text.length;
      to += text.length;
    } else if (placement === 'replace') {
      to = from + text.length;
      current = { text };
    }
    return { applied: true };
  };
  return {
    context: {
      ...snapshot,
      commands: {
        captureCurrentText: () => {
          const revision = current;
          if (typeof currentSelection(revision) === 'string' || !revision.text.trim()) {
            return undefined;
          }
          return {
            text: revision.text,
            replaceText: (text) => editText(text, 'replace', revision),
          };
        },
        ...(options?.setPresence
          ? {
              setAgentPresence: (presence: WorkAgentPresence | null) => {
                if (disposed || !presence || presence.state === 'idle' || lost) {
                  options.setPresence?.(null, null);
                  return;
                }
                options.setPresence?.({ from, to }, presence);
              },
            }
          : {}),
        ...(options?.getAnchorRect
          ? {
              getAnchorRect: () => {
                if (disposed || lost || from < 0 || to < from) return null;
                return options.getAnchorRect!({ from, to });
              },
            }
          : {}),
        ...(options?.subscribeAnchor
          ? { subscribeAnchor: options.subscribeAnchor }
          : {}),
        ...(options?.locateRange
          ? {
              locateText: () => {
                const selection = currentSelection(current);
                if (typeof selection === 'string') return false;
                return options.locateRange!(selection.start, selection.end);
              },
            }
          : {}),
        ...(options?.restoreFocus ? { restoreFocus: options.restoreFocus } : {}),
        copyText: () => copyMarkdownSelection(snapshot.selection.rawText),
        insertAfter: (text) => editText(text, 'after'),
        insertBefore: (text) => editText(text, 'before'),
        replaceText: (text) => editText(text, 'replace'),
      },
    },
    dispose: () => {
      if (disposed) return;
      disposed = true;
      options?.setPresence?.(null, null);
      unsubscribe?.();
    },
  };
}

export function createWorkMarkdownVisualSelectionAction(
  editor: Editor,
  snapshot: WorkMarkdownSelectionSnapshot,
): WorkMarkdownSelectionAction {
  let from = snapshot.selection.from;
  let to = snapshot.selection.to;
  const original = { text: snapshot.selection.rawText };
  let current = original;
  let lost = false;
  let disposed = false;
  const applyTransaction = (transaction: Transaction) => {
    if (!transaction.docChanged || lost || disposed) return;
    const mappedFrom = transaction.mapping.mapResult(from, 1);
    const mappedTo = transaction.mapping.mapResult(to, -1);
    from = mappedFrom.pos;
    to = mappedTo.pos;
    lost = mappedFrom.deletedAcross || mappedTo.deletedAcross || from >= to;
    if (lost) return;
    const text = transaction.doc.textBetween(from, to, '\n');
    if (!text.trim()) {
      lost = true;
      return;
    }
    if (text !== current.text) {
      current = { text };
    }
  };
  const handleTransaction = ({
    transaction,
    appendedTransactions,
  }: {
    transaction: Transaction;
    appendedTransactions?: Transaction[];
  }) => {
    applyTransaction(transaction);
    for (const appended of appendedTransactions ?? []) {
      applyTransaction(appended);
    }
  };
  editor.on('transaction', handleTransaction);
  const currentRange = (
    expected: typeof original,
  ): { from: number; to: number } | WorkMarkdownSelectionCommandFailure => {
    if (disposed || editor.isDestroyed) return 'editor-unavailable';
    if (!editor.isEditable) return 'read-only';
    if (
      lost ||
      expected !== current ||
      from < 0 ||
      to < from ||
      to > editor.state.doc.content.size ||
      editor.state.doc.textBetween(from, to, '\n') !== expected.text
    ) {
      return 'stale-selection';
    }
    return { from, to };
  };
  const editText = (
    text: string,
    placement: 'after' | 'before' | 'replace',
    expected = original,
  ): WorkMarkdownSelectionCommandResult => {
    if (typeof text !== 'string' || (placement !== 'replace' && !text)) {
      return { applied: false, reason: 'invalid-text' };
    }
    const range = currentRange(expected);
    if (typeof range === 'string') {
      return { applied: false, reason: range };
    }
    const editRange =
      placement === 'before'
        ? { from: range.from, to: range.from }
        : placement === 'after'
          ? { from: range.to, to: range.to }
          : range;
    editor.view.dispatch(closeHistory(editor.state.tr));
    const cursor = editor.state.selection;
    const keepCursor =
      placement === 'replace' &&
      (cursor.to < range.from || cursor.from > range.to);
    const applied = replaceDocumentPlainTextRange(editor, editRange, text, {
      focus: !keepCursor,
      inheritMarks: true,
      updateSelection: !keepCursor,
    });
    if (applied) {
      if (placement === 'replace') current = { text };
      editor.view.dispatch(closeHistory(editor.state.tr));
    }
    return applied
      ? { applied: true }
      : { applied: false, reason: 'command-rejected' };
  };
  return {
    context: {
      ...snapshot,
      commands: {
        captureCurrentText: () => {
          const revision = current;
          if (typeof currentRange(revision) === 'string' || !revision.text.trim()) {
            return undefined;
          }
          return {
            text: revision.text,
            replaceText: (text) => editText(text, 'replace', revision),
          };
        },
        getAnchorRect: () => {
          if (disposed || editor.isDestroyed || !editor.view.dom.isConnected || lost) {
            return null;
          }
          const clipEl =
            editor.view.dom.closest<HTMLElement>('.work-markdown-pane.visual') ??
            editor.view.dom.closest<HTMLElement>('.work-markdown-editor') ??
            editor.view.dom;
          const clipDom = clipEl.getBoundingClientRect();
          if (clipDom.width <= 0 || clipDom.height <= 0) return null;
          const clipRect = {
            left: clipDom.left,
            top: clipDom.top,
            right: clipDom.right,
            bottom: clipDom.bottom,
          };
          const docSize = editor.state.doc.content.size;
          if (from < 0 || to < from || to > docSize) return null;
          try {
            const c1 = editor.view.coordsAtPos(from);
            const c2 = editor.view.coordsAtPos(to);
            const left = Math.min(c1.left, c2.left);
            const top = Math.min(c1.top, c2.top);
            const right = Math.max(c1.right, c2.right);
            const bottom = Math.max(c1.bottom, c2.bottom);
            const visible =
              bottom > clipRect.top + 4 &&
              top < clipRect.bottom - 4 &&
              right > clipRect.left + 4 &&
              left < clipRect.right - 4;
            return {
              left,
              top,
              width: Math.max(12, right - left),
              height: Math.max(18, bottom - top),
              clipRect,
              visible,
            };
          } catch {
            return null;
          }
        },
        subscribeAnchor: (listener) => {
          if (disposed || editor.isDestroyed) return () => {};
          let rafId = 0;
          const notify = () => {
            if (rafId) return;
            rafId = requestAnimationFrame(() => {
              rafId = 0;
              listener();
            });
          };
          const pane =
            editor.view.dom.closest<HTMLElement>('.work-markdown-pane.visual') ??
            editor.view.dom.closest<HTMLElement>('.work-markdown-editor');
          pane?.addEventListener('scroll', notify, { passive: true, capture: true });
          window.addEventListener('resize', notify, { passive: true });
          editor.on('transaction', notify);
          let observer: ResizeObserver | undefined;
          if (pane && typeof ResizeObserver !== 'undefined') {
            observer = new ResizeObserver(notify);
            observer.observe(pane);
          }
          return () => {
            if (rafId) cancelAnimationFrame(rafId);
            pane?.removeEventListener('scroll', notify, true);
            window.removeEventListener('resize', notify);
            editor.off('transaction', notify);
            observer?.disconnect();
          };
        },
        locateText: () => {
          const range = currentRange(current);
          if (typeof range === 'string' || !editor.view.dom.isConnected) {
            return false;
          }
          editor.view.focus();
          return editor.chain().setTextSelection(range).scrollIntoView().run();
        },
        restoreFocus: () => {
          if (editor.isDestroyed || !editor.view.dom.isConnected) return;
          editor.view.focus();
        },
        copyText: () => copyMarkdownSelection(snapshot.selection.rawText),
        insertAfter: (text) => editText(text, 'after'),
        insertBefore: (text) => editText(text, 'before'),
        replaceText: (text) => editText(text, 'replace'),
      },
    },
    dispose: () => {
      if (disposed) return;
      disposed = true;
      editor.off('transaction', handleTransaction);
    },
  };
}

async function copyMarkdownSelection(text: string): Promise<boolean> {
  try {
    if (typeof navigator === 'undefined' || !navigator.clipboard?.writeText) {
      return false;
    }
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    return false;
  }
}
