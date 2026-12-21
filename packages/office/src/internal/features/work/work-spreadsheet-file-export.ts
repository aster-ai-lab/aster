import type { Cell, Sheet } from '@fortune-sheet/core';
import type { CellObject, WorkSheet } from 'xlsx';
import { createOfficeKernelClient } from '../../kernel/office-kernel-client';
import { cellWithCalculatedValue } from './editors/spreadsheet-calculation-model';
import { prepareSpreadsheetKernelWorkbook } from './editors/spreadsheet-calculation-projection';
import { sparseArrayEntries } from './spreadsheet-sparse';
import { exportXlsxCellComment } from './work-spreadsheet-comments';
import { effectiveSpreadsheetCalculationSettings } from './work-spreadsheet-formulas';
import { refreshSpreadsheetPivotTables } from './work-spreadsheet-pivots';
import type {
  WorkArtifact,
  WorkSpreadsheetContent,
  WorkSpreadsheetDateSystem,
} from './work-types';
import { exportXlsxDefinedNames } from './work-xlsx-defined-names';
import {
  createXlsxErrorCell,
  createXlsxFormulaCell,
  patchXlsxFormulaFeatures,
} from './work-xlsx-formulas';
import { patchXlsxWorksheetDrawings } from './work-xlsx-images';
import { patchXlsxSheetFeatures } from './work-xlsx-interop';
import { patchXlsxPivotTables } from './work-xlsx-pivots';
import { xlsxRichTextCellText } from './work-xlsx-rich-text';
import { patchXlsxSpreadsheetTables } from './work-xlsx-tables';
import { xlsxWorksheetCellEntries } from './work-xlsx-worksheet';

export type WorkSpreadsheetExportFormat = 'xlsx' | 'csv' | 'tsv';

export async function createWorkSpreadsheetBlob(
  artifact: WorkArtifact,
  format: WorkSpreadsheetExportFormat = 'xlsx',
): Promise<Blob> {
  if (artifact.content.type !== 'spreadsheet')
    throw new Error('当前文件不是表格。');
  const content = await calculatedExportSnapshot(
    refreshSpreadsheetPivotTables(artifact.content),
    artifact.revision,
  );
  const XLSX = await import('xlsx');
  if (format !== 'xlsx') {
    if (format !== 'csv' && format !== 'tsv')
      throw new Error('Unsupported spreadsheet export format.');
    const sheet = content.sheets[0];
    if (content.sheets.length !== 1 || !sheet)
      throw new Error('Delimited export requires a single worksheet.');
    const worksheet = createSparseXlsxWorksheet(
      sheet,
      XLSX,
      content.dateSystem,
    );
    const end = { r: 0, c: 0 };
    for (const { cell, row, column } of xlsxWorksheetCellEntries(worksheet)) {
      if (cell.f && (cell.v === undefined || cell.v === null))
        throw new Error('Delimited export requires calculated formula values.');
      if (!cell.f && (cell.v === undefined || cell.v === null || cell.v === ''))
        continue;
      end.r = Math.max(end.r, row);
      end.c = Math.max(end.c, column);
    }
    // Delimited text excludes cells used only for layout or formatting.
    worksheet['!ref'] = XLSX.utils.encode_range({ s: { r: 0, c: 0 }, e: end });
    return new Blob(
      [
        XLSX.utils.sheet_to_csv(worksheet, {
          FS: format === 'csv' ? ',' : '\t',
          RS: '\r\n',
          blankrows: true,
          forceQuotes: true,
        }),
      ],
      {
        type:
          format === 'csv'
            ? 'text/csv;charset=utf-8'
            : 'text/tab-separated-values;charset=utf-8',
      },
    );
  }
  const workbook = XLSX.utils.book_new();
  for (const sheet of content.sheets) {
    const worksheet = createSparseXlsxWorksheet(
      sheet,
      XLSX,
      content.dateSystem,
    );
    XLSX.utils.book_append_sheet(
      workbook,
      worksheet,
      sheet.name.slice(0, 31) || '工作表',
    );
  }
  workbook.Workbook = {
    ...workbook.Workbook,
    WBProps: {
      ...workbook.Workbook?.WBProps,
      date1904: content.dateSystem === '1904',
    },
    Sheets: content.sheets.map((sheet) => ({
      name: sheet.name.slice(0, 31) || '工作表',
      Hidden: sheet.hide ? 1 : 0,
    })),
    Names: exportXlsxDefinedNames(content),
  };
  const bytes = XLSX.write(workbook, {
    type: 'array',
    bookType: 'xlsx',
    compression: true,
  }) as ArrayBuffer;
  const withFeatures = await patchXlsxSheetFeatures(bytes, content);
  const withTables = await patchXlsxSpreadsheetTables(withFeatures, content);
  const withDrawings = await patchXlsxWorksheetDrawings(withTables, content);
  const withFormulas = await patchXlsxFormulaFeatures(withDrawings, content);
  const output = await patchXlsxPivotTables(withFormulas, content);
  return new Blob([output], {
    type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  });
}

