import JSZip from 'jszip';
import { documentModelForContent } from './work-document-model';
import { materializeWindowedDocumentModel } from './work-document-windowing';
import { directChild, directChildren } from './work-ooxml-package';
import { decodeXmlBytes } from './work-ooxml-xml';
import type { WorkDocumentContent, WorkDocumentNode } from './work-types';

const mimeType = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
const word = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main';

// The editing schema represents inline pictures as blocks. Rebuilding the
// whole file for a text substitution would move and resize untouched pictures.
export async function patchDocxText(
  source: ArrayBuffer,
  original: WorkDocumentContent,
  content: WorkDocumentContent,
): Promise<Blob | undefined> {
  const current = documentModelForContent(content);
  if (!current || !original.model) return;
  const metadata = (value: WorkDocumentContent) =>
    JSON.stringify({
      ...value,
      model: undefined,
      html: undefined,
      // The editor initializes an empty list on the first text change.
      comments: value.comments?.length ? value.comments : undefined,
    });
  if (metadata(original) !== metadata(content)) return;

  const expected = structuredClone(
    materializeWindowedDocumentModel(original.model.root),
  );
  const currentRoot = materializeWindowedDocumentModel(current.root);
  const section = expected.content?.[0];
  if (expected.content?.length !== 1 || section?.type !== 'documentSection') return;
  const blocks = section.content ?? [];
  const edited = currentRoot.content?.[0]?.content ?? [];
  if (edited.length > blocks.length) {
    return patchPlainParagraphs(source, original, blocks, edited, expected, currentRoot);
  }
  const paragraphs = [];
  let changed = false;
  for (const [index, block] of blocks.entries()) {
    if (block.type !== 'paragraph') continue;
    const runs = block.content ?? [];
    const before = runs.map(node => node.text ?? '');
    const updates = new Map<number, string>();
    for (const [offset, run] of runs.entries()) {
      const after = edited[index]?.content?.[offset]?.text;
      if (run.type !== 'text' || !after || run.text === after) continue;
      if (/[\r\n\t]/.test(after)) return;
      changed = true;
      run.text = after;
      updates.set(offset, after);
    }
    paragraphs.push({ before, updates });
  }
  // Only text changed in the candidate. Compare marks too, so an existing
  // formatted run can be reused without swallowing a formatting change.
  if (JSON.stringify(expected) !== JSON.stringify(currentRoot)) return;
  if (!changed) return new Blob([source], { type: mimeType });
  if (original.trackChanges) return;

  const { zip, xml, body } = await readDocument(source);
  if (!body) return;
  const nodes = sourceParagraphs(body, blocks);
  if (!nodes || nodes.length !== paragraphs.length) return;
  for (const [index, { before, updates }] of paragraphs.entries()) {
    const node = nodes[index];
    const texts = Array.from(node.getElementsByTagNameNS(word, 't'));
    if (texts.map(text => text.textContent).join('') !== before.join('')) return;
    if (!updates.size) continue;

    // Identical paragraph text is not sufficient when Word splits runs at
    // a field, bookmark or hyperlink boundary. Require an exact mapping.
    const runs = directChildren(node, 'r');
    if (
      node.namespaceURI !== word || runs.length !== before.length || texts.length !== runs.length ||
      directChildren(node).some(child => child.namespaceURI !== word || !['pPr', 'r'].includes(child.localName))
    ) return;
    for (const [offset, run] of runs.entries()) {
      const text = texts[offset];
      if (
        text.parentNode !== run || text.textContent !== before[offset] ||
        directChildren(run).some(child => child.namespaceURI !== word || !['rPr', 't'].includes(child.localName))
      ) return;
      const after = updates.get(offset);
      if (after !== undefined) setText(text, after);
    }
  }
  return writeDocument(zip, xml);
}

