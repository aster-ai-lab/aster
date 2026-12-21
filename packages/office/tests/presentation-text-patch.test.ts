import { afterAll, beforeAll, expect, it } from 'bun:test';
import { createRequire } from 'node:module';
import JSZip from 'jszip';
import { patchPptxText } from '../src/internal/features/work/work-pptx-text-patch';
import { presentationSlideView } from '../src/internal/features/work/work-presentation-layouts';
import { createWorkArtifact } from '../src/internal/features/work/work-templates';

const { JSDOM } = createRequire(new URL('../../ui/package.json', import.meta.url))('jsdom');
const previous = { Element: globalThis.Element, DOMParser: globalThis.DOMParser, XMLSerializer: globalThis.XMLSerializer };
beforeAll(() => {
  const { window } = new JSDOM('');
  Object.assign(globalThis, { Element: window.Element, DOMParser: window.DOMParser, XMLSerializer: window.XMLSerializer });
});
afterAll(() => { Object.assign(globalThis, previous); });

it('patches only the imported shape even with duplicate text and preserves other PPTX parts', async () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw Error();
  const shape = content.slides[0].elements[0];
  shape.text = 'Before';
  shape.textRuns = [{ text: 'Before', bold: true }];
  const part = 'ppt/slides/slide7.xml';
  const zip = new JSZip();
  const block = '<sp><txBody><p><r><t>Before</t></r></p></txBody></sp>';
  zip.file(part, '<sld><spTree>' + block + block + '</spTree></sld>');
  zip.file('ppt/media/image1.png', new Uint8Array([1, 2, 3]));
  const file = new File([await zip.generateAsync({type:'uint8array'})], '测试.pptx');
  const targets = new Map([[shape.id, {part, index: 1}]]);
  const source = { file, content, targets, notesParts: new Map<string, string>() };
  const next = structuredClone(content);
  const edited = next.slides[0].elements[0];
  edited.text = edited.textRuns![0].text = 'A & B';
  const result = await patchPptxText(source, next);
  if (!result) throw Error('Expected preserved archive');
  const saved = await JSZip.loadAsync(await result.arrayBuffer());
  expect(await saved.file(part)!.async('string')).toContain(block + block.replace('Before', 'A &amp; B'));
  expect(await saved.file('ppt/media/image1.png')!.async('uint8array')).toEqual(new Uint8Array([1, 2, 3]));
  next.slides[0].notes = 'Human notes';
  expect(await patchPptxText(source, next)).toBeUndefined();
  expect(await patchPptxText(source, content)).toBe(file);
});

it('keeps master prompts off an imported blank layout', () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw Error();
  const slide = content.slides[0];
  const prompt = { ...slide.elements[0], placeholder: { key: 'body', type: 'body' } };
  const masters = [{ id: 'master', name: 'Master', elements: [prompt], background: '#fff' }];
  const layouts = [{ id: 'layout', masterId: 'master', name: 'Blank', sourceType: 'blank', elements: ['dt', 'ftr', 'sldNum'].map(type => ({ ...prompt, placeholder: {key: type, type} })) }];
  expect(presentationSlideView({ ...content, masters, layouts }, slide).placeholderElements).toEqual([]);
});

it('edits notes by placeholder and relationship, retaining fields, run style and other pages', async () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw Error();
  const slide = content.slides[0];
  slide.notes = '原文';
  const part = 'ppt/notesSlides/notesSlide9.xml';
  const zip = new JSZip();
  const body = '<p:nvSpPr><p:nvPr><p:ph type="body"/></p:nvPr></p:nvSpPr>';
  const number = '<p:sp><p:txBody><a:p><a:fld type="slidenum"><a:t>原文</a:t></a:fld></a:p></p:txBody></p:sp>';
  const xml = '<p:notes xmlns:p="urn:p" xmlns:a="urn:a"><p:cSld><p:spTree>' + number +
    '<p:sp>' + body + '<p:txBody><a:p><a:r><a:rPr b="1"/><a:t>原文</a:t></a:r></a:p></p:txBody></p:sp>' +
    '</p:spTree></p:cSld></p:notes>';
  zip.file(part, xml);
  zip.file('ppt/notesSlides/notesSlide1.xml', xml);
  const source = {
    content,
    targets: new Map(),
    notesParts: new Map([[slide.id, part]]),
    file: new File([await zip.generateAsync({ type: 'uint8array' })], '讲稿.pptx'),
  };
  const next = structuredClone(content);
  next.slides[0].notes = '复核 & <确认>\n\n附注';
  const saved = await patchPptxText(source, next);
  if (!saved) throw Error('Expected notes-only patch');
  const result = await JSZip.loadAsync(await saved.arrayBuffer());
  const patched = await result.file(part)!.async('string');
  expect(patched).toContain(number);
  expect(patched).toContain('<a:rPr b="1"/><a:t>复核 &amp; &lt;确认&gt;</a:t>');
  expect(patched).toContain('<a:p><a:r><a:t/></a:r></a:p><a:p><a:r><a:t>附注</a:t>');
  expect(await result.file('ppt/notesSlides/notesSlide1.xml')!.async('string')).toBe(xml);
  next.slides[0].notes = '';
  const cleared = await patchPptxText(source, next);
  if (!cleared) throw Error('Expected cleared notes');
  const empty = await JSZip.loadAsync(await cleared.arrayBuffer());
  expect(await empty.file(part)!.async('string')).toContain('<a:rPr b="1"/><a:t/>');
  for (const invalid of [
    xml.replace('type="body"', 'type="ftr"'),
    xml.replace('<a:rPr b="1"/>', '<a:rPr b="1"><a:hlinkClick/></a:rPr>'),
    xml.replace('</a:r>', '</a:r><a:r><a:t/></a:r>'),
    xml.replace('<a:rPr b="1"/><a:t>原文', '<a:t>外部修改'),
  ]) {
    zip.file(part, invalid);
    const file = new File([await zip.generateAsync({ type: 'uint8array' })], '讲稿.pptx');
    expect(await patchPptxText({ ...source, file }, next)).toBeUndefined();
  }
});

