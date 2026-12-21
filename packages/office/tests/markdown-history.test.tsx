import { afterEach, describe, expect, test } from 'bun:test';
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { useMarkdownSourceHistory } from '../src/internal/features/work/editors/use-markdown-source-history';

let root: Root | undefined;

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  document.body.replaceChildren();
});

async function mountHistory(initialMarkdown: string, historyKey?: object) {
  let api!: ReturnType<typeof useMarkdownSourceHistory>;
  const host = document.createElement('div');
  document.body.append(host);
  root = createRoot(host);
  function Harness() {
    api = useMarkdownSourceHistory(initialMarkdown, historyKey);
    return null;
  }
  await act(async () => {
    root!.render(<Harness />);
  });
  return () => api;
}

describe('markdown source undo history', () => {
  test('preserves exact undo/redo fidelity, typing coalescing, and CJK/CRLF edits', async () => {
    const initial = '# 标题\r\n\r\n第一段 😀 hello world\r\n';
    const getApi = await mountHistory(initial);

    // Non-typing edit 1
    let current = '# 标题\r\n\r\n第一段 😀 Aster world\r\n';
    await act(async () => {
      getApi().record({
        markdown: current,
        selection: { start: 18, end: 18, direction: 'none' },
      });
    });
    expect(getApi().canUndo).toBe(true);

    // Coalesced typing sequence: insert "!", then "!", then delete "!"
    const t1 = '# 标题\r\n\r\n第一段 😀 Aster world!\r\n';
    const t2 = '# 标题\r\n\r\n第一段 😀 Aster world!!\r\n';
    const t3 = '# 标题\r\n\r\n第一段 😀 Aster world!\r\n';
    await act(async () => {
      getApi().record(
        { markdown: t1, selection: { start: 25, end: 25, direction: 'none' } },
        { typing: true, inputType: 'insertText' },
      );
      getApi().record(
        { markdown: t2, selection: { start: 26, end: 26, direction: 'none' } },
        { typing: true, inputType: 'insertText' },
      );
      getApi().record(
        { markdown: t3, selection: { start: 25, end: 25, direction: 'none' } },
        { typing: true, inputType: 'deleteContentBackward' },
      );
    });

    // One undo collapses the whole typing group back to `current`
    let undone: ReturnType<ReturnType<typeof useMarkdownSourceHistory>['undo']>;
    await act(async () => {
      undone = getApi().undo();
    });
    expect(undone!.markdown).toBe(current);
    expect(undone!.selection).toEqual({
      start: 18,
      end: 18,
      direction: 'none',
    });

    // Second undo returns to initial
    await act(async () => {
      undone = getApi().undo();
    });
    expect(undone!.markdown).toBe(initial);
    expect(getApi().canUndo).toBe(false);
    expect(getApi().canRedo).toBe(true);

    // Redo restores both steps in exact order
    let redone: ReturnType<ReturnType<typeof useMarkdownSourceHistory>['redo']>;
    await act(async () => {
      redone = getApi().redo();
    });
    expect(redone!.markdown).toBe(current);
    await act(async () => {
      redone = getApi().redo();
    });
    expect(redone!.markdown).toBe(t3);
    expect(getApi().canRedo).toBe(false);
  });

  test('bounds memory retention across 100 edits on a 1 MiB Markdown document', async () => {
    const line =
      'Aster Office human-AI co-writing paragraph with 中文内容 and stable text.\n';
    const base = line.repeat(14_500); // ~1.0 MiB
    const getApi = await mountHistory(base);

    const BunRuntime = (
      globalThis as { Bun?: { gc?: (sync: boolean) => void } }
    ).Bun;
    BunRuntime?.gc?.(true);
    const heapBefore = process.memoryUsage().heapUsed;

    const marker = 'stable text.';
    const idx = base.indexOf(marker, Math.floor(base.length / 2));
    const prefix = base.slice(0, idx);
    const suffix = base.slice(idx + marker.length);
    const expectedTail: string[] = [base];

    await act(async () => {
      for (let i = 1; i <= 100; i++) {
        const next = `${prefix}edit-${String(i).padStart(3, '0')}!${suffix}`;
        getApi().record({
          markdown: next,
          selection: { start: idx + 9, end: idx + 9, direction: 'none' },
        });
        if (i >= 95) expectedTail.push(next);
      }
    });

    BunRuntime?.gc?.(true);
    const heapAfter = process.memoryUsage().heapUsed;
    const retainedMiB = (heapAfter - heapBefore) / (1024 * 1024);

    // 100 small edits (~12 bytes each) on a 1 MiB document must NOT retain ~100 MiB of full copies.
    expect(retainedMiB).toBeLessThan(20);

    // Verify all 100 undo steps round-trip cleanly back to the exact original 1 MiB document.
    let last = '';
    let steps = 0;
    await act(async () => {
      while (getApi().canUndo) {
        const prev = getApi().undo();
        if (!prev) break;
        last = prev.markdown;
        steps += 1;
      }
    });
    expect(steps).toBe(100);
    expect(last).toBe(base);

    // Redo all 100 steps back to the final edit.
    let finalDoc = '';
    await act(async () => {
      while (getApi().canRedo) {
        const next = getApi().redo();
        if (!next) break;
        finalDoc = next.markdown;
      }
    });
    expect(finalDoc).toBe(expectedTail.at(-1)!);
  });

  test('enforces byte budget on repeated full-document replacements while keeping the latest step undoable', async () => {
    const mkDoc = (ch: string) => ch.repeat(1_000_000); // ~2 MiB UTF-16 each
    const getApi = await mountHistory(mkDoc('a'));

    const chars = 'bcdefghijklmnopqrstuvwxyz';
    await act(async () => {
      for (const ch of chars) {
        getApi().record({
          markdown: mkDoc(ch),
          selection: { start: 0, end: 0, direction: 'none' },
        });
      }
    });

    let undoCount = 0;
    let prevDoc = '';
    await act(async () => {
      while (getApi().canUndo) {
        const step = getApi().undo();
        if (!step) break;
        if (undoCount === 0) prevDoc = step.markdown;
        undoCount += 1;
      }
    });
    // 25 x 2 MiB = 50 MiB raw; a 16 MiB budget must evict older huge snapshots (< 12 retained)
    // while always keeping at least the most recent replacement undoable.
    expect(undoCount).toBeGreaterThanOrEqual(1);
    expect(undoCount).toBeLessThan(12);
    expect(prevDoc).toBe(mkDoc('y'));
  });
});
