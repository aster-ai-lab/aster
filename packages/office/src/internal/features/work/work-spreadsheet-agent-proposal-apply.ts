import { canMutateSpreadsheetCellRange } from './editors/spreadsheet-cell-mutation-guard';
import { spreadsheetFormulaRangesForSelection } from './work-spreadsheet-formulas';
import type { Cell } from '@fortune-sheet/core';
import type {
  WorkAgentProposalApplyResult,
  WorkAgentProposalChange,
  WorkAgentProposalConflict,
} from './work-agent-proposal';
import { spreadsheetCellSourceText } from './work-spreadsheet-agent-context';
import {
  freezeImportedSpreadsheetCell,
  registerDerivedSpreadsheetMatrix,
  type SpreadsheetMatrixCellChange,
  spreadsheetMatrixProfile,
} from './work-spreadsheet-matrix-profile';
import type { WorkSpreadsheetContent } from './work-types';
import { reconcileSpreadsheetRichTextCellEdit } from './work-xlsx-rich-text-edit';
import { normalizeXlsxRichTextCell } from './work-xlsx-rich-text-model';

export interface WorkAgentProposalApplyOutcome<T> {
  content: T;
  result: WorkAgentProposalApplyResult;
}

export interface SpreadsheetAgentProposalApplyOptions {
  formatNumber?: (formatCode: string, value: number) => string | undefined;
}

export function applySpreadsheetAgentProposalChanges(
  content: WorkSpreadsheetContent,
  sheetId: string,
  changes: readonly WorkAgentProposalChange[],
  options?: SpreadsheetAgentProposalApplyOptions,
): WorkAgentProposalApplyOutcome<WorkSpreadsheetContent> {
  const sheetIndex = content.sheets.findIndex((sheet) => sheet.id === sheetId);
  if (sheetIndex < 0)
    return failedOutcome(content, changes, '目标工作表已不存在。');

  const sheet = content.sheets[sheetIndex];
  const sourceData = sheet.data;
  const sourceProfile = sourceData
    ? spreadsheetMatrixProfile(sourceData)
    : undefined;
  const preserveProfile = Boolean(sourceProfile?.fortuneReady);
  // Preserve sparse rows. Exporters skip holes but visit explicit undefined values.
  const data = sourceData?.slice() ?? [];
  if (preserveProfile && sourceProfile) {
    data.length = Math.max(data.length, sourceProfile.rowCount);
  }
  const clonedRows = new Set<number>();
  const profileChanges: SpreadsheetMatrixCellChange[] = [];
  const appliedTargetIds: string[] = [];
  const conflicts: WorkAgentProposalConflict[] = [];

  for (const change of changes) {
    const coordinate = parseCellReference(change.id);
    if (!coordinate) {
      conflicts.push(conflict(change, '建议中的单元格坐标无效。'));
      continue;
    }
    if (
      spreadsheetFormulaRangesForSelection(sheet, {
        startRow: coordinate.row,
        endRow: coordinate.row,
        startColumn: coordinate.column,
        endColumn: coordinate.column,
      }).length ||
      !canMutateSpreadsheetCellRange(sheet, {
        row: [coordinate.row, coordinate.row],
        column: [coordinate.column, coordinate.column],
      })
    ) {
      conflicts.push({
        ...conflict(change, '此单元格受保护或无法单独编辑。'),
        reason: 'not-editable',
      });
      continue;
    }
    const currentCell = data[coordinate.row]?.[coordinate.column] ?? null;
    if (spreadsheetCellSourceText(currentCell) !== change.before) {
      conflicts.push(conflict(change, '单元格内容在建议生成后已发生变化。'));
      continue;
    }
    if (!clonedRows.has(coordinate.row)) {
      const nextRow = data[coordinate.row]?.slice() ?? [];
      if (preserveProfile && sourceProfile) {
        nextRow.length = Math.max(
          nextRow.length,
          sourceProfile.columnCount,
          coordinate.column + 1,
        );
      }
      data[coordinate.row] = nextRow;
      clonedRows.add(coordinate.row);
    } else if (preserveProfile && sourceProfile) {
      const nextRow = data[coordinate.row]!;
      if (nextRow.length < coordinate.column + 1) {
        nextRow.length = coordinate.column + 1;
      }
    }
    const updatedCell = spreadsheetCellWithContent(
      currentCell,
      change.after,
      options?.formatNumber,
    );
    const nextCell = preserveProfile
      ? freezeImportedSpreadsheetCell(updatedCell)
      : updatedCell;
    data[coordinate.row]![coordinate.column] = nextCell;
    if (preserveProfile) {
      profileChanges.push({
        column: coordinate.column,
        current: nextCell,
        previous: currentCell,
        row: coordinate.row,
      });
    }
    appliedTargetIds.push(change.id);
  }

  if (conflicts.length || !appliedTargetIds.length)
    return { content, result: { appliedTargetIds: [], conflicts } };
  if (preserveProfile && sourceData) {
    registerDerivedSpreadsheetMatrix(data, sourceData, profileChanges);
  }
  const sheets = [...content.sheets];
  sheets[sheetIndex] = { ...sheet, data };
  return {
    content: { ...content, sheets },
    result: { appliedTargetIds, conflicts },
  };
}

