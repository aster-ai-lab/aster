import { describe, expect, test } from 'bun:test';
import {
  captureContextMenuScrollOffsets,
  shouldCloseContextMenuOnScroll,
} from '../src/internal/features/workspace/components/workspace-context-menu';

describe('workspace context menu scroll guard', () => {
  test('ignores trailing trusted scroll events when scroll offsets have not changed', () => {
    const scroller = {
      scrollLeft: 0,
      scrollTop: 18847,
      parentElement: null,
    } as unknown as Element;
    const paragraph = {
      scrollLeft: 0,
      scrollTop: 0,
      parentElement: scroller,
    } as unknown as Element;
    const doc = {
      scrollingElement: { scrollLeft: 0, scrollTop: 0 },
    } as unknown as Document;
    const win = { scrollX: 0, scrollY: 0 } as unknown as Window;

    const offsets = captureContextMenuScrollOffsets(doc, win, [paragraph]);

    // Trailing frame-queued scroll event with identical offset must not close the menu.
    expect(
      shouldCloseContextMenuOnScroll(
        { target: scroller, isTrusted: true },
        doc,
        win,
        offsets,
      ),
    ).toBe(false);

    // Any real scroll displacement closes the menu immediately.
    (scroller as { scrollTop: number }).scrollTop = 18860;
    expect(
      shouldCloseContextMenuOnScroll(
        { target: scroller, isTrusted: true },
        doc,
        win,
        offsets,
      ),
    ).toBe(true);
  });

  test('closes on window scroll change, unrelated scroller, or synthetic scroll event', () => {
    const scroller = {
      scrollLeft: 12,
      scrollTop: 340,
      parentElement: null,
    } as unknown as Element;
    const unrelated = {
      scrollLeft: 0,
      scrollTop: 100,
      parentElement: null,
    } as unknown as Element;
    const doc = {
      scrollingElement: { scrollLeft: 0, scrollTop: 50 },
    } as unknown as Document;
    const win = { scrollX: 0, scrollY: 50 } as unknown as Window;

    const offsets = captureContextMenuScrollOffsets(doc, win, [scroller]);

    expect(
      shouldCloseContextMenuOnScroll(
        { target: doc, isTrusted: true },
        doc,
        win,
        offsets,
      ),
    ).toBe(false);

    (win as { scrollY: number }).scrollY = 64;
    expect(
      shouldCloseContextMenuOnScroll(
        { target: doc, isTrusted: true },
        doc,
        win,
        offsets,
      ),
    ).toBe(true);

    expect(
      shouldCloseContextMenuOnScroll(
        { target: unrelated, isTrusted: true },
        doc,
        win,
        offsets,
      ),
    ).toBe(true);

    expect(
      shouldCloseContextMenuOnScroll(
        { target: scroller, isTrusted: false },
        doc,
        win,
        offsets,
      ),
    ).toBe(true);
  });
});
