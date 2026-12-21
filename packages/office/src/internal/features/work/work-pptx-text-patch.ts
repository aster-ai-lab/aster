import JSZip from 'jszip';
import { childPath, descendants, directChild, directChildren, firstDescendant, parseXml } from './work-ooxml-package';
import { decodeXmlBytes } from './work-ooxml-xml';
import type { PptxImportResult } from './work-pptx-import';
import type { WorkPresentationContent } from './work-types';

interface Original {
  file: File;
  content: WorkPresentationContent;
  targets: PptxImportResult['textTargets'];
  notesParts: PptxImportResult['notesParts'];
}

type TextEdit = { before: string; after: string };
type PartEdit = { part: string } & (
  | ({ kind: 'notes' } & TextEdit)
  | ({ kind: 'text'; index: number } & TextEdit)
  | { kind: 'table'; index: number; cells: (TextEdit & { row: number; column: number })[] }
);

// Only use the original archive when slide order and text substitutions account
// for the entire edit. A simultaneous move or style change needs full export.
export async function patchPptxText(original: Original, content: WorkPresentationContent): Promise<Blob | undefined> {
  if (content.slides.length !== original.content.slides.length) return;
  const originalIndexBySlideId = new Map<string, number>();
  for (const [index, slide] of original.content.slides.entries()) {
    originalIndexBySlideId.set(slide.id, index);
  }
  const slideOrder: number[] = [];
  const seenIndices = new Set<number>();
  for (const nextSlide of content.slides) {
    const originalIndex = originalIndexBySlideId.get(nextSlide.id);
    if (originalIndex === undefined || seenIndices.has(originalIndex)) return;
    seenIndices.add(originalIndex);
    slideOrder.push(originalIndex);
  }
  const reordered = slideOrder.some((originalIndex, index) => originalIndex !== index);

  const edits: PartEdit[] = [];
  const expected = structuredClone(original.content);
  if (reordered) {
    expected.slides = slideOrder.map((originalIndex) => expected.slides[originalIndex]);
  }
  for (const [i, slide] of expected.slides.entries()) {
    const nextSlide = content.slides[i];
    if (!nextSlide || nextSlide.id !== slide.id) return;
    if (nextSlide.notes !== slide.notes) {
      const part = original.notesParts.get(slide.id);
      if (!part) return;
      edits.push({ kind: 'notes', part, before: slide.notes ?? '', after: nextSlide.notes ?? '' });
      slide.notes = nextSlide.notes;
    }
    for (const [j, shape] of slide.elements.entries()) {
      const next = nextSlide.elements[j];
      if (!next || next.id !== shape.id) return;
      const target = original.targets.get(shape.id);
      if (shape.table && next.table && target) {
        const cells = [];
        for (const [row, values] of shape.table.rows.entries()) {
          for (const [column, before] of values.entries()) {
            const after = next.table.rows[row]?.[column];
            if (after === undefined) return;
            if (after !== before) {
              cells.push({ row, column, before, after });
              values[column] = after;
            }
          }
        }
        if (cells.length) edits.push({ kind: 'table', ...target, cells });
      }
      if (next.text === shape.text) continue;
      if (!target || !shape.text || !next.text || (shape.textRuns?.length ?? 0) > 1) return;
      edits.push({ kind: 'text', ...target, before: shape.text, after: next.text });
      shape.text = next.text;
      if (shape.textRuns?.length) shape.textRuns[0].text = next.text;
    }
  }
  if (JSON.stringify(expected) !== JSON.stringify(content)) return;
  if (!reordered && !edits.length) return original.file;

  const zip = await JSZip.loadAsync(await original.file.arrayBuffer());
  const parts = new Map<string, Document>();
  if (reordered) {
    const presentationEntry = zip.file('ppt/presentation.xml');
    if (!presentationEntry) return;
    const presentationXml = parseXml(
      decodeXmlBytes(await presentationEntry.async('uint8array'), 'ppt/presentation.xml'),
    );
    if (descendants(presentationXml, 'section').length) return;
    const sldIdLst = firstDescendant(presentationXml, 'sldIdLst');
    const sldIds = sldIdLst ? directChildren(sldIdLst, 'sldId') : [];
    if (!sldIdLst || sldIds.length !== slideOrder.length) return;
    for (const originalIndex of slideOrder) {
      sldIdLst.appendChild(sldIds[originalIndex]);
    }
    parts.set('ppt/presentation.xml', presentationXml);
  }
  for (const edit of edits) {
    const { part } = edit;
    let xml = parts.get(part);
    if (!xml) {
      const entry = zip.file(part);
      if (!entry) return;
      xml = parseXml(decodeXmlBytes(await entry.async('uint8array'), part));
      parts.set(part, xml);
    }
    if (edit.kind === 'notes') {
      if (!patchSpeakerNotes(xml, edit.before, edit.after)) return;
      continue;
    }
    const tree = firstDescendant(xml, 'spTree');
    const shape = tree && directChildren(tree)[edit.index];
    if (edit.kind === 'table') {
      if (shape?.localName !== 'graphicFrame') return;
      const table = childPath(shape, 'graphic', 'graphicData', 'tbl');
      if (!table || descendants(table, 'tc').some((cell) =>
        ['gridSpan', 'rowSpan', 'hMerge', 'vMerge'].some((key) => cell.hasAttribute(key)),
      )) return;
      const rows = directChildren(table, 'tr').map((row) => directChildren(row, 'tc'));
      for (const cell of edit.cells) {
        const body = childPath(rows[cell.row]?.[cell.column], 'txBody');
        if (!body || !patchPlainParagraphs(body, cell.before, cell.after)) return;
      }
      continue;
    }
    if (!shape || shape.localName !== 'sp') return;
    if (!/[\r\n]/.test(edit.before) && !/[\r\n]/.test(edit.after)) {
      if (descendants(shape, 't').length !== 1) return;
      const text = childPath(shape, 'txBody', 'p', 'r', 't');
      if (!text || text.textContent !== edit.before) return;
      text.textContent = edit.after;
      continue;
    }
    const body = directChild(shape, 'txBody');
    if (!body || !patchPlainParagraphs(body, edit.before, edit.after)) return;
  }
  for (const [part, xml] of parts) {
    zip.file(part, new XMLSerializer().serializeToString(xml), { createFolders: false });
  }
  return zip.generateAsync({
    type: 'blob',
    compression: 'DEFLATE',
    mimeType: 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  });
}

