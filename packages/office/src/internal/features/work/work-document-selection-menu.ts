import { Extension, type Editor } from '@tiptap/core';
import { closeHistory } from '@tiptap/pm/history';
import type { Mark, Node as ProseMirrorNode } from '@tiptap/pm/model';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { Plugin, PluginKey, TextSelection, type Transaction } from '@tiptap/pm/state';
import type {
  WorkAgentAnchorRect,
  WorkAgentPresence,
  WorkSuggestionHighlightState,
} from './work-agent-request';
import type { WorkDocumentContent, WorkDocumentNode } from './work-types';

export const selectionToolbarPluginKey = 'documentSelectionToolbar';

// View decorations never enter the document, undo history or exported file.
const suggestionKey = new PluginKey<DecorationSet>('officeSuggestion');

export const DocumentSuggestion = Extension.create({
  name: 'officeSuggestion',
  addProseMirrorPlugins() {
    return [new Plugin<DecorationSet>({
      key: suggestionKey,
      state: {
        init: () => DecorationSet.empty,
        apply(tr, previous) {
          const update = tr.getMeta(suggestionKey) as DecorationSet | undefined;
          if (update) return update;
          if (!tr.docChanged || previous === DecorationSet.empty) return previous;
          const [mark] = previous.find();
          if (!mark || mark.spec.applied) return DecorationSet.empty;
          const mapped = previous.map(tr.mapping, tr.doc);
          const [next] = mapped.find();
          return next && tr.before.slice(mark.from, mark.to).eq(tr.doc.slice(next.from, next.to))
            ? mapped
            : DecorationSet.empty;
        },
      },
      props: { decorations: state => suggestionKey.getState(state) },
    })];
  },
});

const SURROUNDING_TEXT_LIMIT = 2_000;

export type WorkDocumentSelectionMenuIcon =
  | 'copy'
  | 'language'
  | 'message'
  | 'quote'
  | 'sparkles'
  | 'wand';

export interface WorkDocumentSelectionSnapshot {
  selection: {
    from: number;
    to: number;
    text: string;
    rawText: string;
    beforeText: string;
    afterText: string;
    model: WorkDocumentNode;
  };
  document: {
    content: WorkDocumentContent;
    html: string;
    text: string;
  };
}

export type WorkDocumentSelectionCommandFailure =
  | 'command-rejected'
  | 'editor-unavailable'
  | 'invalid-text'
  | 'read-only'
  | 'stale-selection';

export type WorkDocumentSelectionCommandResult =
  | { applied: true }
  | {
      applied: false;
      reason: WorkDocumentSelectionCommandFailure;
    };

export interface WorkDocumentSelectionCommands {
  /** Capture one uniformly styled run and bind its replacement to this revision. */
  captureCurrentText?(): {
    text: string;
    replaceText(text: string): WorkDocumentSelectionCommandResult;
  } | undefined;
  setSuggestionPending?(pending: boolean): void;
  setSuggestionHighlight?(state: WorkSuggestionHighlightState): void;
  setAgentPresence?(presence: WorkAgentPresence | null): void;
  getAnchorRect?(): WorkAgentAnchorRect | null;
  subscribeAnchor?(listener: () => void): () => void;
  locateText?(): boolean;
  restoreFocus?(): void;
  copyText(): Promise<boolean>;
  insertAfter(text: string): WorkDocumentSelectionCommandResult;
  insertBefore(text: string): WorkDocumentSelectionCommandResult;
  replaceText(text: string): WorkDocumentSelectionCommandResult;
}

export interface WorkDocumentSelectionContext
  extends WorkDocumentSelectionSnapshot {
  commands: WorkDocumentSelectionCommands;
}

export interface WorkDocumentSelectionMenuItem {
  id: string;
  label: string;
  icon?: WorkDocumentSelectionMenuIcon;
  shortcut?: string;
  ariaKeyShortcut?: string;
  danger?: boolean;
  disabled?: boolean;
  separatorBefore?: boolean;
  onSelect(context: WorkDocumentSelectionContext): void | Promise<void>;
}

export type WorkGetDocumentSelectionMenuItems = (
  context: WorkDocumentSelectionSnapshot,
) => readonly WorkDocumentSelectionMenuItem[];

export interface WorkDocumentSelectionAction {
  context: WorkDocumentSelectionContext;
  dispose(): void;
}

