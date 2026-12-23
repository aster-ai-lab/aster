import type { Ref } from 'react';
import type {
  WorkAgentProposalChange,
  WorkAgentProposalTarget,
  WorkTextReview,
} from '../work-agent-proposal';

export type TextReviewRef = Ref<() => WorkTextReview | undefined>;

// A cell reference or element ID is local to a sheet or slide.
export function reviewSections<T>(
  content: T,
  sections: readonly { key: string; targets: WorkAgentProposalTarget[] }[],
  update: (draft: T, key: string, changes: WorkAgentProposalChange[]) => T | undefined,
  commit: (draft: T) => void,
): WorkTextReview {
  const entries = sections.flatMap(({ key, targets }) =>
    targets.map((target) => ({ key, target })),
  );
  return {
    revision: content,
    targets: entries.map(({ target }, index) => ({ ...target, id: String(index) })),
    prepare(changes) {
      const groups = new Map<string, WorkAgentProposalChange[]>();
      for (const change of changes) {
        const entry = entries[Number(change.id)];
        if (!entry || entry.target.before !== change.before) return;
        const group = groups.get(entry.key) ?? [];
        group.push({ ...change, id: entry.target.id });
        groups.set(entry.key, group);
      }
      let draft = content;
      for (const [key, group] of groups) {
        const next = update(draft, key, group);
        if (!next) return;
        draft = next;
      }
      return () => commit(draft);
    },
  };
}
