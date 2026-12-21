import { afterAll, beforeAll, describe, expect, it } from 'bun:test';
import { createRequire } from 'node:module';
import JSZip from 'jszip';
import { createArtifactBlob, forgetSourceBlob, importOfficeFile } from '../src/core';
import { patchDocxText } from '../src/internal/features/work/work-docx-text-patch';
import { prepareDocxImport } from '../src/internal/features/work/work-docx-import';
import { attribute, descendants, firstDescendant, OoxmlPackage } from '../src/internal/features/work/work-ooxml-package';

// Happy DOM does not implement the detached-document :scope selector used by the real exporter.
const require = createRequire(new URL('../../ui/package.json', import.meta.url));
const { JSDOM } = require('jsdom');
const dom = new JSDOM('');
const globals = ['window', 'document', 'DOMParser', 'XMLSerializer', 'HTMLElement', 'Element', 'Node', 'Text', 'Document', 'DocumentFragment', 'NodeFilter'] as const;
const previous = Object.fromEntries(globals.map((key) => [key, globalThis[key]]));
beforeAll(() => {
  for (const key of globals) Object.defineProperty(globalThis, key, { configurable: true, writable: true, value: key === 'window' ? dom.window : dom.window[key] });
});
afterAll(() => {
  Object.assign(globalThis, previous);
  dom.window.close();
});

const word = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main';
const values = [
  ['', false], ['<w:trackRevisions/>', true],
  ['<w:trackRevisions w:val="true"/>', true], ['<w:trackRevisions w:val="1"/>', true],
  ['<w:trackRevisions w:val="on"/>', true], ['<w:trackRevisions w:val="false"/>', false],
  ['<w:trackRevisions w:val="0"/>', false], ['<w:trackRevisions w:val="off"/>', false],
] as const;

async function documentFile(setting: string, revision: boolean) {
  const zip = new JSZip();
  zip.file('[Content_Types].xml', `<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/settings.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml"/></Types>`);
  zip.file('_rels/.rels', `<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>`);
  zip.file('word/_rels/document.xml.rels', `<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/settings" Target="settings.xml"/></Relationships>`);
  zip.file('word/document.xml', `<w:document xmlns:w="${word}"><w:body><w:p><w:r><w:t>Original</w:t></w:r></w:p>${revision ? '<w:p><w:ins w:id="7" w:author="Reviewer" w:date="2026-10-01T12:00:00Z"><w:r><w:t>Reviewed</w:t></w:r></w:ins></w:p>' : ''}<w:sectPr/></w:body></w:document>`);
  zip.file('word/settings.xml', `<w:settings xmlns:w="${word}">${setting}</w:settings>`);
  return new File([await zip.generateAsync({ type: 'uint8array' })], 'tracking.docx', {
    type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  });
}

it('writes Word comment references inside runs when rebuilding the package', async () => {
  const { createDocxBlob } = await import('../src/internal/features/work/work-docx-export');
  const copy = await createDocxBlob({
    type: 'document',
    pageSize: 'a4',
    html: '<p><span data-document-comment="true" data-comment-id="a">批注目标</span></p>',
    comments: [{ id: 'a', author: 'Reviewer', date: '2026-12-20', text: '保留此批注', resolved: false }],
  });
  const saved = await OoxmlPackage.load(await copy.arrayBuffer());
  const xml = await saved.xml('word/document.xml');
  const comments = await saved.xml('word/comments.xml');
  const references = descendants(xml, 'commentReference');
  expect(references).toHaveLength(1);
  expect(references[0].parentElement?.localName).toBe('r');
  expect(references[0].parentElement?.namespaceURI).toBe(word);
  const id = references[0].getAttributeNS(word, 'id');
  expect(id).not.toBeNull();
  for (const tag of ['commentRangeStart', 'commentRangeEnd']) {
    expect(descendants(xml, tag).map(n => n.getAttributeNS(word, 'id'))).toEqual([id]);
  }
  expect(descendants(comments, 'comment').map(n => [n.getAttributeNS(word, 'id'), n.textContent]))
    .toEqual([[id, '保留此批注']]);
});

