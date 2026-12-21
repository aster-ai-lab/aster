import type { Mark, Node } from '@tiptap/pm/model';
import type { Selection } from '@tiptap/pm/state';
import { useCallback, useState } from 'react';
import type {
  MarkdownSourceEdit,
  MarkdownSourceSelection,
} from './markdown-source-commands';

const MARKDOWN_SOURCE_HISTORY_LIMIT = 100;
const MARKDOWN_SOURCE_HISTORY_MAX_BYTES = 16 * 1024 * 1024;
const MARKDOWN_VISUAL_HISTORY_LIMIT = 16;
const MARKDOWN_VISUAL_HISTORY_MAX_LENGTH = 256 * 1024;
const MARKDOWN_TYPING_COALESCE_MS = 1_000;

export interface MarkdownVisualHistorySnapshot {
  doc: Node;
  selection: Selection;
  storedMarks: readonly Mark[] | null;
}

export interface MarkdownHistoryEdit extends MarkdownSourceEdit {
  visual?: MarkdownVisualHistorySnapshot;
}

interface MarkdownHistoryDelta {
  offset: number;
  deleteCount: number;
  insert: string;
  bytes: number;
}

interface MarkdownHistoryEntry {
  delta: MarkdownHistoryDelta;
  selection: MarkdownSourceSelection;
  visual?: MarkdownVisualHistorySnapshot;
}

interface MarkdownSourceTypingGroup {
  at: number;
  inputType?: string;
}

interface MarkdownSourceHistoryState {
  past: MarkdownHistoryEntry[];
  present: MarkdownHistoryEdit;
  future: MarkdownHistoryEntry[];
  typing: MarkdownSourceTypingGroup | null;
}

const documentHistories = new WeakMap<
  object,
  { current: MarkdownSourceHistoryState }
>();

