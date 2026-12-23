import { expect, test } from 'bun:test';
import {
  createWorkAgentProposalRequest,
  WORK_AGENT_PROPOSAL_PROTOCOL,
  workAgentProposalInstruction,
  workAgentProposalStatus,
} from '../src/internal/features/work/work-agent-proposal';

test('a valid prefix must not mask a duplicate beyond the proposal limit', () => {
  const targets = Array.from({ length: 200 }, (_, i) => ({
    id: String(i),
    label: String(i),
    before: 'before',
  }));
  const request = createWorkAgentProposalRequest({
    title: 'review',
    description: '',
    targets,
    apply: () => { throw new Error('review cannot edit'); },
  });
  const changes = targets.map(({ id }) => ({ targetId: id, after: 'after' }));
  const status = () => workAgentProposalStatus([
    { role: 'user', content: request.id },
    { role: 'assistant', content: JSON.stringify({
      protocol: WORK_AGENT_PROPOSAL_PROTOCOL,
      requestId: request.id,
      changes,
    }) },
  ], request).state;
  expect(status()).toBe('ready');
  changes.push({ targetId: '0', after: 'unexpected' });
  expect(status()).toBe('invalid');
});

test('a partial manifest cannot authorize edits to part of a selection', () => {
  const first = { id: 'A1', label: 'Sheet!A1', before: 'Title' };
  for (const targets of [
    [first, first],
    [first, { ...first, id: 'B1', before: 'x'.repeat(12001) }],
    Array.from({ length: 201 }, (_, i) => ({ ...first, id: 'A' + (i + 1) })),
  ]) {
    const request = createWorkAgentProposalRequest({
      title: 'Review',
      description: '',
      targets,
      apply: () => { throw new Error('incomplete manifest'); },
    });
    expect(request.targets.length).toBe(0);
  }
});

test('distinguishes a validated no-op from a malformed or unrelated response', () => {
  const request = createWorkAgentProposalRequest({
    title: 'Review',
    description: '',
    targets: [{id: 'title', label: 'Title', before: 'Original'}],
    apply: () => { throw new Error('no changes to apply'); },
  });
  const status = (changes: unknown, requestId = request.id) => workAgentProposalStatus([
    { role: 'user', content: request.id },
    { role: 'assistant', content: JSON.stringify({
      protocol: WORK_AGENT_PROPOSAL_PROTOCOL, requestId, changes,
    }) },
  ], request).state;
  expect(status([])).toBe('unchanged');
  const same = { targetId: 'title', after: 'Original' };
  expect(status([same])).toBe('unchanged');
  expect(status([same, same])).toBe('invalid');
  expect(status([same, { targetId: 'unknown', after: 'Original' }])).toBe('invalid');
  expect(status([], 'another')).toBe('invalid');
  expect(status(null)).toBe('invalid');
});

test('speaker notes can read a selection without granting write access to the source', () => {
  const notes = (readOnlyContext: string, before = '') =>
    createWorkAgentProposalRequest({
      title: 'Notes',
      description: '',
      targets: [{ id: 'notes', before, label: 'Speaker notes' }],
      readOnlyContext,
      apply: () => { throw new Error('Review cannot edit'); },
    });
  const request = notes('Quarterly results');
  const prompt = workAgentProposalInstruction('Write notes', request);
  expect(prompt).toContain('"readOnlyContext": "Quarterly results"');
  expect(request.targets.map((target) => target.id)).toEqual(['notes']);
  const status = (targetId: string) => workAgentProposalStatus([
    { role: 'user', content: prompt },
    { role: 'assistant', content: JSON.stringify({
      protocol: WORK_AGENT_PROPOSAL_PROTOCOL,
      requestId: request.id,
      changes: [{ targetId, after: 'Talk about the results' }],
    }) },
  ], request).state;
  expect(status('notes')).toBe('ready');
  expect(status('text:title')).toBe('invalid');
  const tooLong = notes('x'.repeat(12_001));
  expect(tooLong.targets).toHaveLength(0);
  expect(tooLong.readOnlyContext).toBeUndefined();
  expect(notes('x'.repeat(12_000), 'a'.repeat(12_000)).targets).toHaveLength(0);
});

test('one reply must not offer multiple proposals for the same request', () => {
  const request = createWorkAgentProposalRequest({
    title: 'Review',
    description: '',
    targets: [{ id: 'title', label: 'Title', before: 'Original' }],
    apply: () => { throw new Error('review cannot edit'); },
  });
  const block = (after: unknown) => [
    '```json',
    JSON.stringify({
      protocol: WORK_AGENT_PROPOSAL_PROTOCOL,
      requestId: request.id,
      changes: [{ targetId: 'title', after }],
    }),
    '```',
  ].join('\n');
  const status = (content: string) => workAgentProposalStatus([
    { role: 'user', content: request.id },
    { role: 'assistant', content },
  ], request).state;
  const first = block('First');
  expect(status(first)).toBe('ready');
  expect(status(first + '\n' + first)).toBe('invalid');
  expect(status(first + '\n' + block('Second'))).toBe('invalid');
  expect(status(block(123) + '\n' + first)).toBe('invalid');
});

test('rejects every pair of matching proposal blocks regardless of order', () => {
  const request = createWorkAgentProposalRequest({
    title: 'Review',
    description: '',
    targets: [{ id: 'A', label: 'A', before: 'Original' }],
    apply: () => { throw new Error('review cannot edit'); },
  });
  const valid = { targetId: 'A', after: 'Revision' };
  const blocks = [
    [],
    [valid],
    [valid, valid],
    [valid, { ...valid, targetId: 'B' }],
    [{ ...valid, after: 12 }],
    null,
  ].map(changes => [
    '```json',
    JSON.stringify({ protocol: WORK_AGENT_PROPOSAL_PROTOCOL, requestId: request.id, changes }),
    '```',
  ].join('\n'));
  for (const first of blocks) {
    for (const second of blocks) {
      expect(workAgentProposalStatus([
        { role: 'user', content: request.id },
        { role: 'assistant', content: [first, second].join('\n') },
      ], request).state).toBe('invalid');
    }
  }
});

test('Markdown fences inside a JSON string preserve a single review and cannot hide duplicates', () => {
  const request = createWorkAgentProposalRequest({
    title: 'Review',
    description: '',
    targets: [{ id: 'md', label: 'Markdown', before: 'Original' }],
    apply: () => { throw new Error('no changes to apply'); },
  });
  const after = 'A "sample"\n```js\nconst value = {};\n```';
  const json = JSON.stringify({
    protocol: WORK_AGENT_PROPOSAL_PROTOCOL,
    requestId: request.id,
    changes: [{ targetId: 'md', after }],
  });
  const fenced = ['```json', json, '```'].join('\n');
  const status = (content: string) => workAgentProposalStatus([
    { role: 'user', content: request.id },
    { role: 'assistant', content },
  ], request);
  for (const content of [json, fenced]) {
    const result = status(content);
    expect(result.state).toBe('ready');
    if (result.state === 'ready') expect(result.proposal.changes[0]?.after).toBe(after);
  }
  expect(status(fenced + '\n' + fenced).state).toBe('invalid');
});
