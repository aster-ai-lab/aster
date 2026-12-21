import { Editor } from '@tiptap/core';
import { expect, it } from 'bun:test';
import { marked } from 'marked';
import { createWorkMarkdownExtensions } from '../src/internal/features/work/work-markdown-extensions';

it('keeps task-list tokenizers local to each Markdown editor', () => {
  const original = marked.defaults.extensions?.block?.length ?? 0;
  const create = () => new Editor({
    extensions: createWorkMarkdownExtensions(),
    contentType: 'markdown',
    content: '- [x] 已确认',
  });
  const first = create();
  const second = create();
  try {
    expect(first.markdown?.instance).not.toBe(second.markdown?.instance);
    expect(first.getMarkdown()).toContain('[x] 已确认');
    first.destroy();
    second.commands.setContent('- [ ] Review', { contentType: 'markdown' });
    expect(second.getMarkdown()).toContain('[ ] Review');
  } finally {
    if (!first.isDestroyed) first.destroy();
    second.destroy();
  }
  expect(marked.defaults.extensions?.block?.length ?? 0).toBe(original);
});
