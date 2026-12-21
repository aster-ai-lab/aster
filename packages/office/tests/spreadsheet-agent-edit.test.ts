import { expect, it } from 'bun:test';
import { createRequire } from 'node:module';
import { importOfficeFile } from '../src/core';
import { projectSpreadsheetSheetsFromFortuneOperations } from '../src/internal/features/work/editors/spreadsheet-operation-projection';
import { formatSpreadsheetNumberValue } from '../src/internal/features/work/editors/spreadsheet-number-format';
import { spreadsheetAgentSelection } from '../src/internal/features/work/work-spreadsheet-agent-context';
import { applySpreadsheetAgentProposalChanges } from '../src/internal/features/work/work-spreadsheet-agent-proposal-apply';
import { createWorkSpreadsheetBlob } from '../src/internal/features/work/work-spreadsheet-file-export';
import {
  freezeImportedSpreadsheetCell,
  registerImportedSpreadsheetMatrix,
  spreadsheetMatrixProfile,
} from '../src/internal/features/work/work-spreadsheet-matrix-profile';
import {
  defaultSheetProtectionAuthority,
  sheetHasProtectionState,
} from '../src/internal/features/work/work-spreadsheet-protection';
import type {
  WorkSpreadsheetContent,
  WorkSpreadsheetSheet,
} from '../src/internal/features/work/work-types';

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

const edit = {
  id: 'A1',
  label: 'A1',
  before: 'Title',
  after: 'Project title',
  reason: '',
};
function propose(config: WorkSpreadsheetSheet['config'], changes = [edit]) {
  const sheet = {
    id: 's',
    name: 'Sheet',
    config,
    data: [[{ v: 'Title' }, { v: 'Other' }]],
  };
  sheet.data.length = 100;
  const source: WorkSpreadsheetContent = {
    type: 'spreadsheet',
    sheets: [sheet],
  };
  const outcome = applySpreadsheetAgentProposalChanges(source, 's', changes);
  expect(sheet.data[0][0].v).toBe('Title');
  return { source, ...outcome };
}

it('refuses protected, merged and read-only targets', () => {
  for (const config of [
    { authority: defaultSheetProtectionAuthority(true) },
    { merge: { '0_0': { r: 0, c: 0, rs: 1, cs: 2 } } },
    { rowReadOnly: { 0: true } },
    { colReadOnly: { 0: true } },
  ]) {
    const { source, content, result } = propose(config);
    expect(content).toBe(source);
    expect(result.appliedTargetIds).toEqual([]);
    expect(result.conflicts).toHaveLength(1);
  }
});

it('applies no part of a batch containing a stale target', () => {
  const { source, content, result } = propose({}, [
    edit,
    { ...edit, id: 'B1' },
  ]);
  expect(content).toBe(source);
  expect(result.appliedTargetIds).toEqual([]);
  expect(result.conflicts[0]?.targetId).toBe('B1');
});

it('edits one ordinary cell without touching its neighbour', () => {
  const { content, result } = propose({});
  expect(result.appliedTargetIds).toEqual(['A1']);
  expect(content.sheets[0].data?.[0].map((cell) => cell?.v)).toEqual([
    'Project title',
    'Other',
  ]);
});

it('preserves sparse rows for the workbook exporter', () => {
  const { content } = propose({});
  expect(sheetHasProtectionState(content.sheets[0])).toBe(false);
  expect(99 in content.sheets[0].data!).toBe(false);
});

it('never redirects an expired or oversized selection to other cells', async () => {
  const { spreadsheetAgentSelection } = await import('../src/internal/features/work/work-spreadsheet-agent-context');
  const { source } = propose({});
  const area = { row: [0, 0], column: [0, 1] };
  expect(spreadsheetAgentSelection(source, 'deleted', area)).toBeNull();
  expect(spreadsheetAgentSelection(source, 's', area, 1)?.proposalTargets).toEqual([]);
  expect(spreadsheetAgentSelection(source, 's', area)?.proposalTargets.map(t => t.id)).toEqual(['A1', 'B1']);
});

it('honors cell locks only on protected sheets and refuses mixed batches', () => {
  const source: WorkSpreadsheetContent = {
    type: 'spreadsheet',
    sheets: [{
      id: 's', name: 'Sheet',
      config: { authority: defaultSheetProtectionAuthority(false) },
      data: [[{ v: 'Title', lo: 0 }, { v: 'Other', lo: 1 }]],
    }],
  };
  const changes = [edit, { ...edit, id: 'B1', before: 'Other', after: 'Status' }];
  const apply = () => applySpreadsheetAgentProposalChanges(source, 's', changes);
  expect(apply().result.appliedTargetIds).toEqual(['A1', 'B1']);
  source.sheets[0].config = { authority: defaultSheetProtectionAuthority(true) };
  const rejected = apply();
  expect(rejected.content).toBe(source);
  expect(rejected.result.appliedTargetIds).toEqual([]);
  expect(rejected.result.conflicts.map(c => c.targetId)).toEqual(['B1']);
});

