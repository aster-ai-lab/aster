import { describe, expect, it, spyOn } from 'bun:test';
import { createWorkDocumentModelFromContent } from '../src/internal/features/work/work-document-model-codec';
import { normalizeDocumentSemanticHtml } from '../src/internal/features/work/work-document-section';

describe('document semantic HTML', () => {
  it('preserves ordinary tables and canonicalizes their HTML', () => {
    const source = '<TABLE><TR><TD>周报 &amp; data</TD></TR></TABLE>';

    expect(normalizeDocumentSemanticHtml(source, undefined)).toBe(
      new DOMParser().parseFromString(source, 'text/html').body.innerHTML,
    );
  });

  it('uses the same parsed body for a table, its section layout and its model', () => {
    const text = '周报模型测试';
    const parse = spyOn(DOMParser.prototype, 'parseFromString');
    try {
      const content = createWorkDocumentModelFromContent({
        type: 'document',
        html: `<TABLE><TR><TD>${text}</TD></TR></TABLE>`,
        pageSize: 'a4',
        orientation: 'landscape',
      });

      expect(content.orientation).toBe('landscape');
      expect(content.html).toContain(`<td>${text}</td>`);
      expect(content.model?.root.content?.[0]).toMatchObject({
        type: 'documentSection',
        attrs: { orientation: 'landscape' },
        content: [{ type: 'table' }],
      });
      expect(JSON.stringify(content.model?.root)).toContain(text);
      expect(
        parse.mock.calls.filter(([source]) => source.includes(text)),
      ).toHaveLength(1);
    } finally {
      parse.mockRestore();
    }
  });

  it('marks unresolved fragment links even when there are no bookmark nodes', () => {
    const html = normalizeDocumentSemanticHtml(
      '<p><a href="#missing">See results</a></p>',
      undefined,
    );
    const document = new DOMParser().parseFromString(html, 'text/html');

    expect(document.body.querySelector('a')?.className).toBe(
      'work-document-link-missing',
    );
  });

  it('normalizes a note and the fields it contains in document order', () => {
    const source = [
      '<section data-document-section="true">',
      '<p>Report<sup data-document-note-reference="true" data-note-kind="footnote" data-note-id="note">9</sup></p>',
      '<aside data-document-note="true" data-note-kind="footnote" data-note-id="note">',
      '<p><span data-document-field="true" data-field-kind="date" data-field-display="2026-12-04">Cached</span></p>',
      '</aside></section>',
    ].join('');
    const html = normalizeDocumentSemanticHtml(source, undefined);
    const document = new DOMParser().parseFromString(html, 'text/html');

    expect(document.body.querySelector('sup')?.textContent).toBe('1');
    expect(document.body.querySelector('aside span')?.textContent).toBe(
      '2026-12-04',
    );
  });
});