// The canvas can already display new results while the immutable draft still
// holds imported caches. Recalculate this exact snapshot without editing history.
async function calculatedExportSnapshot(
  content: WorkSpreadsheetContent,
  revision: number,
): Promise<WorkSpreadsheetContent> {
  const settings = effectiveSpreadsheetCalculationSettings(content.calculation);
  if (settings.mode === 'manual' || settings.iterativeCalculation) return content;
  const { workbook } = prepareSpreadsheetKernelWorkbook(content);
  if (!workbook) return content;

  const client = createOfficeKernelClient(
    new URL(/* webpackIgnore: true */ './office-kernel.wasm', import.meta.url).href,
  );
  try {
    const result = await client.spreadsheetCalculation({
      revision,
      documentRevision: revision,
      dateSystem: content.dateSystem,
      sheets: workbook.sheets,
    });
    if (!result.cells.length) return content;
    const sheets = content.sheets.map((sheet) => ({ ...sheet }));
    const byId = new Map(sheets.map((sheet, index) => [sheet.id, index]));
    for (const { sheetId, row, column, value } of result.cells) {
      const index = byId.get(sheetId);
      if (index === undefined) continue;
      const original = content.sheets[index].data;
      const cell = original?.[row]?.[column];
      if (!original || !cell?.f) continue;
      const sheet = sheets[index];
      if (!sheet.data || sheet.data === original) sheet.data = original.slice();
      if (sheet.data[row] === original[row]) sheet.data[row] = original[row].slice();
      sheet.data[row][column] = cellWithCalculatedValue(cell, value);
    }
    return { ...content, sheets };
  } finally {
    client.dispose();
  }
}

type SparseXlsxWorksheet = WorkSheet & { '!asterSparse'?: true };

function createSparseXlsxWorksheet(
  sheet: WorkSpreadsheetContent['sheets'][number],
  XLSX: typeof import('xlsx'),
  dateSystem: WorkSpreadsheetDateSystem = '1900',
): SparseXlsxWorksheet {
  const data = sheet.data ?? [];
  const worksheet: SparseXlsxWorksheet = { '!asterSparse': true };
  // The editor pads the grid to 40 × 12 even for a one-cell workbook.
  const end = { r: 0, c: 0 };
  for (const [rowIndex, row] of sparseArrayEntries(data)) {
    for (const [columnIndex, cell] of sparseArrayEntries(row)) {
      if (!cell) continue;
      const address = XLSX.utils.encode_cell({ r: rowIndex, c: columnIndex });
      const style = xlsxCellStyle(cell);
      const comment = exportXlsxCellComment(cell.ps);
      const hyperlink = sheet.hyperlink?.[`${rowIndex}_${columnIndex}`];
      const target =
        xlsxCellObject(cell, rowIndex, columnIndex, sheet, dateSystem) ??
        (style || comment || hyperlink ? { t: 's', v: '' } : null);
      if (!target) continue;
      if (cell.ct?.fa) target.z = cell.ct.fa;
      if (style) target.s = style;
      if (comment) target.c = comment;
      if (hyperlink) target.l = { Target: xlsxHyperlinkTarget(hyperlink) };
      worksheet[address] = target;
      end.r = Math.max(end.r, rowIndex);
      end.c = Math.max(end.c, columnIndex);
    }
  }
  applySpreadsheetLayout(worksheet, sheet, end);
  worksheet['!ref'] = XLSX.utils.encode_range({ s: { r: 0, c: 0 }, e: end });
  return worksheet;
}

function xlsxCellObject(
  cell: Cell,
  row: number,
  column: number,
  sheet: WorkSpreadsheetContent['sheets'][number],
  dateSystem: WorkSpreadsheetDateSystem,
): CellObject | null {
  if (cell.f) {
    const formula = createXlsxFormulaCell(
      cell,
      row,
      column,
      sheet,
    ) as CellObject;
    if (formula.v instanceof Date && Number.isFinite(formula.v.getTime())) {
      return {
        ...formula,
        t: 'n',
        v: spreadsheetDateSerial(formula.v, dateSystem),
      };
    }
    if (formula.t === 'd' && typeof formula.v === 'number') {
      return { ...formula, t: 'n' };
    }
    if (!formula.t && formula.v !== undefined && formula.v !== null) {
      return {
        ...formula,
        t:
          typeof formula.v === 'number'
            ? 'n'
            : typeof formula.v === 'boolean'
              ? 'b'
              : 's',
      };
    }
    return formula;
  }
  if (cell.ct?.t === 'e') return createXlsxErrorCell(cell) as CellObject;
  const value: unknown = xlsxRichTextCellText(cell) ?? cell.v ?? cell.m;
  if (value === undefined || value === null) {
    return cell.ps ? { t: 's', v: '' } : null;
  }
  if (value instanceof Date && Number.isFinite(value.getTime())) {
    return { t: 'n', v: spreadsheetDateSerial(value, dateSystem) };
  }
  if (typeof value === 'boolean') return { t: 'b', v: value };
  if (typeof value === 'number') return { t: 'n', v: value };
  return { t: 's', v: String(value) };
}