it('does not overwrite an individual cell inside an array formula', () => {
  const { source } = propose({});
  source.sheets[0].formulaMetadata = {
    ranges: [{ type: 'dynamic-array', anchor: 'A1', reference: 'A1:B1' }],
  };
  const result = applySpreadsheetAgentProposalChanges(source, 's', [
    { ...edit, id: 'B1', before: 'Other' },
  ]);
  expect(result.content).toBe(source);
  expect(result.result.conflicts[0]?.reason).toBe('not-editable');
});

it('includes whitespace in the source value used to detect stale suggestions', () => {
  const { source } = propose({});
  source.sheets[0].data![0][0] = { v: 'Title ' };
  const result = applySpreadsheetAgentProposalChanges(source, 's', [edit]);
  expect(result.content).toBe(source);
  expect(result.result.appliedTargetIds).toEqual([]);
});

it('reconciles rich-text cells and clears stale inlineStr or error types across xlsx roundtrip', async () => {
  const source: WorkSpreadsheetContent = {
    type: 'spreadsheet',
    sheets: [
      {
        id: 's',
        name: 'Sheet1',
        data: [
          [
            {
              v: 'Important: old value',
              ct: {
                fa: 'General',
                t: 'inlineStr',
                s: [
                  { v: 'Important: ', bl: 1, fc: '#C00000' },
                  { v: 'old value' },
                ],
              },
            },
            { v: 7, m: '#DIV/0!', ct: { fa: 'General', t: 'e' } },
            {
              ct: {
                fa: 'General',
                t: 'inlineStr',
                s: [{ v: 'Runs only', bl: 1 }],
              },
            },
            { v: '00123', m: '00123', ct: { fa: '@', t: 's' } },
            { v: 100, m: '$100.00', ct: { fa: '$#,##0.00', t: 'n' } },
          ],
        ],
      },
    ],
  };

  const selection = spreadsheetAgentSelection(source, 's', {
    row: [0, 0],
    column: [0, 4],
  });
  expect(selection?.proposalTargets.map((target) => target.before)).toEqual([
    'Important: old value',
    '#DIV/0!',
    'Runs only',
    '00123',
    '100',
  ]);

  const applied = applySpreadsheetAgentProposalChanges(source, 's', [
    {
      id: 'A1',
      label: 'Sheet1!A1',
      before: 'Important: old value',
      after: 'Important: new value',
      reason: 'update text',
    },
    {
      id: 'B1',
      label: 'Sheet1!B1',
      before: '#DIV/0!',
      after: '0',
      reason: 'fix error',
    },
    {
      id: 'C1',
      label: 'Sheet1!C1',
      before: 'Runs only',
      after: '',
      reason: 'clear cell',
    },
    {
      id: 'D1',
      label: 'Sheet1!D1',
      before: '00123',
      after: '00456',
      reason: 'keep text id',
    },
    {
      id: 'E1',
      label: 'Sheet1!E1',
      before: '100',
      after: '250',
      reason: 'update amount',
    },
  ]);

  expect(applied.result.appliedTargetIds).toEqual(['A1', 'B1', 'C1', 'D1', 'E1']);
  expect(applied.content.sheets[0].data?.[0]?.[3]?.v).toBe('00456');
  expect(applied.content.sheets[0].data?.[0]?.[4]?.ct).toEqual({
    fa: '$#,##0.00',
    t: 'n',
  });

  await withXmlDom(async () => {
    const blob = await createWorkSpreadsheetBlob({
      id: 'xlsx-rich-err',
      kind: 'spreadsheet',
      name: 'rich-err.xlsx',
      revision: 1,
      content: applied.content,
    });
    const reimported = await importOfficeFile(new File([blob], 'rich-err.xlsx'));
    expect(reimported.content.type).toBe('spreadsheet');
    if (reimported.content.type !== 'spreadsheet') return;
    const row = reimported.content.sheets[0].data?.[0];
    expect(row?.[0]?.v).toBe('Important: new value');
    expect(row?.[0]?.ct?.t).toBe('inlineStr');
    expect(row?.[0]?.ct?.s).toEqual([
      { v: 'Important: ', bl: 1, fc: '#c00000' },
      { v: 'new value' },
    ]);
    expect(row?.[1]?.v).toBe(0);
    expect(row?.[1]?.ct?.t).not.toBe('e');
    expect(row?.[2]).toBeUndefined();
    expect(row?.[3]?.v).toBe('00456');
    expect(row?.[4]?.v).toBe(250);
  });

  // Also verify replacing a rich-text cell with a number or formula strips inlineStr
  const toNumber = applySpreadsheetAgentProposalChanges(source, 's', [
    {
      id: 'A1',
      label: 'Sheet1!A1',
      before: 'Important: old value',
      after: '42',
      reason: 'numeric',
    },
    {
      id: 'C1',
      label: 'Sheet1!C1',
      before: 'Runs only',
      after: '=A1+8',
      reason: 'formula',
    },
  ]);
  expect(toNumber.content.sheets[0].data?.[0]?.[0]).toMatchObject({
    v: 42,
    ct: { fa: 'General', t: 'n' },
  });
  expect(toNumber.content.sheets[0].data?.[0]?.[0]?.ct?.s).toBeUndefined();
  expect(toNumber.content.sheets[0].data?.[0]?.[2]?.f).toBe('=A1+8');
  expect(toNumber.content.sheets[0].data?.[0]?.[2]?.ct).toBeUndefined();
});

