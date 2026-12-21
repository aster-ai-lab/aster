import { expect, it } from 'bun:test';
import {
  structuredCopy,
  updateSlide,
} from '../src/internal/features/work/editors/presentation-editor-operations';
import type { WorkPresentationContent } from '../src/internal/features/work/work-types';

it('isolates cloned slide containers while sharing immutable image payloads across history', () => {
  const imageA = 'data:image/png;base64,' + 'A'.repeat(500_000);
  const imageB = 'data:image/png;base64,' + 'B'.repeat(500_000);
  const initial: WorkPresentationContent = {
    type: 'presentation',
    slides: [
      {
        id: 's1',
        name: 'Slide 1',
        background: '#ffffff',
        elements: [
          {
            id: 't1',
            type: 'text',
            x: 5,
            y: 5,
            width: 80,
            height: 15,
            text: 'Initial',
            fontSize: 20,
            color: '#172033',
            fill: 'transparent',
            bold: false,
            align: 'left',
          },
          {
            id: 'i1',
            type: 'image',
            x: 5,
            y: 25,
            width: 40,
            height: 50,
            text: '',
            fontSize: 12,
            color: '#172033',
            fill: 'transparent',
            bold: false,
            align: 'center',
            image: {
              name: 'a.png',
              contentType: 'image/png',
              dataUrl: imageA,
            },
          },
          {
            id: 'i2',
            type: 'image',
            x: 50,
            y: 25,
            width: 40,
            height: 50,
            text: '',
            fontSize: 12,
            color: '#172033',
            fill: 'transparent',
            bold: false,
            align: 'center',
            image: {
              name: 'b.png',
              contentType: 'image/png',
              dataUrl: imageB,
            },
          },
        ],
      },
    ],
  };

  const copied = structuredCopy(initial.slides[0]);
  copied.elements[0].text = 'Mutated';
  expect(initial.slides[0].elements[0].text).toBe('Initial');
  expect(copied.elements[1]).not.toBe(initial.slides[0].elements[1]);
  expect(copied.elements[1].image).not.toBe(initial.slides[0].elements[1].image);

  Bun.gc(true);
  const heapBefore = process.memoryUsage().heapUsed;
  const snapshots: WorkPresentationContent[] = [];
  let current = initial;
  for (let index = 1; index <= 100; index += 1) {
    snapshots.push(current);
    updateSlide(
      current,
      's1',
      (slide) => {
        slide.elements[0].text = `Edit ${index}`;
        return slide;
      },
      (next) => {
        current = next;
      },
    );
  }
  Bun.gc(true);
  const heapDeltaMiB =
    (process.memoryUsage().heapUsed - heapBefore) / (1024 * 1024);

  expect(snapshots).toHaveLength(100);
  expect(snapshots[0].slides[0].elements[0].text).toBe('Initial');
  expect(snapshots[50].slides[0].elements[0].text).toBe('Edit 50');
  expect(current.slides[0].elements[0].text).toBe('Edit 100');
  expect(current.slides[0].elements[1].image?.dataUrl).toBe(imageA);
  // Previous structuredClone duplicated ~95 MiB across 100 edits; shared
  // immutable string refs stay well under 16 MiB even with GC noise.
  expect(heapDeltaMiB).toBeLessThan(16);
});
