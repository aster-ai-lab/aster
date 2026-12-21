import { expect, it } from 'bun:test';
import { agentMessages } from '../src/internal/i18n/agent-messages';
import { resolveOfficeMessages } from '../src/internal/i18n/office-locale';
import { createWorkArtifact } from '../src/internal/features/work/work-templates';
import {
  presentationAgentSelection,
  presentationAgentProposalTargets,
  presentationNotesProposalTarget,
} from '../src/internal/features/work/work-presentation-agent-context';
import { spreadsheetAgentSelection } from '../src/internal/features/work/work-spreadsheet-agent-context';

for (const [locale, notes, sheet] of [
  ['en-US', 'Speaker notes', 'Sheet'],
  ['zh-CN', '演讲者备注', '工作表'],
  ['zh-Hant', '演講者備忘稿', '工作表'],
  ['ja', '発表者ノート', 'シート'],
  ['ko', '발표자 노트', '시트'],
  ['es', 'Notas del orador', 'Hoja'],
  ['de', 'Vortragsnotizen', 'Arbeitsblatt'],
  ['fr', 'Notes du présentateur', 'Feuille'],
] as const) {
  it(`localizes selection and review without translating content or IDs in ${locale}`, () => {
    const messages = resolveOfficeMessages({ locale });
    const entries = agentMessages[locale];
    expect(Object.keys(entries).sort()).toEqual(Object.keys(agentMessages['en-US']).sort());
    expect(Object.values(entries).every(value => value.trim())).toBe(true);
    expect(messages).toMatchObject(entries);
    const { content } = createWorkArtifact('strategy-deck');
    if (content.type !== 'presentation') throw new Error('Expected presentation');
    const slide = { ...content.slides[0], name: 'Budget', notes: '保留文稿' };
    expect(presentationNotesProposalTarget(slide, messages)).toEqual({
      id: 'notes', label: `Budget · ${notes}`, before: '保留文稿',
    });
    const title = slide.elements.find(element => element.type === 'text');
    if (!title) throw new Error('Expected title');
    expect(presentationAgentSelection(slide, 0, 1, title, messages)).toContain(`${notes}: 保留文稿`);
    expect(presentationAgentProposalTargets(slide, title, messages)[0]).toMatchObject({
      id: `text:${title.id}`, label: messages['agent.text'],
    });
    const book = { type: 'spreadsheet' as const, sheets: [{ id: '1', name: 'Budget', data: [[{ v: 42 }]] }] };
    const selection = spreadsheetAgentSelection(
      book,
      '1', { row: [0, 1], column: [0, 0] }, 1, messages,
    );
    expect(selection?.context).toContain(`${sheet}: Budget`);
    expect(selection?.context).toContain(messages['agent.truncated'].replace('{count}', '1'));
    expect(selection?.proposalTargets).toEqual([]);
    const cell = spreadsheetAgentSelection(book, '1', { row: [0, 0], column: [0, 0] }, 1, messages);
    expect(cell?.proposalTargets[0]).toMatchObject({ id: 'A1', label: 'Budget!A1' });
  });
}