export function createWorkDocumentSelectionSnapshot(
  editor: Editor,
  content: WorkDocumentContent,
): WorkDocumentSelectionSnapshot | null {
  const { from, to, empty } = editor.state.selection;
  if (empty) return null;

  const rawText = editor.state.doc.textBetween(from, to, '\n');
  const text = rawText.trim();
  if (!text) return null;

  const beforeText = editor.state.doc
    .textBetween(0, from, '\n')
    .slice(-SURROUNDING_TEXT_LIMIT);
  const afterText = editor.state.doc
    .textBetween(to, editor.state.doc.content.size, '\n')
    .slice(0, SURROUNDING_TEXT_LIMIT);
  const selectedContent = editor.state.selection.content().content.toJSON();

  return {
    selection: {
      from,
      to,
      text,
      rawText,
      beforeText,
      afterText,
      model: {
        type: 'doc',
        ...(selectedContent?.length
          ? { content: selectedContent as WorkDocumentNode[] }
          : {}),
      },
    },
    document: {
      content,
      html: editor.getHTML(),
      text: editor.state.doc.textBetween(
        0,
        editor.state.doc.content.size,
        '\n',
      ),
    },
  };
}

export function createWorkDocumentSelectionAction(
  editor: Editor,
  snapshot: WorkDocumentSelectionSnapshot,
  getTrackChanges: () => boolean,
): WorkDocumentSelectionAction {
  let from = snapshot.selection.from;
  let to = snapshot.selection.to;
  const original = {
    parent: editor.state.doc.resolve(from).parent,
    slice: editor.state.doc.slice(from, to),
    text: snapshot.selection.rawText,
  };
  let current = original;
  let lost = false;
  let disposed = false;

  const mapRevision = (transaction: Transaction) => {
    if (!transaction.docChanged || lost || disposed) return;
    const mappedFrom = transaction.mapping.mapResult(from, 1);
    const mappedTo = transaction.mapping.mapResult(to, -1);
    from = mappedFrom.pos;
    to = mappedTo.pos;
    lost = mappedFrom.deletedAcross || mappedTo.deletedAcross || from >= to;
    if (lost) return;
    const parent = transaction.doc.resolve(from).parent;
    const slice = transaction.doc.slice(from, to);
    // Even undoing an overlapping edit must not revive an old proposal.
    if (!slice.eq(current.slice) || !parent.sameMarkup(current.parent)) {
      current = { parent, slice, text: transaction.doc.textBetween(from, to, '\n') };
    }
  };
  // Plugins can append paragraph metadata changes to the same keystroke.
  const handleTransaction = ({
    transaction,
    appendedTransactions,
  }: {
    transaction: Transaction;
    appendedTransactions?: readonly Transaction[];
  }) => {
    mapRevision(transaction);
    for (const appended of appendedTransactions ?? []) mapRevision(appended);
  };
  editor.on('transaction', handleTransaction);

  const currentRange = (expected: typeof original):
    | { from: number; to: number }
    | WorkDocumentSelectionCommandFailure => {
    if (disposed || editor.isDestroyed) return 'editor-unavailable';
    if (!editor.isEditable) return 'read-only';
    if (
      lost ||
      expected !== current ||
      from < 0 ||
      to < from ||
      to > editor.state.doc.content.size ||
      !editor.state.doc.resolve(from).parent.sameMarkup(expected.parent) ||
      !editor.state.doc.slice(from, to).eq(expected.slice) ||
      editor.state.doc.textBetween(from, to, '\n') !== expected.text
    ) {
      return 'stale-selection';
    }
    return { from, to };
  };

  let requested = original;
  let reviewing = false;
  let activeState: WorkSuggestionHighlightState = 'idle';
  let activePresence: WorkAgentPresence | null = null;

  const createAgentCaretWidget = (
    kind: 'pending' | 'reviewing' | 'conflict',
    presence: WorkAgentPresence | null,
  ) => {
    const root = document.createElement('span');
    root.className = 'office-agent-caret';
    root.dataset.state = kind;
    root.contentEditable = 'false';
    root.setAttribute('aria-hidden', 'true');

    const line = document.createElement('span');
    line.className = 'office-agent-caret-line';
    root.appendChild(line);

    const flag = document.createElement('span');
    flag.className = 'office-agent-caret-flag';

    const dot = document.createElement('span');
    dot.className = 'office-agent-caret-dot';
    flag.appendChild(dot);

    const actor = document.createElement('span');
    actor.className = 'office-agent-caret-actor';
    actor.textContent = presence?.actorLabel?.trim() || 'Aster';
    flag.appendChild(actor);

    if (presence?.statusText?.trim()) {
      const status = document.createElement('span');
      status.className = 'office-agent-caret-status';
      status.textContent = presence.statusText.trim();
      flag.appendChild(status);
    }

    root.appendChild(flag);
    return root;
  };

  const decorate = (
    rangeFrom: number,
    rangeTo: number,
    kind: 'pending' | 'reviewing' | 'conflict' | 'applied',
    presence: WorkAgentPresence | null = activePresence,
  ) => {
    const applied = kind === 'applied';
    const inlinePreview =
      kind === 'reviewing' &&
      Boolean(presence?.previewText) &&
      presence?.showInlinePreview !== false &&
      !/[\r\n]/.test(presence?.previewText ?? '');
    const className =
      kind === 'applied'
        ? 'office-suggestion-applied'
        : kind === 'reviewing'
          ? inlinePreview
            ? 'office-suggestion-reviewing office-suggestion-inline-del'
            : 'office-suggestion-reviewing'
          : kind === 'conflict'
            ? 'office-suggestion-conflict'
            : 'office-suggestion-pending';
    const decorations: Decoration[] = [
      Decoration.inline(rangeFrom, rangeTo, { class: className }, { applied }),
    ];
    if (!applied) {
      if (inlinePreview && presence?.previewText) {
        const previewText = presence.previewText;
        decorations.push(
          Decoration.widget(
            rangeTo,
            () => {
              const span = document.createElement('span');
              span.className = 'office-suggestion-inline-ins';
              span.contentEditable = 'false';
              span.setAttribute('aria-hidden', 'true');
              span.textContent = previewText;
              return span;
            },
            { side: 1, key: `inline-ins:${previewText}` },
          ),
        );
      }
      decorations.push(
        Decoration.widget(
          rangeTo,
          () => createAgentCaretWidget(kind, presence),
          {
            side: 2,
            key: `agent-caret:${kind}:${presence?.actorLabel ?? ''}:${presence?.statusText ?? ''}`,
          },
        ),
      );
    }
    const set = DecorationSet.create(editor.state.doc, decorations);
    const tr = editor.state.tr.setMeta(suggestionKey, set);
    if (!applied) tr.setMeta(selectionToolbarPluginKey, 'hide');
    editor.view.dispatch(tr);
    if (applied) setTimeout(() => {
      if (!editor.isDestroyed && suggestionKey.getState(editor.state) === set) {
        editor.view.dispatch(editor.state.tr.setMeta(suggestionKey, DecorationSet.empty));
      }
    }, 1200);
  };

  const resolveAnchorRect = (): WorkAgentAnchorRect | null => {
    if (disposed || editor.isDestroyed || !editor.view.dom.isConnected) return null;
    const clipEl =
      editor.view.dom.closest<HTMLElement>('.work-document-viewport') ??
      editor.view.dom.closest<HTMLElement>('.work-document-editor') ??
      editor.view.dom;
    const clipDom = clipEl.getBoundingClientRect();
    if (clipDom.width <= 0 || clipDom.height <= 0) return null;
    const clipRect = {
      left: clipDom.left,
      top: clipDom.top,
      right: clipDom.right,
      bottom: clipDom.bottom,
    };

    const range = currentRange(activeState === 'conflict' ? current : requested);
    const docSize = editor.state.doc.content.size;
    const startPos = typeof range === 'string' ? from : range.from;
    const endPos = typeof range === 'string' ? to : range.to;
    if (lost || startPos < 0 || endPos < startPos || endPos > docSize) {
      return null;
    }

    let left = 0;
    let top = 0;
    let right = 0;
    let bottom = 0;
    let foundDom = false;
    const markedEls = editor.view.dom.querySelectorAll<HTMLElement>(
      '.office-suggestion-pending, .office-suggestion-reviewing, .office-suggestion-conflict, .office-suggestion-inline-ins',
    );
    if (markedEls.length > 0) {
      let minL = Number.POSITIVE_INFINITY;
      let minT = Number.POSITIVE_INFINITY;
      let maxR = Number.NEGATIVE_INFINITY;
      let maxB = Number.NEGATIVE_INFINITY;
      for (const el of markedEls) {
        const r = el.getBoundingClientRect();
        if (r.width === 0 && r.height === 0) continue;
        minL = Math.min(minL, r.left);
        minT = Math.min(minT, r.top);
        maxR = Math.max(maxR, r.right);
        maxB = Math.max(maxB, r.bottom);
        foundDom = true;
      }
      if (foundDom) {
        left = minL;
        top = minT;
        right = maxR;
        bottom = maxB;
      }
    }
    if (!foundDom) {
      try {
        const c1 = editor.view.coordsAtPos(startPos);
        const c2 = editor.view.coordsAtPos(endPos);
        left = Math.min(c1.left, c2.left);
        top = Math.min(c1.top, c2.top);
        right = Math.max(c1.right, c2.right);
        bottom = Math.max(c1.bottom, c2.bottom);
      } catch {
        return null;
      }
    }

    const width = Math.max(12, right - left);
    const height = Math.max(18, bottom - top);
    const visible =
      bottom > clipRect.top + 4 &&
      top < clipRect.bottom - 4 &&
      right > clipRect.left + 4 &&
      left < clipRect.right - 4;
    let locationHint: string | undefined;
    const pageEl = markedEls[0]?.closest<HTMLElement>('[data-page-number]');
    if (pageEl?.dataset.pageNumber) {
      locationHint = `P.${pageEl.dataset.pageNumber}`;
    }
    return { left, top, width, height, clipRect, visible, locationHint };
  };

  const editText = (
    text: string,
    placement: 'after' | 'before' | 'replace',
    expected = original,
    preserveFormatting = false,
  ): WorkDocumentSelectionCommandResult => {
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
    const tracking = getTrackChanges();
    const marks = preserveFormatting
      ? expected.slice.content.firstChild?.marks
      : undefined;
    if (marks && marks.length && (tracking || text.includes('\n') || text.includes('\r'))) {
      return { applied: false, reason: 'invalid-text' };
    }
    editor.view.dispatch(closeHistory(editor.state.tr));
    const cursor = editor.state.selection;
    const keepCursor =
      placement === 'replace' &&
      (cursor.to < range.from || cursor.from > range.to);
    // Build ProseMirror text/hardBreak nodes directly instead of passing
    // HTML-escaped strings to insertContent, which in Tiptap v3 leaves
    // entities like &amp; or &#39; literal when no HTML tag is present.
    const applied = marks && marks.length && text
      ? replaceDocumentPlainTextRange(editor, range, text, {
          marks,
          updateSelection: false,
        })
      : tracking
      ? editor.commands.replaceDocumentTextWithTrackedChange(
          editRange.from,
          editRange.to,
          text,
        )
      : replaceDocumentPlainTextRange(editor, editRange, text, {
          focus: !keepCursor,
          marks: preserveFormatting ? (marks ?? []) : undefined,
          inheritMarks: !preserveFormatting,
          updateSelection: !keepCursor,
        });
    if (applied) {
      editor.view.dispatch(closeHistory(editor.state.tr));
      const end = range.from + text.length;
      if (
        reviewing && !tracking && placement === 'replace' && text &&
        end <= editor.state.doc.content.size &&
        editor.state.doc.textBetween(range.from, end) === text
      ) decorate(range.from, end, 'applied');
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
          const { content } = revision.slice;
          const run = content.firstChild;
          if (
            typeof currentRange(revision) === 'string' ||
            revision.parent.type.name !== 'paragraph' ||
            revision.parent.type !== original.parent.type ||
            content.childCount !== 1 ||
            !run?.isText ||
            (run.marks.length && getTrackChanges()) ||
            run.marks.some(mark =>
              !['textStyle', 'bold', 'italic', 'underline', 'strike'].includes(mark.type.name),
            ) ||
            !revision.text.trim() ||
            run.text !== revision.text
          ) return undefined;
          requested = revision;
          return {
            text: revision.text,
            replaceText: (text) => editText(text, 'replace', revision, true),
          };
        },
        setSuggestionPending: pending => {
          if (editor.isDestroyed) return;
          activeState = pending ? 'pending' : 'idle';
          if (!pending) {
            const existing = suggestionKey.getState(editor.state)?.find()[0];
            if (existing?.spec.applied) return;
            editor.view.dispatch(editor.state.tr.setMeta(suggestionKey, DecorationSet.empty));
            return;
          }
          const range = currentRange(requested);
          if (typeof range === 'string') return;
          reviewing = true;
          decorate(range.from, range.to, 'pending');
        },
        setSuggestionHighlight: state => {
          if (editor.isDestroyed) return;
          activeState = state;
          if (state === 'idle') {
            activePresence = null;
            const existing = suggestionKey.getState(editor.state)?.find()[0];
            if (existing?.spec.applied) return;
            editor.view.dispatch(editor.state.tr.setMeta(suggestionKey, DecorationSet.empty));
            return;
          }
          const range = currentRange(state === 'conflict' ? current : requested);
          if (typeof range === 'string') {
            const existing = suggestionKey.getState(editor.state)?.find()[0];
            if (!existing?.spec.applied) {
              editor.view.dispatch(editor.state.tr.setMeta(suggestionKey, DecorationSet.empty));
            }
            return;
          }
          reviewing = true;
          decorate(range.from, range.to, state, activePresence);
        },
        setAgentPresence: presence => {
          if (editor.isDestroyed) return;
          activePresence = presence;
          const nextState = presence?.state ?? 'idle';
          activeState = nextState;
          if (!presence || nextState === 'idle') {
            const existing = suggestionKey.getState(editor.state)?.find()[0];
            if (existing?.spec.applied) return;
            editor.view.dispatch(editor.state.tr.setMeta(suggestionKey, DecorationSet.empty));
            return;
          }
          const range = currentRange(nextState === 'conflict' ? current : requested);
          if (typeof range === 'string') {
            const existing = suggestionKey.getState(editor.state)?.find()[0];
            if (!existing?.spec.applied) {
              editor.view.dispatch(editor.state.tr.setMeta(suggestionKey, DecorationSet.empty));
            }
            return;
          }
          reviewing = true;
          decorate(range.from, range.to, nextState, presence);
        },
        getAnchorRect: resolveAnchorRect,
        subscribeAnchor: listener => {
          if (disposed || editor.isDestroyed) return () => {};
          let rafId = 0;
          const notify = () => {
            if (rafId) return;
            rafId = requestAnimationFrame(() => {
              rafId = 0;
              listener();
            });
          };
          const viewport =
            editor.view.dom.closest<HTMLElement>('.work-document-viewport') ??
            editor.view.dom.closest<HTMLElement>('.work-document-editor');
          viewport?.addEventListener('scroll', notify, { passive: true, capture: true });
          window.addEventListener('resize', notify, { passive: true });
          editor.on('transaction', notify);
          let observer: ResizeObserver | undefined;
          if (viewport && typeof ResizeObserver !== 'undefined') {
            observer = new ResizeObserver(notify);
            observer.observe(viewport);
          }
          return () => {
            if (rafId) cancelAnimationFrame(rafId);
            viewport?.removeEventListener('scroll', notify, true);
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
          // Native focus alone collapses the ProseMirror selection in WebKit.
          editor.view.focus();
          if (!editor.state.selection.empty && editor.isEditable && editor.view.hasFocus()) {
            editor.view.dispatch(editor.state.tr.setMeta(selectionToolbarPluginKey, 'show'));
          }
        },
        copyText: async () => {
          try {
            if (
              typeof navigator === 'undefined' ||
              !navigator.clipboard?.writeText
            ) {
              return false;
            }
            await navigator.clipboard.writeText(snapshot.selection.rawText);
            return true;
          } catch {
            return false;
          }
        },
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

export function replaceDocumentPlainTextRange(
  editor: Editor,
  range: { from: number; to: number },
  value: string,
  options?: {
    focus?: boolean;
    inheritMarks?: boolean;
    marks?: readonly Mark[];
    updateSelection?: boolean;
  },
): boolean {
  const applied = editor.commands.command(({ tr, state }) => {
    const resolvedMarks =
      options?.marks !== undefined
        ? options.marks
        : options?.inheritMarks
        ? state.doc
            .resolve(
              range.from < range.to
                ? Math.min(range.from + 1, state.doc.content.size)
                : range.from,
            )
            .marks()
        : undefined;
    const lines = value.split(/\r\n?|\n/);
    const nodes: ProseMirrorNode[] = [];
    for (let index = 0; index < lines.length; index += 1) {
      if (index > 0 && state.schema.nodes.hardBreak) {
        nodes.push(state.schema.nodes.hardBreak.create());
      }
      const line = lines[index];
      if (line) nodes.push(state.schema.text(line, resolvedMarks));
    }
    if (nodes.length) tr.replaceWith(range.from, range.to, nodes);
    else tr.delete(range.from, range.to);
    if (options?.updateSelection !== false) {
      const insertedSize = nodes.reduce((sum, node) => sum + node.nodeSize, 0);
      const end = Math.min(tr.doc.content.size, range.from + insertedSize);
      tr.setSelection(TextSelection.near(tr.doc.resolve(end)));
    }
    return tr.docChanged;
  });
  if (applied && options?.focus) editor.view.focus();
  return applied;
}

export function documentPlainTextAsHtml(value: string): string {
  return value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;')
    .replace(/\r?\n/g, '<br>');
}
