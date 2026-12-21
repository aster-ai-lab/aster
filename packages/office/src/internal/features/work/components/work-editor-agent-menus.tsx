import type { OfficeMessageCatalog } from '../../../i18n/office-locale';
import {
  BarChart3,
  Copy,
  FileText,
  ListChecks,
  MessageSquareText,
  Sparkles,
  WandSparkles,
} from 'lucide-react';
import { showToast } from '../../../state/app-state';
import type { WorkspaceContextMenuItem } from '../../workspace/components/workspace-context-menu';
import {
  createWorkAgentProposalRequest,
  type WorkAgentProposalRequest,
  type WorkAgentProposalTarget,
} from '../work-agent-proposal';
import type { WorkEditorAgentRequest } from '../work-agent-request';
import type { WorkSpreadsheetAgentSelection } from '../work-spreadsheet-agent-context';

type WorkEditorAgentHandler = (
  request: WorkEditorAgentRequest,
) => void | Promise<void>;

export function spreadsheetAgentMenuItems(
  messages: OfficeMessageCatalog,
  selection: WorkSpreadsheetAgentSelection,
  onAgentRequest: WorkEditorAgentHandler,
  applyProposal?: WorkAgentProposalRequest['apply'],
): WorkspaceContextMenuItem[] {
  return [
    {
      id: 'propose',
      label: messages['agent.propose'],
      icon: <WandSparkles size={14} />,
      emphasis: applyProposal ? 'primary' : undefined,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.proposePrompt'],
          selection: selection.context,
          ...(applyProposal
            ? {
                proposal: createWorkAgentProposalRequest({
                  title: messages['agent.propose'],
                  description: `${selection.sheetName}!${selection.reference} · ${messages['agent.cellCount']}: ${selection.proposalTargets.length}`,
                  targets: selection.proposalTargets,
                  apply: applyProposal,
                }),
              }
            : {}),
        }),
    },
    {
      id: 'ask',
      label: messages['agent.ask'],
      icon: <MessageSquareText size={14} />,
      separatorBefore: true,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.askPrompt'],
          selection: selection.context,
        }),
    },
    {
      id: 'analyze',
      label: messages['agent.analyze'],
      icon: <ListChecks size={14} />,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.analyzePrompt'],
          selection: selection.context,
        }),
    },
    {
      id: 'formula',
      label: messages['agent.formula'],
      icon: <FileText size={14} />,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.formulaPrompt'],
          selection: selection.context,
        }),
    },
    {
      id: 'chart',
      label: messages['agent.chart'],
      icon: <BarChart3 size={14} />,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.chartPrompt'],
          selection: selection.context,
        }),
    },
  ];
}

export function presentationAgentMenuItems(
  messages: OfficeMessageCatalog,
  selection: string,
  target: 'slide' | 'element',
  onAgentRequest: WorkEditorAgentHandler,
  proposalOptions?: {
    rewriteTargets: readonly WorkAgentProposalTarget[];
    notesTarget: WorkAgentProposalTarget;
    apply: WorkAgentProposalRequest['apply'];
  },
): WorkspaceContextMenuItem[] {
  const canRewrite = Boolean(proposalOptions?.rewriteTargets.length);
  const canDraftNotes = Boolean(proposalOptions);
  return [
    {
      id: 'copy',
      label: target === 'element' ? messages['agent.copyElement'] : messages['agent.copySlide'],
      icon: <Copy size={14} />,
      onSelect: () => void copyEditorSelection(selection, messages),
    },
    {
      id: 'rewrite',
      label: messages['agent.rewrite'],
      icon: <Sparkles size={14} />,
      emphasis: canRewrite ? 'primary' : undefined,
      separatorBefore: true,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.rewritePrompt'],
          selection,
          ...(proposalOptions?.rewriteTargets.length
            ? {
                proposal: createWorkAgentProposalRequest({
                  title: messages['agent.rewrite'],
                  description: `${target === 'element' ? messages['agent.object'] : messages['agent.slide']} · ${proposalOptions.rewriteTargets.length}`,
                  targets: proposalOptions.rewriteTargets,
                  apply: proposalOptions.apply,
                }),
              }
            : {}),
        }),
    },
    {
      id: 'notes',
      label: messages['agent.notes'],
      icon: <FileText size={14} />,
      emphasis: canDraftNotes ? 'primary' : undefined,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.notesPrompt'],
          selection,
          ...(proposalOptions
            ? {
                proposal: createWorkAgentProposalRequest({
                  title: messages['agent.notes'],
                  description: proposalOptions.notesTarget.label,
                  readOnlyContext: selection,
                  targets: [proposalOptions.notesTarget],
                  apply: proposalOptions.apply,
                }),
              }
            : {}),
        }),
    },
    {
      id: 'ask',
      label: messages['agent.ask'],
      icon: <MessageSquareText size={14} />,
      separatorBefore: true,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.askPrompt'],
          selection,
        }),
    },
    {
      id: 'summarize',
      label: messages['agent.summary'],
      icon: <FileText size={14} />,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.summaryPrompt'],
          selection,
        }),
    },
    {
      id: 'design',
      label: messages['agent.design'],
      icon: <WandSparkles size={14} />,
      onSelect: () =>
        void onAgentRequest({
          instruction: messages['agent.designPrompt'],
          selection,
        }),
    },
  ];
}

async function copyEditorSelection(
  value: string,
  messages: OfficeMessageCatalog,
): Promise<void> {
  try {
    if (!navigator.clipboard?.writeText)
      throw new Error('Clipboard API is unavailable');
    await navigator.clipboard.writeText(value);
    showToast(messages['agent.copied'], 'success');
  } catch {
    showToast(messages['agent.copyFailed'], 'error');
  }
}
