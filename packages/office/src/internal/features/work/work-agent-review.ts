import { boundedDocumentSequenceDiff } from './work-document-compare-diff';

let segmenter: Intl.Segmenter | undefined;

/** Lossless display spans. The unmodified proposal remains the only input to apply. */
export function workAgentReviewSpans(before: string, after: string) {
  const original: { text: string; changed: boolean }[] = [];
  const proposed: typeof original = [];
  const append = (side: typeof original, text: string, changed: boolean) => {
    if (!text) return;
    const last = side.at(-1);
    if (last?.changed === changed) last.text += text;
    else side.push({ text, changed });
  };
  // A batch can expand or shrink 200 cells by up to 20,000 characters each.
  // Bound segmentation symmetrically and keep both full texts visible.
  if (
    before === after || !before || !after ||
    after.length > 2048 + 4 * before.length ||
    before.length > 2048 + 4 * after.length ||
    typeof Intl.Segmenter !== 'function'
  ) {
    append(original, before, before !== after);
    append(proposed, after, before !== after);
    return { original, proposed };
  }

  // Strip long identical outer spans before Intl.Segmenter, keeping a 64-unit
  // guard around the change so boundary words still segment intact.
  const minimumLength = Math.min(before.length, after.length);
  let commonPrefix = 0;
  while (commonPrefix < minimumLength && before.charCodeAt(commonPrefix) === after.charCodeAt(commonPrefix)) {
    commonPrefix++;
  }
  let commonSuffix = 0;
  while (
    commonSuffix < minimumLength - commonPrefix &&
    before.charCodeAt(before.length - 1 - commonSuffix) === after.charCodeAt(after.length - 1 - commonSuffix)
  ) {
    commonSuffix++;
  }
  const guard = 64;
  let outerPrefix = commonPrefix > guard * 2 ? commonPrefix - guard : 0;
  while (outerPrefix > 0 && isContinuationCodeUnit(before.charCodeAt(outerPrefix))) {
    outerPrefix--;
  }
  let outerSuffix = commonSuffix > guard * 2 ? commonSuffix - guard : 0;
  while (outerSuffix > 0 && isContinuationCodeUnit(before.charCodeAt(before.length - outerSuffix))) {
    outerSuffix--;
  }
  const beforeMiddle = before.slice(outerPrefix, before.length - outerSuffix);
  const afterMiddle = after.slice(outerPrefix, after.length - outerSuffix);

  append(original, before.slice(0, outerPrefix), false);
  append(proposed, after.slice(0, outerPrefix), false);

  segmenter ??= new Intl.Segmenter(undefined, { granularity: 'word' });
  const left = Array.from(segmenter.segment(beforeMiddle), part => part.segment);
  const right = Array.from(segmenter.segment(afterMiddle), part => part.segment);
  let start = 0;
  while (start < left.length && left[start] === right[start]) start++;
  let end = 0;
  while (
    end < Math.min(left.length, right.length) - start &&
    left[left.length - end - 1] === right[right.length - end - 1]
  ) end++;

  const prefix = left.slice(0, start).join('');
  const suffix = left.slice(left.length - end).join('');
  append(original, prefix, false);
  append(proposed, prefix, false);
  const a = left.slice(start, left.length - end);
  const b = right.slice(start, right.length - end);
  // Bound both matrix allocation and the number of inline marks in the WebView.
  const steps = a.length && b.length
    ? boundedDocumentSequenceDiff(a, b, Object.is, 65_536)
    : null;
  if (!steps || steps.length > 128) {
    append(original, a.join(''), true);
    append(proposed, b.join(''), true);
  } else {
    for (const step of steps) {
      append(original, step.left.join(''), step.kind === 'delete');
      append(proposed, step.right.join(''), step.kind === 'insert');
    }
  }
  append(original, suffix, false);
  append(proposed, suffix, false);
  append(original, before.slice(before.length - outerSuffix), false);
  append(proposed, after.slice(after.length - outerSuffix), false);
  return { original, proposed };
}

function isContinuationCodeUnit(code: number): boolean {
  return (
    (code >= 0xdc00 && code <= 0xdfff) || // UTF-16 low surrogate
    (code >= 0x0300 && code <= 0x036f) || // Combining Diacritical Marks
    (code >= 0xfe00 && code <= 0xfe0f) || // Variation Selectors
    code === 0x200d // Zero-Width Joiner
  );
}