it('preserves an unchanged bold run during a text edit and rejects changes to its marks', async () => {
  const file = await documentFile('', false);
  const zip = await JSZip.loadAsync(await file.arrayBuffer());
  const part = 'word/document.xml';
  zip.file(part, (await zip.file(part)!.async('string')).replace('<w:r>', '<w:r><w:rPr><w:b/></w:rPr>'));
  const bytes = await zip.generateAsync({ type: 'arraybuffer' });
  const artifact = await importOfficeFile(new File([bytes], file.name));
  try {
    const original = artifact.content;
    if (original.type !== 'document') throw new Error('Expected a document');
    const edited = structuredClone(original);
    const run = edited.model!.root.content![0].content![0].content![0];
    expect(run.marks?.some(mark => mark.type === 'bold')).toBe(true);
    run.text = 'Revised';
    const copy = await patchDocxText(bytes, original, edited);
    expect(copy).toBeDefined();
    const saved = await OoxmlPackage.load(await copy!.arrayBuffer());
    const xml = await saved.xml(part);
    expect(descendants(xml, 'b')).toHaveLength(1);
    expect(descendants(xml, 't')[0].textContent).toBe('Revised');
    run.marks = [];
    expect(await patchDocxText(bytes, original, edited)).toBeUndefined();
  } finally {
    forgetSourceBlob(artifact.id);
  }
});

it('keeps text-only patching when the editor initializes empty comments but rejects real comment changes', async () => {
  const file = await documentFile('', false);
  const artifact = await importOfficeFile(file);
  try {
    const original = artifact.content;
    if (original.type !== 'document') throw new Error('Expected a document');
    const edited = structuredClone(original);
    edited.model!.root.content![0].content![0].content![0].text = 'Edited';
    edited.comments = [];
    const bytes = await file.arrayBuffer();
    const copy = await patchDocxText(bytes, original, edited);
    expect(copy).toBeDefined();
    const saved = await OoxmlPackage.load(await copy!.arrayBuffer());
    expect(descendants(await saved.xml('word/document.xml'), 't')[0].textContent).toBe('Edited');
    const comments = [{ id: '1', author: 'Reviewer', date: '2026-12-20', text: 'Keep', resolved: false }];
    expect(await patchDocxText(bytes, { ...original, comments }, edited)).toBeUndefined();
    expect(await patchDocxText(bytes, original, { ...edited, comments })).toBeUndefined();
  } finally {
    forgetSourceBlob(artifact.id);
  }
});

it('splits a plain paragraph without losing blank lines or duplicating Word identities', async () => {
  const file = await documentFile('', false);
  const artifact = await importOfficeFile(file);
  try {
    const original = artifact.content;
    if (original.type !== 'document') throw new Error('Expected a document');
    const edited = structuredClone(original);
    const blocks = edited.model!.root.content![0].content!;
    const last = structuredClone(blocks[0]);
    blocks[0].content![0].text = 'First';
    last.content![0].text = ' 中文 <A> & B ';
    blocks.push({ type: 'paragraph', attrs: last.attrs }, last);
    const blob = await createArtifactBlob({ ...artifact, content: edited });
    const saved = await OoxmlPackage.load(await blob.arrayBuffer());
    const xml = await saved.xml('word/document.xml');
    expect(descendants(xml, 'p').map(node => node.textContent)).toEqual(['First', '', ' 中文 <A> & B ']);
    expect(descendants(xml, 't')[1].getAttribute('xml:space')).toBe('preserve');

    const zip = await JSZip.loadAsync(await file.arrayBuffer());
    const part = 'word/document.xml';
    const source = await zip.file(part)!.async('string');
    for (const markup of [
      '<w:p xmlns:w14="http://schemas.microsoft.com/office/word/2010/wordml" w14:paraId="00000001">',
      '<w:p><w:pPr><w:sectPr/></w:pPr>',
      '<w:p><w:bookmarkStart w:id="1" w:name="A"/>',
    ]) {
      zip.file(part, source.replace('<w:p>', markup));
      const input = await zip.generateAsync({ type: 'arraybuffer' });
      expect(await patchDocxText(input, original, edited)).toBeUndefined();
    }
    last.content![0].marks = [{ type: 'bold' }];
    expect(await patchDocxText(await file.arrayBuffer(), original, edited)).toBeUndefined();
  } finally {
    forgetSourceBlob(artifact.id);
  }
});

