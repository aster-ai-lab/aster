import { expect, test } from 'bun:test';
import { workAgentReviewSpans } from '../src/internal/features/work/work-agent-review';

test('review preserves both texts and marks only edited words', () => {
  for (const [before, after, removed, added] of [
    ['Aster sample', 'Aster example', ['sample'], ['example']],
    ['收入 12 万，增长 3%。', '收入 15 万，增长 5%。', ['12', '3'], ['15', '5']],
    ['=SUM(A1:B4)', '=SUM(A1:B9)', ['B4'], ['B9']],
    ['👩🏽‍💻 ok', '👨‍👩‍👧‍👦 ok', ['👩🏽‍💻'], ['👨‍👩‍👧‍👦']],
    ['é\r\nx', 'é\r\nx', ['é'], ['é']],
    ['a b', 'a very b', [], ['very ']],
    ['a b', 'a', [' b'], []],
    ['', 'new', [], ['new']],
    ['same', 'same', [], []],
  ] as const) {
    const { original, proposed } = workAgentReviewSpans(before, after);
    expect(original.map(s => s.text).join('')).toBe(before);
    expect(proposed.map(s => s.text).join('')).toBe(after);
    expect(original.filter(s => s.changed).map(s => s.text)).toEqual([...removed]);
    expect(proposed.filter(s => s.changed).map(s => s.text)).toEqual([...added]);
  }
});

test('large replacements retain common context without a quadratic diff', () => {
  const before = 'old '.repeat(2000);
  const after = 'new '.repeat(2000);
  const { original, proposed } = workAgentReviewSpans('A ' + before + 'B', 'A ' + after + 'B');
  expect(original.length).toBe(3);
  expect(proposed.length).toBe(3);
  expect(original[1]).toEqual({ text: before.trimEnd(), changed: true });
  expect(proposed[1]).toEqual({ text: after.trimEnd(), changed: true });
});

test('an outsized expansion or contraction remains fully readable without per-word segmentation', () => {
  const longText = 'Title ' + 'x '.repeat(9900);
  const expanded = workAgentReviewSpans('Title', longText);
  expect(expanded.original).toEqual([{ text: 'Title', changed: true }]);
  expect(expanded.proposed).toEqual([{ text: longText, changed: true }]);
  const contracted = workAgentReviewSpans(longText, 'Title');
  expect(contracted.original).toEqual([{ text: longText, changed: true }]);
  expect(contracted.proposed).toEqual([{ text: 'Title', changed: true }]);
});

test('long unchanged prefix and suffix trim preserves exact word and grapheme boundaries', () => {
  const cjkPad = '一二三四五六七八九十'.repeat(40);
  const emojiPad = '👩🏽‍💻 季度复核 '.repeat(40);
  for (const [before, after, removed, added] of [
    [`${cjkPad}旧指标${cjkPad}`, `${cjkPad}新指标${cjkPad}`, ['旧'], ['新']],
    [`${emojiPad}e\u0301 2025 ${emojiPad}`, `${emojiPad}\u00e9 2026 ${emojiPad}`, ['e\u0301', '2025'], ['\u00e9', '2026']],
    [`${'word '.repeat(80)}internationalization${' tail'.repeat(80)}`, `${'word '.repeat(80)}international${' tail'.repeat(80)}`, ['internationalization'], ['international']],
  ] as const) {
    const { original, proposed } = workAgentReviewSpans(before, after);
    expect(original.map(s => s.text).join('')).toBe(before);
    expect(proposed.map(s => s.text).join('')).toBe(after);
    expect(original.filter(s => s.changed).map(s => s.text)).toEqual([...removed]);
    expect(proposed.filter(s => s.changed).map(s => s.text)).toEqual([...added]);
    // Ensure outer unchanged context is merged into single unchanged spans on each side.
    expect(original[0].changed).toBe(false);
    expect(original.at(-1)?.changed).toBe(false);
    expect(proposed[0].changed).toBe(false);
    expect(proposed.at(-1)?.changed).toBe(false);
  }
});
