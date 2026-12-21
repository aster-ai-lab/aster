import { describe, expect, test } from 'bun:test';
import { createRequire } from 'node:module';
import JSZip from 'jszip';
import {
  createWorkDocumentBlob,
  importWorkDocumentFile,
} from '../src/internal/features/work/work-document-file-io';
import { patchDocxText } from '../src/internal/features/work/work-docx-text-patch';

const { JSDOM } = createRequire(
  new URL('../../ui/package.json', import.meta.url),
)('jsdom');

async function withXmlDom<T>(run: () => Promise<T>): Promise<T> {
  const previous = {
    Element: globalThis.Element,
    DOMParser: globalThis.DOMParser,
    XMLSerializer: globalThis.XMLSerializer,
  };
  const { window } = new JSDOM('');
  Object.assign(globalThis, {
    Element: window.Element,
    DOMParser: window.DOMParser,
    XMLSerializer: window.XMLSerializer,
  });
  try {
    return await run();
  } finally {
    Object.assign(globalThis, previous);
  }
}

async function createWindowedDocxBuffer(
  paragraphCount: number,
  options: { styled: boolean },
): Promise<Buffer> {
  const zip = new JSZip();
  zip.file(
    '[Content_Types].xml',
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>' +
      '<Default Extension="xml" ContentType="application/xml"/>' +
      '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>' +
      (options.styled
        ? '<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>'
        : '') +
      '</Types>',
  );
  zip.file(
    '_rels/.rels',
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
      '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>' +
      '</Relationships>',
  );
  if (options.styled) {
    zip.file(
      'word/_rels/document.xml.rels',
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>' +
        '</Relationships>',
    );
    zip.file(
      'word/styles.xml',
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
        '<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">' +
        '<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style>' +
        '</w:styles>',
    );
  }
  const paras: string[] = [];
  for (let i = 1; i <= paragraphCount; i++) {
    if (options.styled && i === 1) {
      paras.push(
        '<w:p><w:r><w:t xml:space="preserve">Lead </w:t></w:r><w:r><w:rPr><w:b/><w:color w:val="C00000"/></w:rPr><w:t>TargetOne</w:t></w:r><w:r><w:t xml:space="preserve"> unchanged.</w:t></w:r></w:p>',
      );
    } else {
      paras.push(`<w:p><w:r><w:t>Paragraph ${i}: body text.</w:t></w:r></w:p>`);
    }
  }
  zip.file(
    'word/document.xml',
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
      '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">' +
      '<w:body>' +
      paras.join('') +
      '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr>' +
      '</w:body></w:document>',
  );
  return zip.generateAsync({ type: 'nodebuffer', compression: 'DEFLATE' });
}

function editParagraphInWindowedRoot(
  root: NonNullable<
    Extract<
      Awaited<ReturnType<typeof importWorkDocumentFile>>['content'],
      { type: 'document' }
    >['model']
  >['root'],
  oneBasedIndex: number,
  nextText: string,
): void {
  let seen = 0;
  for (const child of root.content?.[0]?.content ?? []) {
    const blocks =
      child.type === 'documentChunk' ? (child.content ?? []) : [child];
    for (const block of blocks) {
      if (block.type !== 'paragraph') continue;
      seen += 1;
      if (seen === oneBasedIndex && block.content?.[0]?.type === 'text') {
        block.content[0].text = nextText;
        return;
      }
    }
  }
  throw new Error(`Paragraph ${oneBasedIndex} not found`);
}

describe('windowed long DOCX surgical patch', () => {
  test('surgically patches a 2,200-paragraph styled windowed DOCX without rewriting other ZIP parts', async () => {
    const buf = await createWindowedDocxBuffer(2200, { styled: true });
    const file = new File([buf], 'windowed-styled.docx', {
      type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    });
    const artifact = await importWorkDocumentFile(file, 'docx');
    if (artifact.content.type !== 'document' || !artifact.content.model) {
      throw new Error('Expected document model');
    }
    expect(artifact.content.model.root.content?.[0]?.content?.[0]?.type).toBe(
      'documentChunk',
    );

    const original = structuredClone(artifact.content);
    const edited = structuredClone(artifact.content);
    editParagraphInWindowedRoot(
      edited.model!.root,
      1500,
      'Paragraph 1500: surgically reviewed.',
    );

    const patched = await withXmlDom(() =>
      patchDocxText(
        buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength),
        original,
        edited,
      ),
    );
    expect(patched).toBeDefined();

    artifact.content = edited;
    const exported = await withXmlDom(() => createWorkDocumentBlob(artifact));
    const beforeZip = await JSZip.loadAsync(buf);
    const afterZip = await JSZip.loadAsync(await exported.arrayBuffer(), {
      checkCRC32: true,
    });
    const changedParts: string[] = [];
    for (const part of Object.keys(beforeZip.files).sort()) {
      if (beforeZip.files[part].dir) continue;
      const b1 = await beforeZip.file(part)!.async('nodebuffer');
      const b2 = await afterZip.file(part)!.async('nodebuffer');
      if (!b1.equals(b2)) changedParts.push(part);
    }
    expect(changedParts).toEqual(['word/document.xml']);
    const afterXml = await afterZip.file('word/document.xml')!.async('text');
    expect(afterXml).toContain('Paragraph 1500: surgically reviewed.');
    expect(afterXml).toContain('C00000');
    expect(afterXml).toContain('Paragraph 2200: body text.');
  });

  test('surgically patches a 2,200-paragraph largeSimple windowed DOCX via createWorkDocumentBlob', async () => {
    const buf = await createWindowedDocxBuffer(2200, { styled: false });
    const file = new File([buf], 'windowed-simple.docx', {
      type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    });
    const artifact = await importWorkDocumentFile(file, 'docx');
    if (artifact.content.type !== 'document' || !artifact.content.model) {
      throw new Error('Expected document model');
    }
    expect(artifact.content.model.root.content?.[0]?.content?.[0]?.type).toBe(
      'documentChunk',
    );

    const edited = structuredClone(artifact.content);
    editParagraphInWindowedRoot(
      edited.model!.root,
      2000,
      'Paragraph 2000: simple surgical patch.',
    );
    artifact.content = edited;

    const exported = await withXmlDom(() => createWorkDocumentBlob(artifact));
    const beforeZip = await JSZip.loadAsync(buf);
    const afterZip = await JSZip.loadAsync(await exported.arrayBuffer(), {
      checkCRC32: true,
    });
    expect(Object.keys(afterZip.files).sort()).toEqual(
      Object.keys(beforeZip.files).sort(),
    );
    const changedParts: string[] = [];
    for (const part of Object.keys(beforeZip.files).sort()) {
      if (beforeZip.files[part].dir) continue;
      const b1 = await beforeZip.file(part)!.async('nodebuffer');
      const b2 = await afterZip.file(part)!.async('nodebuffer');
      if (!b1.equals(b2)) changedParts.push(part);
    }
    expect(changedParts).toEqual(['word/document.xml']);
    const afterXml = await afterZip.file('word/document.xml')!.async('text');
    expect(afterXml).toContain('Paragraph 2000: simple surgical patch.');
    expect(afterXml).toContain('Paragraph 1: body text.');
    expect(afterXml).toContain('Paragraph 2200: body text.');
  });
});
