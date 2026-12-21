import { Editor } from '@tiptap/core';
import StarterKit from '@tiptap/starter-kit';
import { expect, it } from 'bun:test';
import {
  computeMarkdownSourceEditRange,
  createWorkMarkdownSourceSelectionAction,
  createWorkMarkdownSourceSelectionSnapshot,
  createWorkMarkdownVisualSelectionAction,
  createWorkMarkdownVisualSelectionSnapshot,
  type MarkdownSourceMutation,
} from '../src/internal/features/work/work-markdown-selection-menu';

function makeSourceHarness(initial: string, start: number, end: number) {
  let markdown = initial;
  const listeners = new Set<(mutation: MarkdownSourceMutation | null) => void>();
  const snapshot = createWorkMarkdownSourceSelectionSnapshot(
    markdown,
    { start, end, direction: 'forward' },
    { type: 'markdown', markdown },
  );
  if (!snapshot) throw new Error('Expected non-empty snapshot');
  let located: [number, number] | null = null;
  const action = createWorkMarkdownSourceSelectionAction(
    snapshot,
    () => markdown,
    (edit) => {
      markdown = edit.markdown;
      for (const listener of listeners) listener(null);
      return true;
    },
    {
      subscribeSourceChange: (listener) => {
        listeners.add(listener);
        return () => listeners.delete(listener);
      },
      locateRange: (from, to) => {
        located = [from, to];
        return true;
      },
    },
  );
  const edit = (next: string, cursor: number) => {
    const mutation = computeMarkdownSourceEditRange(markdown, next, {
      start: cursor,
      end: cursor,
      direction: 'none',
    });
    markdown = next;
    for (const listener of listeners) listener(mutation);
  };
  const bulkReplace = (next: string) => {
    markdown = next;
    for (const listener of listeners) listener(null);
  };
  return {
    action,
    edit,
    bulkReplace,
    getMarkdown: () => markdown,
    getLocated: () => located,
  };
}

it('refuses to overwrite a sliding identical paragraph after the original Markdown target is deleted', () => {
  const initial = '# Aster\n\nAster sample\n\nAster sample\n';
  const start = '# Aster\n\n'.length;
  const end = start + 'Aster sample'.length;
  const harness = makeSourceHarness(initial, start, end);

  // User deletes the FIRST "Aster sample\n\n", causing the SECOND identical paragraph to slide into [9..21].
  harness.edit('# Aster\n\nAster sample\n', start);
  expect(harness.getMarkdown().slice(start, end)).toBe('Aster sample');

  const result = harness.action.context.commands.replaceText('Reviewed');
  expect(result).toEqual({ applied: false, reason: 'stale-selection' });
  expect(harness.getMarkdown()).toBe('# Aster\n\nAster sample\n');
  expect(harness.action.context.commands.locateText?.()).toBe(false);
  harness.action.dispose();
});

it('tracks non-overlapping Markdown edits strictly above and below the target', () => {
  const initial = '# Aster\n\nAster sample\n\nThird\n';
  const start = '# Aster\n\n'.length;
  const end = start + 'Aster sample'.length;
  const harness = makeSourceHarness(initial, start, end);

  // Edit strictly above target ("# Aster" -> "# Aster updated")
  harness.edit('# Aster updated\n\nAster sample\n\nThird\n', '# Aster updated'.length);
  // Edit strictly below target ("Third" -> "Third line")
  const afterBelow = '# Aster updated\n\nAster sample\n\nThird line\n';
  harness.edit(afterBelow, afterBelow.length - 1);

  expect(harness.action.context.commands.locateText?.()).toBe(true);
  expect(harness.getLocated()).toEqual([start + ' updated'.length, end + ' updated'.length]);

  const result = harness.action.context.commands.replaceText('**Reviewed**');
  expect(result).toEqual({ applied: true });
  expect(harness.getMarkdown()).toBe('# Aster updated\n\n**Reviewed**\n\nThird line\n');
  harness.action.dispose();
});