export function useMarkdownSourceHistory(
  initialMarkdown: string,
  historyKey?: object,
) {
  const [historyRef] = useState(() => {
    const retained = historyKey && documentHistories.get(historyKey);
    const ref: { current: MarkdownSourceHistoryState } = {
      current:
        retained && retained.current.present.markdown === initialMarkdown
          ? retained.current
          : {
              past: [],
              present: {
                markdown: initialMarkdown,
                selection: collapsedSelection(0),
              },
              future: [],
              typing: null,
            },
    };
    ref.current.typing = null;
    if (historyKey) documentHistories.set(historyKey, ref);
    return ref;
  });
  const [, setVersion] = useState(0);
  const refresh = useCallback(() => setVersion((value) => value + 1), []);

  const record = useCallback(
    (
      edit: MarkdownHistoryEdit,
      options: { typing?: boolean; inputType?: string } = {},
    ): boolean => {
      const history = historyRef.current;
      const next = normalizeSnapshot(edit);
      if (next.markdown === history.present.markdown) {
        history.present = next;
        return false;
      }

      const now = Date.now();
      const coalesce =
        options.typing === true &&
        history.past.length > 0 &&
        canCoalesceTyping(history, next, options.inputType, now);
      const backDelta = computeMarkdownHistoryDelta(
        next.markdown,
        history.present.markdown,
      );
      if (coalesce) {
        const previousTop = history.past[history.past.length - 1];
        if (previousTop) {
          const composedDelta = composeMarkdownHistoryDelta(
            next.markdown,
            backDelta,
            previousTop.delta,
          );
          history.past = trimHistoryStack([
            ...history.past.slice(0, -1),
            {
              ...previousTop,
              delta: composedDelta,
            },
          ]);
        }
      } else {
        const archived: MarkdownHistoryEntry = {
          delta: backDelta,
          selection: history.present.selection,
          visual: retainableVisualSnapshot(history.present),
        };
        history.past = trimHistoryStack([...history.past, archived]);
      }
      history.present = next;
      history.future = [];
      history.typing = options.typing
        ? { at: now, inputType: options.inputType }
        : null;
      refresh();
      return true;
    },
    [refresh],
  );

  const reset = useCallback(
    (markdown: string, selection: MarkdownSourceSelection): void => {
      const next = normalizeSnapshot({ markdown, selection });
      const history = historyRef.current;
      const changed =
        history.past.length > 0 ||
        history.future.length > 0 ||
        history.present.markdown !== next.markdown;
      historyRef.current = {
        past: [],
        present: next,
        future: [],
        typing: null,
      };
      if (changed) refresh();
    },
    [refresh],
  );

  const updateSelection = useCallback(
    (selection: MarkdownSourceSelection): void => {
      const history = historyRef.current;
      const normalized = normalizeSelection(
        selection,
        history.present.markdown.length,
      );
      if (sameSelection(normalized, history.present.selection)) return;
      history.present = { ...history.present, selection: normalized };
      history.typing = null;
      refresh();
    },
    [refresh],
  );

  const updateVisual = useCallback((visual: MarkdownVisualHistorySnapshot) => {
    const history = historyRef.current;
    const previous = history.present.visual;
    // Selection updates can arrive before the matching document update.
    if (previous && !previous.doc.eq(visual.doc)) return;
    if (previous && !previous.selection.eq(visual.selection)) {
      history.typing = null;
    }
    history.present = { ...history.present, visual };
  }, []);

  const undo = useCallback((): MarkdownHistoryEdit | null => {
    const history = historyRef.current;
    const entry = history.past.at(-1);
    if (!entry) return null;
    const { nextMarkdown, inverse } = applyMarkdownHistoryDelta(
      history.present.markdown,
      entry.delta,
    );
    const previous: MarkdownHistoryEdit = {
      markdown: nextMarkdown,
      selection: normalizeSelection(entry.selection, nextMarkdown.length),
      visual: entry.visual,
    };
    const redoEntry: MarkdownHistoryEntry = {
      delta: inverse,
      selection: history.present.selection,
      visual: retainableVisualSnapshot(history.present),
    };
    history.past = history.past.slice(0, -1);
    history.future = trimHistoryStack([...history.future, redoEntry]);
    history.present = previous;
    history.typing = null;
    refresh();
    return previous;
  }, [refresh]);

  const redo = useCallback((): MarkdownHistoryEdit | null => {
    const history = historyRef.current;
    const entry = history.future.at(-1);
    if (!entry) return null;
    const { nextMarkdown, inverse } = applyMarkdownHistoryDelta(
      history.present.markdown,
      entry.delta,
    );
    const next: MarkdownHistoryEdit = {
      markdown: nextMarkdown,
      selection: normalizeSelection(entry.selection, nextMarkdown.length),
      visual: entry.visual,
    };
    const undoEntry: MarkdownHistoryEntry = {
      delta: inverse,
      selection: history.present.selection,
      visual: retainableVisualSnapshot(history.present),
    };
    history.future = history.future.slice(0, -1);
    history.past = trimHistoryStack([...history.past, undoEntry]);
    history.present = next;
    history.typing = null;
    refresh();
    return next;
  }, [refresh]);

  return {
    canUndo: historyRef.current.past.length > 0,
    canRedo: historyRef.current.future.length > 0,
    record,
    redo,
    reset,
    undo,
    updateSelection,
    updateVisual,
  };
}

function retainableVisualSnapshot(
  edit: MarkdownHistoryEdit,
): MarkdownVisualHistorySnapshot | undefined {
  if (!edit.visual || edit.markdown.length > MARKDOWN_VISUAL_HISTORY_MAX_LENGTH) {
    return undefined;
  }
  return edit.visual;
}

function trimHistoryStack(
  entries: MarkdownHistoryEntry[],
): MarkdownHistoryEntry[] {
  const startByLimit = Math.max(0, entries.length - MARKDOWN_SOURCE_HISTORY_LIMIT);
  let totalBytes = 0;
  let start = entries.length;
  for (let i = entries.length - 1; i >= startByLimit; i--) {
    const entryBytes = entries[i].delta.bytes;
    // Always retain the most recent transition so even a single large edit can be undone.
    if (start < entries.length && totalBytes + entryBytes > MARKDOWN_SOURCE_HISTORY_MAX_BYTES) {
      break;
    }
    totalBytes += entryBytes;
    start = i;
  }
  const trimmed = start > 0 ? entries.slice(start) : entries;
  const visualCutoff = trimmed.length - MARKDOWN_VISUAL_HISTORY_LIMIT;
  if (visualCutoff <= 0) return trimmed;
  let stripped = false;
  for (let i = 0; i < visualCutoff; i++) {
    if (trimmed[i].visual) {
      stripped = true;
      break;
    }
  }
  if (!stripped) return trimmed;
  return trimmed.map((entry, index) =>
    index < visualCutoff && entry.visual ? { ...entry, visual: undefined } : entry,
  );
}