it('preserves untouched package entries when editing the second of two identical paragraphs', async () => {
  const file = await documentFile('', false);
  const original = await JSZip.loadAsync(await file.arrayBuffer());
  const part = 'word/document.xml';
  const paragraph = '<w:p><w:r><w:t>Original</w:t></w:r></w:p>';
  original.file(part, (await original.file(part)!.async('string')).replace(paragraph, paragraph.repeat(2)));
  const artifact = await importOfficeFile(new File([await original.generateAsync({ type: 'uint8array' })], file.name));
  if (artifact.content.type !== 'document') throw new Error('Expected document fixture');
  const second = artifact.content.model!.root.content![0].content![1].content![0];
  second.text = '  第二段 <A> & B ';
  const saved = await JSZip.loadAsync(await (await createArtifactBlob(artifact)).arrayBuffer());
  const xml = new DOMParser().parseFromString(await saved.file(part)!.async('string'), 'application/xml');
  const texts = descendants(xml, 't');
  expect(texts.map(node => node.textContent)).toEqual(['Original', second.text]);
  expect(texts[1].getAttribute('xml:space')).toBe('preserve');
  expect(Object.keys(saved.files).sort()).toEqual(Object.keys(original.files).sort());
  for (const path of Object.keys(original.files)) {
    if (path === part || original.files[path].dir) continue;
    expect(await saved.file(path)!.async('uint8array')).toEqual(await original.file(path)!.async('uint8array'));
  }

  artifact.content.trackChanges = true;
  const tracked = await OoxmlPackage.load(await (await createArtifactBlob(artifact)).arrayBuffer());
  expect(firstDescendant(await tracked.xml('word/settings.xml'), 'trackRevisions')).toBeTruthy();
});

it('releases the original when import is cancelled during finalization', async () => {
  const controller = new AbortController();
  const file = await documentFile('', false);
  const artifactId = 'cancelled-document';
  try {
    await expect(importOfficeFile(file, {
      artifactId,
      signal: controller.signal,
      onProgress: ({ stage }) => {
        if (stage === 'finalizing') controller.abort();
      },
    })).rejects.toThrow();
    const retried = await importOfficeFile(file, { artifactId });
    expect(retried.id).toBe(artifactId);
  } finally {
    forgetSourceBlob(artifactId);
  }
});