function spreadsheetDateSerial(
  value: Date,
  dateSystem: WorkSpreadsheetDateSystem,
): number {
  const year = value.getFullYear();
  const month = value.getMonth();
  const day = value.getDate();
  const time =
    (value.getHours() * 3_600_000 +
      value.getMinutes() * 60_000 +
      value.getSeconds() * 1_000 +
      value.getMilliseconds()) /
    86_400_000;
  if (dateSystem === '1904') {
    return (
      (Date.UTC(year, month, day) - Date.UTC(1904, 0, 1)) / 86_400_000 + time
    );
  }
  const civilDay =
    (Date.UTC(year, month, day) - Date.UTC(1899, 11, 31)) / 86_400_000;
  return civilDay + (civilDay >= 60 ? 1 : 0) + time;
}

function applySpreadsheetLayout(
  worksheet: WorkSheet,
  sheet: Sheet,
  end: { r: number; c: number },
) {
  const merges = Object.values(sheet.config?.merge ?? {});
  if (merges.length) {
    for (const merge of merges) {
      end.r = Math.max(end.r, merge.r + merge.rs - 1);
      end.c = Math.max(end.c, merge.c + merge.cs - 1);
    }
    worksheet['!merges'] = merges.map((merge) => ({
      s: { r: merge.r, c: merge.c },
      e: { r: merge.r + merge.rs - 1, c: merge.c + merge.cs - 1 },
    }));
  }
  const columnIndexes = new Set([
    ...Object.keys(sheet.config?.columnlen ?? {}),
    ...Object.keys(sheet.config?.colhidden ?? {}),
  ]);
  if (columnIndexes.size) {
    worksheet['!cols'] = [];
    for (const value of columnIndexes) {
      const index = Number(value);
      end.c = Math.max(end.c, index);
      worksheet['!cols'][index] = {
        wpx: sheet.config?.columnlen?.[value],
        hidden: value in (sheet.config?.colhidden ?? {}),
      };
    }
  }
  const rowIndexes = new Set([
    ...Object.keys(sheet.config?.rowlen ?? {}),
    ...Object.keys(sheet.config?.rowhidden ?? {}),
  ]);
  if (rowIndexes.size) {
    worksheet['!rows'] = [];
    for (const value of rowIndexes) {
      const index = Number(value);
      end.r = Math.max(end.r, index);
      worksheet['!rows'][index] = {
        hpx: sheet.config?.rowlen?.[value],
        hidden: value in (sheet.config?.rowhidden ?? {}),
      };
    }
  }
  if (sheet.filter_select) {
    end.r = Math.max(end.r, sheet.filter_select.row[1]);
    end.c = Math.max(end.c, sheet.filter_select.column[1]);
    worksheet['!autofilter'] = {
      ref: encodeSpreadsheetRange(sheet.filter_select),
    };
  }
}

function xlsxHyperlinkTarget(
  link: NonNullable<Sheet['hyperlink']>[string],
): string {
  if (link.linkType === 'webpage') return link.linkAddress;
  if (link.linkType === 'sheet')
    return `#${quoteSheetName(link.linkAddress)}!A1`;
  return `#${link.linkAddress}`;
}

function quoteSheetName(value: string): string {
  return /^[A-Za-z_][A-Za-z0-9_.]*$/.test(value)
    ? value
    : `'${value.replaceAll("'", "''")}'`;
}

function encodeSpreadsheetRange(
  range: NonNullable<Sheet['filter_select']>,
): string {
  return `${encodeSpreadsheetCell(range.row[0], range.column[0])}:${encodeSpreadsheetCell(
    range.row[1],
    range.column[1],
  )}`;
}

function encodeSpreadsheetCell(row: number, column: number): string {
  let value = Math.max(0, column) + 1;
  let label = '';
  while (value > 0) {
    value -= 1;
    label = String.fromCharCode(65 + (value % 26)) + label;
    value = Math.floor(value / 26);
  }
  return `${label}${Math.max(0, row) + 1}`;
}

function xlsxCellStyle(cell: Cell): CellObject['s'] | undefined {
  const color = (value: string | undefined) =>
    value ? { rgb: `FF${value.replace('#', '').toUpperCase()}` } : undefined;
  if (
    !cell.bl &&
    !cell.it &&
    !cell.un &&
    !cell.ff &&
    !cell.fs &&
    !cell.fc &&
    !cell.bg &&
    cell.ht === undefined &&
    cell.vt === undefined &&
    !cell.tb
  ) {
    return undefined;
  }
  return {
    font: {
      bold: Boolean(cell.bl),
      italic: Boolean(cell.it),
      strike: Boolean(cell.cl),
      underline: Boolean(cell.un),
      name: cell.ff,
      sz: cell.fs,
      color: color(cell.fc),
    },
    fill: cell.bg
      ? { patternType: 'solid', fgColor: color(cell.bg) }
      : undefined,
    alignment: {
      horizontal: cell.ht === 0 ? 'center' : cell.ht === 2 ? 'right' : 'left',
      vertical: cell.vt === 0 ? 'center' : cell.vt === 1 ? 'top' : 'bottom',
      wrapText: cell.tb === '2',
    },
  };
}