function sourceParagraphs(body: Element, blocks: WorkDocumentNode[]) {
  const nodes = directChildren(body, 'p');
  const paragraphs = blocks.filter(block => block.type === 'paragraph');
  if (nodes.length === paragraphs.length) return nodes;

  // A standalone image can have its own Word paragraph without a corresponding
  // empty editor paragraph. Require a one-to-one match before skipping it.
  const ordered = blocks.filter(block => block.type === 'paragraph' || block.type === 'image');
  if (ordered.length !== nodes.length) return;
  const result: Element[] = [];
  for (const [index, block] of ordered.entries()) {
    const node = nodes[index];
    if (block.type === 'paragraph') {
      result.push(node);
      continue;
    }
    const children = directChildren(node).filter(child => child.localName !== 'pPr');
    const run = children[0];
    if (children.length !== 1 || run.namespaceURI !== word || run.localName !== 'r') return;
    const content = directChildren(run).filter(child => child.localName !== 'rPr');
    if (content.length !== 1 || content[0].namespaceURI !== word || content[0].localName !== 'drawing') return;
  }
  return result;
}

async function patchPlainParagraphs(
  source: ArrayBuffer,
  original: WorkDocumentContent,
  blocks: WorkDocumentNode[],
  edited: WorkDocumentNode[],
  expected: WorkDocumentNode,
  current: WorkDocumentNode,
): Promise<Blob | undefined> {
  if (original.trackChanges || !blocks.length) return;
  // A split replaces one simple paragraph with consecutive plain paragraphs.
  // Keep the preceding paragraph as anchor when Enter was pressed at its end.
  const extra = edited.length - blocks.length;
  let index = 0;
  while (index < blocks.length && JSON.stringify(blocks[index]) === JSON.stringify(edited[index])) index++;
  const anchor = (node?: WorkDocumentNode) =>
    node?.type === 'paragraph' && node.content?.length === 1 &&
    node.content[0].type === 'text' && !node.content[0].marks?.length;
  if (!anchor(blocks[index])) index--;
  const block = blocks[index];
  if (!anchor(block)) return;
  const parts = edited.slice(index, index + extra + 1);
  for (const part of parts) {
    if (part.type !== 'paragraph' || JSON.stringify(part.attrs) !== JSON.stringify(block.attrs)) return;
    if (part.content?.length && (!anchor(part) || /[\r\n\t]/.test(part.content[0].text ?? ''))) return;
  }
  const paragraphIndex = blocks.slice(0, index).filter(node => node.type === 'paragraph').length;
  const originals = blocks.slice();
  blocks.splice(index, 1, ...parts);
  if (JSON.stringify(expected) !== JSON.stringify(current)) return;
  const { zip, xml, body } = await readDocument(source);
  if (!body) return;
  const paragraphs = sourceParagraphs(body, originals);
  if (!paragraphs) return;
  const node = paragraphs[paragraphIndex];
  const run = node.firstElementChild;
  const text = run?.firstElementChild;
  // Never duplicate paragraph IDs, numbering, fields or revision markup.
  if (!run || !text || node.hasAttributes() || run.hasAttributes() ||
      [node, run].some(el => el.namespaceURI !== word || el.childNodes.length !== 1) ||
      run.localName !== 'r' || text.namespaceURI !== word || text.localName !== 't' ||
      text.childElementCount || text.textContent !== block.content?.[0].text) return;
  for (const part of parts) {
    const paragraph = node.cloneNode(false) as Element;
    const value = part.content?.[0]?.text;
    if (value) {
      const replacement = text.cloneNode(false) as Element;
      setText(replacement, value);
      paragraph.appendChild(run.cloneNode(false)).appendChild(replacement);
    }
    body.insertBefore(paragraph, node);
  }
  body.removeChild(node);
  return writeDocument(zip, xml);
}

function setText(text: Element, value: string) {
  text.textContent = value;
  if (value.trim() !== value) {
    text.setAttributeNS('http://www.w3.org/XML/1998/namespace', 'xml:space', 'preserve');
  }
}

const part = 'word/document.xml';

async function readDocument(source: ArrayBuffer) {
  const zip = await JSZip.loadAsync(source);
  const entry = zip.file(part);
  if (!entry) throw new Error('Missing Word document part');
  const xml = new DOMParser().parseFromString(
    decodeXmlBytes(await entry.async('uint8array'), part),
    'application/xml',
  );
  const body = directChild(xml.documentElement, 'body');
  return { zip, xml, body: body?.namespaceURI === word ? body : undefined };
}

function writeDocument(zip: JSZip, xml: Document) {
  zip.file(part, new XMLSerializer().serializeToString(xml), { createFolders: false });
  return zip.generateAsync({
    type: 'blob',
    compression: 'DEFLATE',
    mimeType,
  });
}
