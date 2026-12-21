import { materializeWorkFileSource } from './work-file-data';
import {
  downloadBlob,
  fileNameWithoutExtension,
  safeFileName,
} from './work-file-download';
import {
  type WorkFileImportContext,
  WorkFileImportController,
  type WorkFileImportOptions,
} from './work-file-import';
import { workFileExtension, workKindForFile } from './work-file-kind';
import {
  assertOoxmlArchiveWithinLimits,
  isZipArchive,
} from './work-ooxml-archive-guard';
import type { WorkPresentationExportOptions } from './work-presentation-file-io';
import {
  forgetWorkSourceBlob,
  moveWorkSourceBlob,
  readWorkSourceBlob,
  rememberWorkSourceBlob,
} from './work-repository';
import type { WorkSpreadsheetExportFormat } from './work-spreadsheet-file-export';
import { createWorkArtifact } from './work-templates';
import { type WorkArtifact, workArtifactExtension } from './work-types';

export { WORK_IMPORT_ACCEPT } from './work-file-contract';

export type WorkArtifactExportOptions = WorkPresentationExportOptions & {
  /** Defaults to XLSX. CSV/TSV require one worksheet and export UTF-8 cell values. */
  spreadsheetFormat?: WorkSpreadsheetExportFormat;
};

export async function importWorkFile(
  file: File,
  options: WorkFileImportOptions = {},
): Promise<WorkArtifact> {
  const reservedArtifactId = normalizedReservedArtifactId(options.artifactId);
  const reservedSpreadsheetSheetIds = normalizedReservedSpreadsheetSheetIds(
    options.spreadsheetSheetIds,
  );
  const extension = workFileExtension(file.name);
  const kind = workKindForFile(file);
  if (!kind) {
    throw new Error(
      '目前可导入 DOCX、XLSX、XLS、ODS、CSV、TSV、PPTX、PDF、HTML、Markdown 和文本文件。',
    );
  }
  const controller = new WorkFileImportController(options, file.size);
  const source = await materializeWorkFileSource(file, controller);
  const sourceBytes = new Uint8Array(source.bytes);
  if (isZipArchive(sourceBytes)) assertOoxmlArchiveWithinLimits(sourceBytes);
  const context: WorkFileImportContext = {
    bytes: source.bytes,
    controller,
    preserveDelimitedText: options.preserveDelimitedText,
    ...(reservedSpreadsheetSheetIds
      ? { spreadsheetSheetIds: reservedSpreadsheetSheetIds }
      : {}),
  };
  controller.report('parsing', 0);
  let artifact: WorkArtifact;
  if (kind === 'markdown') {
    const { importWorkMarkdownFile } = await import('./work-markdown-file-io');
    artifact = await importWorkMarkdownFile(source.file, context);
  } else if (kind === 'document') {
    const { importWorkDocumentFile } = await import('./work-document-file-io');
    artifact = await importWorkDocumentFile(source.file, extension, context);
  } else if (kind === 'spreadsheet') {
    const { importWorkSpreadsheetFile } = await import(
      './work-spreadsheet-file-import'
    );
    artifact = await importWorkSpreadsheetFile(source.file, extension, context);
  } else if (kind === 'presentation') {
    const { importWorkPresentationFile } = await import(
      './work-presentation-file-io'
    );
    artifact = await importWorkPresentationFile(source.file, context);
  } else {
    artifact = await importPdf(source.file);
  }
  try {
    if (reservedArtifactId && reservedArtifactId !== artifact.id) {
      moveWorkSourceBlob(artifact.id, reservedArtifactId);
      artifact.id = reservedArtifactId;
    }
    controller.report('analyzing', 1);
    controller.report('finalizing', 0);
    controller.complete();
    return artifact;
  } catch (error) {
    forgetWorkSourceBlob(artifact.id);
    throw error;
  }
}

function normalizedReservedArtifactId(value: unknown): string | null {
  if (value === undefined) return null;
  if (typeof value !== 'string' || !value.trim() || value.length > 256) {
    throw new Error('A reserved artifact ID must be 1 to 256 characters.');
  }
  return value;
}

function normalizedReservedSpreadsheetSheetIds(
  value: unknown,
): readonly string[] | null {
  if (value === undefined) return null;
  if (!Array.isArray(value) || value.length > 16_384) {
    throw new Error(
      'Reserved spreadsheet sheet IDs must be an array with at most 16,384 entries.',
    );
  }
  const ids: string[] = [];
  for (const id of value) {
    if (typeof id !== 'string' || !id.trim() || id.length > 256) {
      throw new Error(
        'A reserved spreadsheet sheet ID must be 1 to 256 characters.',
      );
    }
    ids.push(id);
  }
  if (new Set(ids).size !== ids.length) {
    throw new Error('Reserved spreadsheet sheet IDs must be unique.');
  }
  return Object.freeze(ids);
}

export async function exportWorkArtifact(
  artifact: WorkArtifact,
  options?: WorkArtifactExportOptions,
): Promise<File> {
  const blob = await createWorkArtifactBlob(artifact, options);
  const extension =
    artifact.kind === 'spreadsheet'
      ? (options?.spreadsheetFormat ?? 'xlsx')
      : workArtifactExtension(artifact.kind);
  const name = `${safeFileName(artifact.title)}.${extension}`;
  const file = new File([blob], name, {
    type: blob.type,
    lastModified: Date.now(),
  });
  downloadBlob(file, name);
  return file;
}

export async function createWorkArtifactBlob(
  artifact: WorkArtifact,
  options?: WorkArtifactExportOptions,
): Promise<Blob> {
  if (artifact.kind === 'document') {
    const { createWorkDocumentBlob } = await import('./work-document-file-io');
    return createWorkDocumentBlob(artifact);
  }
  if (artifact.kind === 'markdown') {
    const { createWorkMarkdownBlob } = await import('./work-markdown-file-io');
    return createWorkMarkdownBlob(artifact);
  }
  if (artifact.kind === 'spreadsheet') {
    const { createWorkSpreadsheetBlob } = await import(
      './work-spreadsheet-file-export'
    );
    return createWorkSpreadsheetBlob(artifact, options?.spreadsheetFormat);
  }
  if (artifact.kind === 'presentation') {
    const { createWorkPresentationBlob } = await import(
      './work-presentation-file-io'
    );
    return createWorkPresentationBlob(artifact, options);
  }
  return readWorkSourceBlob(artifact);
}

async function importPdf(file: File): Promise<WorkArtifact> {
  const contentType = file.type || 'application/pdf';
  const source = new Blob([file], { type: contentType });
  const artifact = createWorkArtifact('blank-document');
  artifact.kind = 'pdf';
  artifact.title = fileNameWithoutExtension(file.name);
  artifact.content = { type: 'pdf' };
  artifact.source = {
    name: file.name,
    contentType,
    size: file.size,
    updatedAt: file.lastModified || Date.now(),
  };
  rememberWorkSourceBlob(artifact.id, source);
  return artifact;
}

export { workKindForFile } from './work-file-kind';