function spreadsheetCellWithContent(
  cell: Cell | null,
  value: string,
  formatNumber?: (formatCode: string, value: number) => string | undefined,
): Cell {
  const next: Cell = cell ? { ...cell } : {};
  const previousFormat = cell?.ct;
  const previousFormatCode =
    typeof previousFormat?.fa === 'string' && previousFormat.fa
      ? previousFormat.fa
      : undefined;
  const keepGeneralFormat =
    previousFormatCode &&
    previousFormatCode !== 'General' &&
    previousFormat?.t !== 'inlineStr' &&
    previousFormat?.t !== 'e'
      ? previousFormatCode
      : undefined;

  if (value.startsWith('=')) {
    next.f = value;
    delete next.v;
    delete next.m;
    if (keepGeneralFormat) next.ct = { fa: keepGeneralFormat, t: 'g' };
    else delete next.ct;
    return next;
  }
  delete next.f;
  if (!value) {
    delete next.v;
    delete next.m;
    if (keepGeneralFormat) next.ct = { fa: keepGeneralFormat, t: 'g' };
    else delete next.ct;
    return next;
  }
  const scalar =
    previousFormatCode === '@' ? value : spreadsheetScalar(value);
  if (typeof scalar === 'string') {
    next.v = scalar;
    next.m = value;
    if (previousFormat) {
      next.ct = {
        fa: previousFormatCode === '@' ? '@' : 'General',
        t: 's',
      };
    }
    if (cell && normalizeXlsxRichTextCell(cell)) {
      return reconcileSpreadsheetRichTextCellEdit(cell, next);
    }
    return next;
  }
  if (typeof scalar === 'number') {
    const keepDateFormat =
      keepGeneralFormat && previousFormat?.t === 'd'
        ? keepGeneralFormat
        : undefined;
    const keepNumericFormat =
      keepDateFormat ??
      (keepGeneralFormat &&
      keepGeneralFormat !== '@' &&
      previousFormat?.t !== 's' &&
      previousFormat?.t !== 'b'
        ? keepGeneralFormat
        : undefined);
    next.v = scalar;
    const formatted = keepNumericFormat
      ? formatNumber?.(keepNumericFormat, scalar)
      : undefined;
    next.m = formatted || value;
    if (previousFormat) {
      next.ct = {
        fa: keepNumericFormat ?? 'General',
        t: keepDateFormat ? 'd' : 'n',
      };
    }
    return next;
  }
  next.v = scalar;
  next.m = scalar ? 'TRUE' : 'FALSE';
  if (previousFormat) next.ct = { fa: 'General', t: 'b' };
  return next;
}

function spreadsheetScalar(value: string): string | number | boolean {
  if (/^[+-]?(?:0|[1-9]\d*)(?:\.\d+)?(?:e[+-]?\d+)?$/i.test(value)) {
    const numeric = Number(value);
    if (Number.isFinite(numeric)) return numeric;
  }
  if (value.toLocaleUpperCase() === 'TRUE') return true;
  if (value.toLocaleUpperCase() === 'FALSE') return false;
  return value;
}

function parseCellReference(
  reference: string,
): { row: number; column: number } | null {
  const match = reference.match(/^([A-Z]+)([1-9]\d*)$/i);
  if (!match) return null;
  let column = 0;
  for (const character of match[1].toLocaleUpperCase()) {
    column = column * 26 + character.charCodeAt(0) - 64;
  }
  const row = Number(match[2]) - 1;
  if (!Number.isSafeInteger(row) || row < 0 || column < 1) return null;
  return { row, column: column - 1 };
}

function failedOutcome<T>(
  content: T,
  changes: readonly WorkAgentProposalChange[],
  message: string,
): WorkAgentProposalApplyOutcome<T> {
  return {
    content,
    result: {
      appliedTargetIds: [],
      conflicts: changes.map((change) => conflict(change, message)),
    },
  };
}

function conflict(
  change: WorkAgentProposalChange,
  message: string,
): WorkAgentProposalConflict {
  return {
    targetId: change.id,
    label: change.label,
    message,
  };
}