// Only touch the body placeholder. Date, footer and slide-number placeholders
// can have the same text, and fields and mixed runs need richer editing.
function patchSpeakerNotes(xml: Document, before: string, after: string): boolean {
  if (xml.documentElement.localName !== 'notes') return false;
  const bodies = descendants(xml, 'sp').filter(
    (shape) => childPath(shape, 'nvSpPr', 'nvPr', 'ph')?.getAttribute('type') === 'body',
  );
  if (bodies.length !== 1) return false;
  const body = directChild(bodies[0], 'txBody');
  return !!body && patchPlainParagraphs(body, before, after);
}

function patchPlainParagraphs(body: Element, before: string, after: string): boolean {
  const xml = body.ownerDocument;
  const paragraphs = directChildren(body, 'p');
  const first = paragraphs[0];
  if (!first) return false;
  const lines: string[] = [];
  for (const paragraph of paragraphs) {
    const runs = directChildren(paragraph, 'r');
    if (
      runs.length > 1 ||
      directChildren(paragraph).some((child) => !['pPr', 'r', 'endParaRPr'].includes(child.localName)) ||
      (runs.length && directChildren(runs[0], 't').length !== 1) ||
      descendants(paragraph, 'hlinkClick').length
    ) return false;
    lines.push(childPath(paragraph, 'r', 't')?.textContent ?? '');
  }
  if (lines.join('\n') !== before) return false;

  const create = (name: string) =>
    xml.createElementNS(first.namespaceURI, first.prefix ? first.prefix + ':' + name : name);
  const replacement = after.split(/\r\n?|\n/);
  for (const [index, line] of replacement.entries()) {
    if (line === lines[index]) continue;
    const paragraph = paragraphs[index] ?? body.appendChild(create('p'));
    let text = childPath(paragraph, 'r', 't');
    if (!text) {
      const run = paragraph.insertBefore(create('r'), directChild(paragraph, 'endParaRPr') ?? null);
      text = run.appendChild(create('t'));
    }
    text.textContent = line;
  }
  for (const extra of paragraphs.slice(replacement.length)) extra.remove();
  return true;
}