it('preserves fortuneReady matrix profile and incremental projection after AI proposal apply', () => {
  const data = [
    [
      freezeImportedSpreadsheetCell({ v: 'Title', m: 'Title' }),
      freezeImportedSpreadsheetCell({ v: 10, m: '10', ct: { fa: 'General', t: 'n' } }),
    ],
    [
      freezeImportedSpreadsheetCell({ v: 'Row 2', m: 'Row 2' }),
      freezeImportedSpreadsheetCell({ v: 20, m: '20', ct: { fa: 'General', t: 'n' } }),
    ],
  ];
  registerImportedSpreadsheetMatrix(data, {
    columnCount: 2,
    formulaCells: [],
    fortuneReady: true,
    populatedCellCount: 4,
    protectionCellKey: '',
    rowCount: 2,
    shownCommentCells: [],
  });
  const baseProfile = spreadsheetMatrixProfile(data);
  expect(baseProfile?.fortuneReady).toBe(true);

  const content: WorkSpreadsheetContent = {
    type: 'spreadsheet',
    sheets: [{ id: 's1', name: 'Sheet1', status: 1, row: 2, column: 2, data }],
  };

  const applied = applySpreadsheetAgentProposalChanges(content, 's1', [
    { id: 'A1', label: 'Sheet1!A1', before: 'Title', after: 'Updated', reason: 'text' },
    { id: 'C1', label: 'Sheet1!C1', before: '', after: '=B1+B2', reason: 'formula' },
  ]);
  expect(applied.result.appliedTargetIds).toEqual(['A1', 'C1']);

  const nextData = applied.content.sheets[0].data!;
  const nextProfile = spreadsheetMatrixProfile(nextData);
  expect(nextProfile?.fortuneReady).toBe(true);
  expect(nextProfile?.columnCount).toBe(3);
  expect(nextProfile?.populatedCellCount).toBe(5);
  expect(nextProfile?.formulaCells).toEqual([{ row: 0, column: 2 }]);
  expect(nextProfile?.historyRoot).toBe(baseProfile?.historyRoot);
  expect(nextProfile?.historyState).not.toBe(baseProfile?.historyState);
  // Unedited row 1 is shared by reference with zero copy; edited row 0 is frozen.
  expect(nextData[1]).toBe(data[1]);
  expect(Object.isFrozen(nextData[0])).toBe(true);
  expect(Object.isFrozen(nextData[0]?.[0])).toBe(true);

  // Subsequent Fortune single-cell edit stays on the O(1) incremental path!
  const mutatedRow = nextData[1]!.slice();
  mutatedRow[0] = { v: 'Human', m: 'Human' };
  const mutatedData = nextData.slice();
  mutatedData[1] = mutatedRow;
  const incremental = projectSpreadsheetSheetsFromFortuneOperations(
    [{ ...applied.content.sheets[0], data: mutatedData }],
    applied.content.sheets,
    [{ op: 'replace', id: 's1', path: ['data', 1, 0], value: mutatedRow[0] }],
  );
  expect(incremental).not.toBeNull();
  expect(incremental?.affectedCellCount).toBe(1);
  expect(spreadsheetMatrixProfile(incremental?.sheets[0].data)?.fortuneReady).toBe(true);
});

