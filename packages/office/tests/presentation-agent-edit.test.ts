import { expect, it } from 'bun:test';
import { applyPresentationAgentProposalChanges } from '../src/internal/features/work/work-agent-proposal-apply';
import {
  presentationAgentProposalTargets,
  presentationAgentSelection,
} from '../src/internal/features/work/work-presentation-agent-context';
import { createWorkArtifact } from '../src/internal/features/work/work-templates';

it('keeps human changes to the same element and applies independent Agent edits without losing notes', () => {
  const artifact = createWorkArtifact('strategy-deck');
  if (artifact.content.type !== 'presentation') throw new Error('Expected presentation');
  const content = artifact.content;
  const slide = content.slides[0];
  const target = slide.elements.find((element) => element.type === 'text');
  if (!target) throw new Error('Expected title');
  const change = { id: `text:${target.id}`, label: 'Title', before: target.text ?? '', after: 'Agent title', reason: '' };
  const human = { ...content, slides: content.slides.map((item) => item.id === slide.id ? {
    ...item, notes: 'Human notes', elements: item.elements.map((element) => element.id === target.id ? { ...element, text: 'Human title' } : element),
  } : item) };
  const conflict = applyPresentationAgentProposalChanges(human, slide.id, [change]);
  expect(conflict.result.appliedTargetIds).toEqual([]);
  expect(conflict.result.conflicts).toHaveLength(1);
  expect(conflict.content).toBe(human);
  const independent = { ...content, slides: content.slides.map((item) => item.id === slide.id ? { ...item, notes: 'Human notes' } : item) };
  const applied = applyPresentationAgentProposalChanges(independent, slide.id, [change]);
  expect(applied.result.appliedTargetIds).toEqual([change.id]);
  expect(applied.content.slides[0].notes).toBe('Human notes');
  expect(applied.content.slides[0].elements.find((element) => element.id === target.id)?.text).toBe('Agent title');
});

it('rejects the entire slide proposal if any target changed', () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw new Error('Expected presentation');
  const slide = content.slides[0];
  const notes = { id: 'notes', label: 'Notes', before: slide.notes ?? '', after: 'Draft', reason: '' };
  const outcome = applyPresentationAgentProposalChanges(content, slide.id, [
    notes, { ...notes, id: 'text:deleted' },
  ]);
  expect(outcome.result.appliedTargetIds).toEqual([]);
  expect(outcome.content).toBe(content);
});

it('tracks the original text box across reordering and protects its formatting', () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw new Error('Expected presentation');
  const original = content.slides[0];
  const target = original.elements.find((element) => element.type === 'text');
  if (!target) throw new Error('Expected title');
  const run = { text: 'Original', bold: true, color: '#ABCDEF' };
  const title = { ...target, text: run.text, textRuns: [run] };
  const slide = { ...original, elements: [title] };
  const change = { id: 'text:' + title.id, label: 'Title', before: run.text, after: 'Draft', reason: '' };
  const reordered = { ...content, slides: [...content.slides.slice(1), { ...slide, notes: 'Human notes' }] };
  const applied = applyPresentationAgentProposalChanges(reordered, slide.id, [change], slide);
  const saved = applied.content.slides.at(-1)!;
  expect(saved.notes).toBe('Human notes');
  expect(saved.elements[0].textRuns).toEqual([{ ...run, text: change.after }]);
  const mixed = { ...slide, elements: [{ ...title, textRuns: [{ text: 'Ori' }, { text: 'ginal', italic: true }] }] };
  const mixedDeck = { ...content, slides: [mixed] };
  expect(applyPresentationAgentProposalChanges(mixedDeck, slide.id, [change], mixed).content).toBe(mixedDeck);
  for (const elements of [[], [{ ...title, bold: !title.bold }], [{ ...title, textRuns: [{ text: 'Ori' }, { text: 'ginal', italic: true }] }]]) {
    const edited = { ...content, slides: [{ ...slide, elements }] };
    const outcome = applyPresentationAgentProposalChanges(edited, slide.id, [change], slide);
    expect(outcome.content).toBe(edited);
    expect(outcome.result.conflicts).toHaveLength(1);
  }
});

it('validates a table batch against the original slide and applies all cells together', () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw Error();
  const slide = content.slides[0];
  const shape = slide.elements[0];
  shape.type = 'table';
  shape.table = { rows: [['部门', '金额'], ['研发', '123']], headerRows: 1 };
  const changes = ['团队', '预算'].map((after, column) => ({
    id: 'table:' + shape.id + ':0:' + column, label: 'Header', reason: '',
    before: shape.table!.rows[0][column], after,
  }));
  const snapshot = structuredClone(slide);
  const applied = applyPresentationAgentProposalChanges(content, slide.id, changes, snapshot);
  expect(applied.result.appliedTargetIds).toEqual(changes.map((item) => item.id));
  expect(applied.content.slides[0].elements[0].table?.rows).toEqual([['团队', '预算'], ['研发', '123']]);
  expect(slide).toEqual(snapshot);
  shape.table.rows[0][1] = '人工';
  const rejected = applyPresentationAgentProposalChanges(content, slide.id, changes, snapshot);
  expect(rejected.result.appliedTargetIds).toEqual([]);
  expect(rejected.content).toBe(content);
  expect(shape.table.rows[0]).toEqual(['部门', '人工']);
});

it('omits multi-run formatted slide boxes from proposal targets while keeping them in read-only slide context', () => {
  const { content } = createWorkArtifact('strategy-deck');
  if (content.type !== 'presentation') throw Error();
  const base = content.slides[0];
  const sample = base.elements.find((element) => element.type === 'text');
  if (!sample) throw Error();
  const plain = {
    ...sample,
    id: 'el-plain',
    text: 'Editable title',
    textRuns: [{ text: 'Editable title', bold: true }],
  };
  const mixed = {
    ...sample,
    id: 'el-mixed',
    text: 'Bold lead body',
    textRuns: [{ text: 'Bold lead ', bold: true }, { text: 'body' }],
  };
  const slide = { ...base, elements: [plain, mixed] };
  const deck = { ...content, slides: [slide] };

  // Selecting only the mixed-format box falls back to chat-only (zero targets)
  expect(presentationAgentProposalTargets(slide, mixed)).toEqual([]);
  // Selecting the whole slide exposes only the editable box while retaining mixed text in context
  const slideTargets = presentationAgentProposalTargets(slide);
  expect(slideTargets.map((target) => target.id)).toEqual(['text:el-plain']);
  expect(presentationAgentSelection(slide, 0, 1)).toContain('Bold lead body');

  const applied = applyPresentationAgentProposalChanges(
    deck,
    slide.id,
    slideTargets.map((target) => ({ ...target, after: 'Updated title', reason: '' })),
    slide,
  );
  expect(applied.result.appliedTargetIds).toEqual(['text:el-plain']);
  expect(applied.content.slides[0].elements[0].text).toBe('Updated title');
  expect(applied.content.slides[0].elements[1].textRuns).toEqual(mixed.textRuns);
});
