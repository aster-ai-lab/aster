import { Editor } from '@tiptap/core';
import StarterKit from '@tiptap/starter-kit';
import { expect, it } from 'bun:test';
import { replaceDocumentPlainTextRange } from '../src/internal/features/work/work-document-selection-menu';

function createTestEditor(content: string) {
  return new Editor({
    extensions: [StarterKit],
    content,
  });
}

it('replaces plain text verbatim without HTML-entity escaping special characters or collapsing spaces', () => {
  const editor = createTestEditor('<p>Original paragraph</p>');
  try {
    const special = `  It's R&D <100> "quoted" 中文 🚀  `;
    const applied = replaceDocumentPlainTextRange(
      editor,
      { from: 1, to: 1 + 'Original paragraph'.length },
      special,
      { marks: [] },
    );
    expect(applied).toBe(true);
    expect(editor.state.doc.textBetween(1, editor.state.doc.content.size - 1)).toBe(special);
  } finally {
    editor.destroy();
  }
});

it('supports empty deletion, hardBreak newlines, inherited marks, and preserving remote cursor', () => {
  const editor = createTestEditor('<p>First</p><p><strong>Bold</strong> plain</p>');
  try {
    // Place cursor in paragraph 1 while replacing inside paragraph 2 with updateSelection: false
    editor.commands.setTextSelection(3);
    const beforeSelection = editor.state.selection.from;
    const boldStart = 8;
    const boldEnd = boldStart + 'Bold'.length;
    const appliedBold = replaceDocumentPlainTextRange(
      editor,
      { from: boldStart, to: boldEnd },
      'Q&A',
      { inheritMarks: true, updateSelection: false },
    );
    expect(appliedBold).toBe(true);
    expect(editor.state.selection.from).toBe(beforeSelection);
    expect(editor.getHTML()).toContain('<strong>Q&amp;A</strong>');

    // Multi-line hardBreak insertion
    const plainStart = 8 + 'Q&A '.length;
    const plainEnd = plainStart + 'plain'.length;
    expect(
      replaceDocumentPlainTextRange(
        editor,
        { from: plainStart, to: plainEnd },
        'Line 1\nLine 2',
      ),
    ).toBe(true);
    expect(editor.getHTML()).toContain('Line 1<br>Line 2');

    // Empty deletion
    expect(
      replaceDocumentPlainTextRange(editor, { from: 1, to: 6 }, ''),
    ).toBe(true);
    expect(editor.state.doc.child(0).textContent).toBe('');
  } finally {
    editor.destroy();
  }
});