describe('Word revision tracking settings', () => {
  it('preserves authored leading, repeated and trailing spaces through two DOCX round trips', async () => {
    const original = await documentFile('<w:trackRevisions w:val="false"/>', false);
    const zip = await JSZip.loadAsync(await original.arrayBuffer());
    const xml = new DOMParser().parseFromString(await zip.file('word/document.xml')!.async('string'), 'application/xml');
    const text = firstDescendant(xml, 't')!;
    const expected = '  Original  中文🌟  ';
    text.textContent = expected;
    text.setAttribute('xml:space', 'preserve');
    zip.file('word/document.xml', new XMLSerializer().serializeToString(xml));
    let file = new File([await zip.generateAsync({ type: 'uint8array' })], 'spaces.docx', { type: original.type });
    for (let cycle = 0; cycle < 2; cycle++) {
      const artifact = await importOfficeFile(file);
      const blob = await createArtifactBlob(artifact);
      const archive = await OoxmlPackage.load(await blob.arrayBuffer());
      const saved = await archive.xml('word/document.xml');
      expect(descendants(saved, 't').map((node) => node.textContent).join('')).toBe(expected);
      file = new File([blob], 'spaces.docx', { type: blob.type });
    }
  });

  for (const revision of [false, true]) {
    it.each(values)(`reads %s with existing revisions=${revision}`, async (setting, expected) => {
      const prepared = await prepareDocxImport(await (await documentFile(setting, revision)).arrayBuffer());
      expect(prepared.trackChanges).toBe(expected);
      expect(prepared.changeMarkers.changes.length).toBe(revision ? 1 : 0);
    });
  }
  it.each([false, true])('preserves tracking=%s and old revisions through two real DOCX round trips', async (tracking) => {
    let artifact = await importOfficeFile(await documentFile('<w:trackRevisions w:val="false"/>', true));
    if (artifact.content.type !== 'document') throw new Error('Expected document fixture');
    artifact.content.trackChanges = tracking;
    for (let cycle = 0; cycle < 2; cycle++) {
      const blob = await createArtifactBlob(artifact);
      const archive = await OoxmlPackage.load(await blob.arrayBuffer());
      const flag = firstDescendant(await archive.xml('word/settings.xml'), 'trackRevisions');
      expect(flag !== null && !['false', '0', 'off'].includes(attribute(flag, 'val') ?? '')).toBe(tracking);
      const xml = await archive.xml('word/document.xml');
      const insertions = descendants(xml, 'ins');
      expect(insertions).toHaveLength(1);
      expect(attribute(insertions[0], 'author')).toBe('Reviewer');
      expect(attribute(insertions[0], 'date')).toBe('2026-10-01T12:00:00.000Z');
      expect(descendants(insertions[0], 't').map((node) => node.textContent).join('')).toBe('Reviewed');
      expect(descendants(xml, 't').map((node) => node.textContent).join('')).toBe('OriginalReviewed');
      artifact = await importOfficeFile(new File([blob], 'tracking.docx', { type: blob.type }));
      if (artifact.content.type !== 'document') throw new Error('Expected document fixture');
      expect(Boolean(artifact.content.trackChanges)).toBe(tracking);
      const html = new DOMParser().parseFromString(artifact.content.html, 'text/html');
      expect(html.body.querySelector('ins[data-document-change]')?.textContent).toBe('Reviewed');
      expect(html.body.textContent).toContain('Original');
    }
  });
});

it('patches matching runs independently without guessing merged or nested Word boundaries', async () => {
  const file = await documentFile('', false);
  const zip = await JSZip.loadAsync(await file.arrayBuffer());
  const part = 'word/document.xml';
  const template = await zip.file(part)!.async('string');
  const styled = '<w:r><w:rPr><w:b/></w:rPr><w:t>Title</w:t></w:r>';
  const source = async (middle: string) => {
    zip.file(part, template.replace('</w:p>', middle + '<w:r><w:t>End</w:t></w:r></w:p>'));
    return zip.generateAsync({ type: 'arraybuffer' });
  };
  const bytes = await source(styled);
  const artifact = await importOfficeFile(new File([bytes], file.name));
  try {
    const original = artifact.content;
    if (original.type !== 'document') throw new Error('Expected a document');
    const edited = structuredClone(original);
    const runs = edited.model!.root.content![0].content![0].content!;
    expect(runs.map(run => run.text)).toEqual(['Original', 'Title', 'End']);
    runs[1].text = ' New ';
    const result = await patchDocxText(bytes, original, edited);
    expect(result).toBeDefined();
    const saved = await OoxmlPackage.load(await result!.arrayBuffer());
    const xml = await saved.xml(part);
    expect(descendants(xml, 't').map(node => node.textContent)).toEqual(['Original', ' New ', 'End']);
    expect(descendants(xml, 't')[1].getAttribute('xml:space')).toBe('preserve');
    expect(descendants(descendants(xml, 'r')[1], 'b')).toHaveLength(1);
    for (const variant of [
      '<w:hyperlink>' + styled + '</w:hyperlink>',
      styled.replace('Title', 'Ti</w:t><w:t>tle'),
      styled.replace('<w:t>', '<w:fldChar/><w:t>'),
      styled.replace('Title', 'Different'),
    ]) expect(await patchDocxText(await source(variant), original, edited)).toBeUndefined();
    runs[1].marks = [];
    expect(await patchDocxText(bytes, original, edited)).toBeUndefined();
  } finally {
    forgetSourceBlob(artifact.id);
  }
});
