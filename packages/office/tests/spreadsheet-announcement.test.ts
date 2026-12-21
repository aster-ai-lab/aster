import { expect, test } from 'bun:test';
import { spreadsheetActiveCellAnnouncement } from '../src/internal/features/work/editors/spreadsheet-active-cell-announcement';
import { resolveOfficeMessages } from '../src/internal/i18n/office-locale';

test('announces the current cell in the editor language without translating its value', () => {
  const zh = resolveOfficeMessages({ locale: 'zh-CN' });
  const en = resolveOfficeMessages({ locale: 'en-US' });
  const cell = { row: 0, column: 1 };
  const formula = { ...cell, formula: '=A1+1', displayValue: '2' };
  expect(spreadsheetActiveCellAnnouncement(cell, zh)).toBe('B1，空白');
  expect(spreadsheetActiveCellAnnouncement(formula, zh)).toBe('B1，公式 =A1+1');
  expect(spreadsheetActiveCellAnnouncement(cell, en)).toBe('B1, blank');
  expect(spreadsheetActiveCellAnnouncement(formula, en)).toBe('B1, formula =A1+1');
  expect(spreadsheetActiveCellAnnouncement({ ...cell, displayValue: '预算' }, en)).toBe('B1, 预算');
  expect(spreadsheetActiveCellAnnouncement({ ...cell, row: undefined }, zh)).toBe('');
});