function computeMarkdownHistoryDelta(
  from: string,
  to: string,
): MarkdownHistoryDelta {
  const minLength = Math.min(from.length, to.length);
  let prefix = 0;
  while (prefix < minLength && from.charCodeAt(prefix) === to.charCodeAt(prefix)) {
    prefix += 1;
  }
  const maxSuffix = minLength - prefix;
  let suffix = 0;
  while (
    suffix < maxSuffix &&
    from.charCodeAt(from.length - 1 - suffix) ===
      to.charCodeAt(to.length - 1 - suffix)
  ) {
    suffix += 1;
  }
  const insert = to.slice(prefix, to.length - suffix);
  return {
    offset: prefix,
    deleteCount: from.length - prefix - suffix,
    insert,
    bytes: insert.length * 2,
  };
}

function applyMarkdownHistoryDelta(
  markdown: string,
  delta: MarkdownHistoryDelta,
): { nextMarkdown: string; inverse: MarkdownHistoryDelta } {
  const replaced = markdown.slice(delta.offset, delta.offset + delta.deleteCount);
  const nextMarkdown =
    markdown.slice(0, delta.offset) +
    delta.insert +
    markdown.slice(delta.offset + delta.deleteCount);
  return {
    nextMarkdown,
    inverse: {
      offset: delta.offset,
      deleteCount: delta.insert.length,
      insert: replaced,
      bytes: replaced.length * 2,
    },
  };
}

function composeMarkdownHistoryDelta(
  currentMarkdown: string,
  first: MarkdownHistoryDelta,
  second: MarkdownHistoryDelta,
): MarkdownHistoryDelta {
  const start = Math.min(first.offset, second.offset);
  const endInMid = Math.max(
    first.offset + first.insert.length,
    second.offset + second.deleteCount,
  );
  const endInCurrent = endInMid - first.insert.length + first.deleteCount;
  const sourceSlice = currentMarkdown.slice(start, endInCurrent);
  const midSlice =
    currentMarkdown.slice(start, first.offset) +
    first.insert +
    currentMarkdown.slice(first.offset + first.deleteCount, endInCurrent);
  const relSecondOffset = second.offset - start;
  const targetSlice =
    midSlice.slice(0, relSecondOffset) +
    second.insert +
    midSlice.slice(relSecondOffset + second.deleteCount);
  const relative = computeMarkdownHistoryDelta(sourceSlice, targetSlice);
  return {
    offset: start + relative.offset,
    deleteCount: relative.deleteCount,
    insert: relative.insert,
    bytes: relative.bytes,
  };
}

function canCoalesceTyping(
  history: MarkdownSourceHistoryState,
  next: MarkdownHistoryEdit,
  inputType: string | undefined,
  now: number,
): boolean {
  const typing = history.typing;
  if (!typing || now - typing.at > MARKDOWN_TYPING_COALESCE_MS) return false;
  if (
    !isContinuousTypingInput(typing.inputType) ||
    !isContinuousTypingInput(inputType)
  ) {
    return false;
  }
  return (
    history.present.selection.start === history.present.selection.end &&
    next.selection.start === next.selection.end
  );
}

function isContinuousTypingInput(inputType: string | undefined): boolean {
  return (
    !inputType ||
    inputType === 'insertText' ||
    inputType === 'insertCompositionText' ||
    inputType === 'insertLineBreak' ||
    inputType === 'deleteContentBackward' ||
    inputType === 'deleteContentForward'
  );
}

function normalizeSnapshot(snapshot: MarkdownHistoryEdit): MarkdownHistoryEdit {
  return {
    markdown: snapshot.markdown,
    selection: normalizeSelection(snapshot.selection, snapshot.markdown.length),
    visual: snapshot.visual,
  };
}

function normalizeSelection(
  selection: MarkdownSourceSelection,
  length: number,
): MarkdownSourceSelection {
  const start = Math.max(0, Math.min(length, selection.start));
  const end = Math.max(start, Math.min(length, selection.end));
  return { start, end, direction: selection.direction };
}

function collapsedSelection(position: number): MarkdownSourceSelection {
  return { start: position, end: position, direction: 'none' };
}

function sameSelection(
  left: MarkdownSourceSelection,
  right: MarkdownSourceSelection,
): boolean {
  return (
    left.start === right.start &&
    left.end === right.end &&
    left.direction === right.direction
  );
}