it('patches indexed table cells atomically and declines merged or stale cells', async () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw Error();
  const table = content.slides[0].elements[0];
  table.type = 'table';
  table.table = { rows: [['A', 'B'], ['A', 'B']], headerRows: 1 };
  const part = 'ppt/slides/slide4.xml';
  const row = '<tr>' + ['A', 'B'].map((text) =>
    '<tc><txBody><p><r><t>' + text + '</t></r></p></txBody></tc>',
  ).join('') + '</tr>';
  const source = '<sld><spTree><graphicFrame><graphic><graphicData><tbl>' +
    row + row + '</tbl></graphicData></graphic></graphicFrame></spTree></sld>';
  const next = structuredClone(content);
  next.slides[0].elements[0].table!.rows[1] = ['团队', '金额'];
  const patch = async (xml: string) => {
    const zip = new JSZip();
    zip.file(part, xml);
    const file = new File([await zip.generateAsync({ type: 'uint8array' })], '表格.pptx');
    return patchPptxText({
      content, file, notesParts: new Map(), targets: new Map([[table.id, { part, index: 0 }]]),
    }, next);
  };
  const saved = await patch(source);
  if (!saved) throw Error('Expected updated table');
  const result = await JSZip.loadAsync(await saved.arrayBuffer());
  expect(await result.file(part)!.async('string')).toContain(row + row.replace('>A<', '>团队<').replace('>B<', '>金额<'));
  expect(await patch(source.replace('<tc>', '<tc gridSpan="2">'))).toBeUndefined();
  expect(await patch(source.replaceAll('<t>B</t>', '<t>C</t>'))).toBeUndefined();
  next.slides[0].elements[0].table!.rows.push(['新增', '一行']);
  expect(await patch(source)).toBeUndefined();
});

it('surgically reorders slides and patches multi-line plain text while declining sectioned decks', async () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw Error();
  content.slides = content.slides.slice(0, 2);
  const firstShape = content.slides[0].elements[0];
  firstShape.text = 'Slide One';
  firstShape.textRuns = [{ text: 'Slide One', bold: true }];
  const slide1Xml =
    '<p:sld xmlns:p="urn:p" xmlns:a="urn:a"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:rPr b="1"/><a:t>Slide One</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>';
  const slide2Xml =
    '<p:sld xmlns:p="urn:p" xmlns:a="urn:a"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>Slide Two</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>';
  const presXml =
    '<p:presentation xmlns:p="urn:p" xmlns:r="urn:r"><p:sldIdLst><p:sldId id="256" r:id="rId1"/><p:sldId id="257" r:id="rId2"/></p:sldIdLst></p:presentation>';
  const media = new Uint8Array([9, 8, 7, 6]);
  const buildArchive = async (presentationXml: string) => {
    const zip = new JSZip();
    zip.file('ppt/presentation.xml', presentationXml);
    zip.file('ppt/slides/slide1.xml', slide1Xml);
    zip.file('ppt/slides/slide2.xml', slide2Xml);
    zip.file('ppt/media/image1.png', media);
    return new File([await zip.generateAsync({ type: 'uint8array' })], 'order.pptx');
  };

  const file = await buildArchive(presXml);
  const targets = new Map([[firstShape.id, { part: 'ppt/slides/slide1.xml', index: 0 }]]);
  const next = structuredClone(content);
  next.slides = [next.slides[1], next.slides[0]];
  next.slides[1].elements[0].text = 'Reordered\nLine 2';
  next.slides[1].elements[0].textRuns![0].text = 'Reordered\nLine 2';

  const saved = await patchPptxText({ file, content, targets, notesParts: new Map() }, next);
  if (!saved) throw Error('Expected surgical reorder + multi-line patch');
  const result = await JSZip.loadAsync(await saved.arrayBuffer());
  const savedPres = await result.file('ppt/presentation.xml')!.async('string');
  expect(savedPres.indexOf('rId2')).toBeGreaterThan(-1);
  expect(savedPres.indexOf('rId1')).toBeGreaterThan(savedPres.indexOf('rId2'));
  const savedSlide1 = await result.file('ppt/slides/slide1.xml')!.async('string');
  expect(savedSlide1).toContain('<a:t>Reordered</a:t>');
  expect(savedSlide1).toContain('<a:t>Line 2</a:t>');
  expect(await result.file('ppt/slides/slide2.xml')!.async('string')).toBe(slide2Xml);
  expect(await result.file('ppt/media/image1.png')!.async('uint8array')).toEqual(media);

  // Fail closed when presentation contains PowerPoint sections.
  const sectionedPres = presXml.replace(
    '</p:presentation>',
    '<p:extLst><p:ext><p:sectionLst><p:section name="S1"/></p:sectionLst></p:ext></p:extLst></p:presentation>',
  );
  const sectionedFile = await buildArchive(sectionedPres);
  expect(
    await patchPptxText({ file: sectionedFile, content, targets, notesParts: new Map() }, next),
  ).toBeUndefined();
});