it('fails closed on boundary-touching edits and opaque bulk replacements in Markdown source', () => {
  const initial = '# Aster\n\nAster sample\n';
  const start = '# Aster\n\n'.length;
  const end = start + 'Aster sample'.length;

  // Insertion directly attached at `start` invalidates the original proposal
  // while exposing the updated text for explicit "Use current text" recovery.
  const boundary = makeSourceHarness(initial, start, end);
  boundary.edit('# Aster\n\nMAster sample\n', start + 1);
  expect(boundary.action.context.commands.replaceText('Reviewed')).toEqual({
    applied: false,
    reason: 'stale-selection',
  });
  const captured = boundary.action.context.commands.captureCurrentText?.();
  expect(captured?.text).toBe('MAster sample');
  expect(captured?.replaceText('Recovered')).toEqual({ applied: true });
  expect(boundary.getMarkdown()).toBe('# Aster\n\nRecovered\n');
  // Re-applying the same captured revision fails closed.
  expect(captured?.replaceText('Again')).toEqual({
    applied: false,
    reason: 'stale-selection',
  });
  boundary.action.dispose();

  // Deleting a character across the start boundary fails closed with no recovery target.
  const crossBoundary = makeSourceHarness(initial, start, end);
  crossBoundary.edit('# Aster\nAster sample\n', start - 1);
  expect(crossBoundary.action.context.commands.replaceText('Reviewed')).toEqual({
    applied: false,
    reason: 'stale-selection',
  });
  expect(crossBoundary.action.context.commands.captureCurrentText?.()).toBeUndefined();
  crossBoundary.action.dispose();

  // Editing inside target and then manually reverting to the original text still
  // refuses the old proposal (never revives a stale proposal).
  const reverted = makeSourceHarness(initial, start, end);
  reverted.edit('# Aster\n\nAster draft sample\n', start + 'Aster draft '.length);
  reverted.edit('# Aster\n\nAster sample\n', start + 'Aster '.length);
  expect(reverted.action.context.commands.replaceText('Reviewed')).toEqual({
    applied: false,
    reason: 'stale-selection',
  });
  reverted.action.dispose();

  // Opaque bulk replacement (e.g. undo/redo or external reload) fails closed even if same bytes remain
  const bulk = makeSourceHarness(initial, start, end);
  bulk.bulkReplace(initial);
  expect(bulk.action.context.commands.replaceText('Reviewed')).toEqual({
    applied: false,
    reason: 'stale-selection',
  });
  expect(bulk.action.context.commands.captureCurrentText?.()).toBeUndefined();
  bulk.action.dispose();
});

it('supports captureCurrentText conflict recovery and fail-closed deletion in Markdown visual mode', () => {
  const editor = new Editor({
    extensions: [StarterKit],
    content: '<p>Intro</p><p>Aster sample</p>',
  });
  (editor as unknown as { getMarkdown: () => string }).getMarkdown = () =>
    editor.getText();
  try {
    const targetFrom = 8;
    const targetTo = targetFrom + 'Aster sample'.length;
    editor.commands.setTextSelection({ from: targetFrom, to: targetTo });
    const snapshot = createWorkMarkdownVisualSelectionSnapshot(editor, {
      type: 'markdown',
      markdown: 'Intro\n\nAster sample',
    });
    if (!snapshot) throw new Error('Expected visual snapshot');
    const action = createWorkMarkdownVisualSelectionAction(editor, snapshot);

    // Edit strictly inside tracked selection
    editor.commands.insertContentAt(targetFrom + 6, 'draft ');
    expect(action.context.commands.replaceText('Old suggestion')).toEqual({
      applied: false,
      reason: 'stale-selection',
    });
    const refreshed = action.context.commands.captureCurrentText?.();
    expect(refreshed?.text).toBe('Aster draft sample');
    expect(refreshed?.replaceText('Fresh suggestion')).toEqual({ applied: true });
    expect(editor.state.doc.child(1).textContent).toBe('Fresh suggestion');
    // Double-apply of refreshed proposal fails closed
    expect(refreshed?.replaceText('Duplicate')).toEqual({
      applied: false,
      reason: 'stale-selection',
    });

    // Deleting the tracked range clears captureCurrentText
    const p2Start = editor.state.doc.child(0).nodeSize + 1;
    const p2End = p2Start + editor.state.doc.child(1).textContent.length;
    editor.commands.deleteRange({ from: p2Start, to: p2End });
    expect(action.context.commands.captureCurrentText?.()).toBeUndefined();
    action.dispose();
  } finally {
    editor.destroy();
  }
});

it('maps Markdown visual selection across concurrent edits and preserves remote cursor & verbatim special characters', () => {
  const editor = new Editor({
    extensions: [StarterKit],
    content: '<p>Intro</p><p>Aster sample</p>',
  });
  // Shim getMarkdown used by visual snapshot builder
  (editor as unknown as { getMarkdown: () => string }).getMarkdown = () =>
    editor.getText();
  try {
    const targetFrom = 8;
    const targetTo = targetFrom + 'Aster sample'.length;
    editor.commands.setTextSelection({ from: targetFrom, to: targetTo });
    const snapshot = createWorkMarkdownVisualSelectionSnapshot(editor, {
      type: 'markdown',
      markdown: 'Intro\n\nAster sample',
    });
    if (!snapshot) throw new Error('Expected visual snapshot');
    const action = createWorkMarkdownVisualSelectionAction(editor, snapshot);

    // Concurrent edit in paragraph 1 while keeping cursor there
    editor.commands.insertContentAt(6, ' updated');
    editor.commands.setTextSelection(14);
    const cursorBeforeApply = editor.state.selection.from;

    const special = `It's R&D <100> "quoted"`;
    const applied = action.context.commands.replaceText(special);
    expect(applied).toEqual({ applied: true });
    expect(editor.state.doc.child(0).textContent).toBe('Intro updated');
    expect(editor.state.doc.child(1).textContent).toBe(special);
    // Remote cursor in paragraph 1 is preserved
    expect(editor.state.selection.from).toBe(cursorBeforeApply);
    action.dispose();
  } finally {
    editor.destroy();
  }
});