it('recomputes live display strings for currency, percent, and date cells after AI edits', () => {
  const source: WorkSpreadsheetContent = {
    type: 'spreadsheet',
    sheets: [
      {
        id: 's1',
        name: 'Finance',
        status: 1,
        data: [
          [
            { v: 100, m: '$100.00', ct: { fa: '$#,##0.00', t: 'n' } },
            { v: 0.25, m: '25.0%', ct: { fa: '0.0%', t: 'n' } },
            { v: 46376, m: '2026-12-20', ct: { fa: 'yyyy-mm-dd', t: 'd' } },
          ],
        ],
      },
    ],
  };

  const applied = applySpreadsheetAgentProposalChanges(
    source,
    's1',
    [
      { id: 'A1', label: 'Finance!A1', before: '100', after: '250.5', reason: 'currency' },
      { id: 'B1', label: 'Finance!B1', before: '0.25', after: '0.75', reason: 'percent' },
      { id: 'C1', label: 'Finance!C1', before: '46376', after: '46377', reason: 'next day' },
    ],
    { formatNumber: formatSpreadsheetNumberValue },
  );

  expect(applied.result.appliedTargetIds).toEqual(['A1', 'B1', 'C1']);
  const row = applied.content.sheets[0].data?.[0];
  expect(row?.[0]).toMatchObject({ v: 250.5, m: '$250.50', ct: { fa: '$#,##0.00', t: 'n' } });
  expect(row?.[1]).toMatchObject({ v: 0.75, m: '75.0%', ct: { fa: '0.0%', t: 'n' } });
  expect(row?.[2]).toMatchObject({ v: 46377, m: '2026-12-21', ct: { fa: 'yyyy-mm-dd', t: 'd' } });
});

it('allows non-overlapping concurrent edits, refreshes single-cell conflicts, and preserves cross-sheet formulas', async () => {
  const base: WorkSpreadsheetContent = {
    type: 'spreadsheet',
    sheets: [
      {
        id: 's1',
        name: 'Sheet1',
        status: 1,
        data: [
          [{ v: 'Title', m: 'Title' }, { v: 10, m: '10' }],
          [{ v: 'Note', m: 'Note' }, { v: 5, m: '5' }],
        ],
      },
      {
        id: 's2',
        name: 'Summary',
        status: 0,
        data: [[{ f: '=Sheet1!B1*2', v: 20, m: '20' }]],
      },
    ],
  };

  // Non-overlapping human edit in B2 while AI proposal targets A1.
  const afterHumanB2: WorkSpreadsheetContent = {
    ...base,
    sheets: base.sheets.map((sheet) =>
      sheet.id === 's1'
        ? {
            ...sheet,
            data: [
              sheet.data![0],
              [{ v: 'Note', m: 'Note' }, { v: 8, m: '8' }],
            ],
          }
        : sheet,
    ),
  };
  const applied = applySpreadsheetAgentProposalChanges(afterHumanB2, 's1', [
    { id: 'A1', label: 'Sheet1!A1', before: 'Title', after: 'Reviewed', reason: '' },
  ]);
  expect(applied.result.appliedTargetIds).toEqual(['A1']);
  expect(applied.content.sheets[0].data?.[0]?.[0]?.v).toBe('Reviewed');
  expect(applied.content.sheets[0].data?.[1]?.[1]?.v).toBe(8);
  expect(applied.content.sheets[1].data?.[0]?.[0]?.f).toBe('=Sheet1!B1*2');

  // Overlapping human edit in A1 refuses stale proposal, then refreshed selection succeeds.
  const stale = applySpreadsheetAgentProposalChanges(applied.content, 's1', [
    { id: 'A1', label: 'Sheet1!A1', before: 'Title', after: 'Stale', reason: '' },
  ]);
  expect(stale.result.appliedTargetIds).toEqual([]);
  expect(stale.result.conflicts[0]?.targetId).toBe('A1');

  const refreshed = spreadsheetAgentSelection(applied.content, 's1', {
    row: [0, 0],
    column: [0, 0],
  });
  expect(refreshed?.proposalTargets).toEqual([
    { id: 'A1', label: 'Sheet1!A1', before: 'Reviewed' },
  ]);
  const recovered = applySpreadsheetAgentProposalChanges(applied.content, 's1', [
    { id: 'A1', label: 'Sheet1!A1', before: refreshed!.proposalTargets[0]!.before, after: 'Recovered', reason: '' },
  ]);
  expect(recovered.result.appliedTargetIds).toEqual(['A1']);
  expect(recovered.content.sheets[0].data?.[0]?.[0]?.v).toBe('Recovered');

  await withXmlDom(async () => {
    const blob = await createWorkSpreadsheetBlob({
      id: 'xlsx-cross-sheet',
      kind: 'spreadsheet',
      name: 'cross-sheet.xlsx',
      revision: 1,
      content: recovered.content,
    });
    const reimported = await importOfficeFile(new File([blob], 'cross-sheet.xlsx'));
    expect(reimported.content.type).toBe('spreadsheet');
    if (reimported.content.type !== 'spreadsheet') return;
    expect(reimported.content.sheets[0]?.data?.[0]?.[0]?.v).toBe('Recovered');
    expect(reimported.content.sheets[0]?.data?.[1]?.[1]?.v).toBe(8);
    expect(reimported.content.sheets[1]?.data?.[0]?.[0]?.f).toBe('=Sheet1!B1*2');
  });
});
