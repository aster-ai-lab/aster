import { createHash } from 'node:crypto';
import { resolve } from 'node:path';

for (const name of ["HTMLBRElement", "HTMLImageElement", "HTMLLIElement", "HTMLOListElement", "HTMLTableCellElement", "HTMLTableElement", "HTMLTableRowElement", "HTMLUListElement"]) {
  Object.defineProperty(globalThis, name, { value: (window as unknown as Record<string, unknown>)[name], configurable: true });
}

const [checkout, report] = process.argv.slice(2);
const { importWorkDocumentFile } = await import(resolve(checkout, 'packages/office/src/internal/features/work/work-document-file-io.ts'));
const bytes = await Bun.file(report).arrayBuffer();

const parseStacks = new Map<string, number>();
const parseFromString = DOMParser.prototype.parseFromString;
DOMParser.prototype.parseFromString = function(source, mediaType) {
  if (mediaType === 'text/html') {
    const caller = new Error().stack?.split('\n')[2]?.trim().split('/').pop() ?? 'unknown';
    parseStacks.set(caller, (parseStacks.get(caller) ?? 0) + 1);
  }
  return parseFromString.call(this, source, mediaType);
};

const samples = [];
for (let iteration = 0; iteration < 4; iteration++) {
  performance.clearMeasures();
  parseStacks.clear();
  const file = new File([bytes], '周报.docx', {lastModified: 1});
  const result = await importWorkDocumentFile(file, 'docx');
  if (result.content.type !== 'document' || !new DOMParser().parseFromString(result.content.html, 'text/html').body.textContent?.includes('合成样本 G347')) throw new Error('Weekly report content missing');
  const { model, ...content } = result.content;
  samples.push({
    title: result.title,
    htmlParsesByCaller: Object.fromEntries(parseStacks),
    htmlAndLayoutSha256: createHash('sha256').update(JSON.stringify(content)).digest('hex'),
    modelRootSha256: createHash('sha256').update(JSON.stringify(model?.root)).digest('hex'),
    measures: Object.fromEntries(performance.getEntriesByType('measure').map(({name,duration}) => [name,duration])),
  });
}
process.stdout.write(JSON.stringify(samples, null, 2) + '\n');
