import type { ReactNode } from 'react';
import type { WorkAgentProposalRequest } from './work-agent-proposal';

/** Provides a short live selection label and the same action as the editor menu. */
export interface WorkSelectionAction {
  label: string;
  format: 'word' | 'markdown' | 'excel' | 'pptx';
  run: (intent?: 'notes') => void;
}

export type WorkSelectionTools = (action: WorkSelectionAction) => ReactNode;

export type WorkSuggestionHighlightState = 'idle' | 'pending' | 'reviewing' | 'conflict';

export interface WorkAgentAnchorClipRect {
  left: number;
  top: number;
  right: number;
  bottom: number;
}

export interface WorkAgentAnchorRect {
  left: number;
  top: number;
  width: number;
  height: number;
  clipRect: WorkAgentAnchorClipRect;
  visible: boolean;
  locationHint?: string;
}

export interface WorkAgentCellPreview {
  id: string;
  before: string;
  after: string;
  selected: boolean;
}

export interface WorkAgentPresence {
  state: WorkSuggestionHighlightState;
  actorLabel: string;
  statusText?: string;
  previewText?: string;
  focusedTargetId?: string;
  showInlinePreview?: boolean;
  cellPreviews?: readonly WorkAgentCellPreview[];
}

export interface WorkEditorAgentRequest {
  instruction: string;
  selection?: string;
  /** Navigate locally to the reviewed range, without applying the proposal. */
  locateText?: () => boolean;
  /** Refresh a single-target proposal against the current live editor state. */
  refresh?: () => WorkAgentProposalRequest | undefined;
  /** Toggle a subtle pending highlight on the reviewed target while generating. */
  setSuggestionPending?: (pending: boolean) => void;
  /** Drive persistent non-intrusive target highlighting across pending/review/conflict states. */
  setSuggestionHighlight?: (state: WorkSuggestionHighlightState) => void;
  /** Drive in-canvas AI collaborator presence (cursor badge, inline diff, ghost preview). */
  setAgentPresence?: (presence: WorkAgentPresence | null) => void;
  /** Read the live viewport rect of the targeted selection/cell/element for anchored popovers. */
  getAnchorRect?: () => WorkAgentAnchorRect | null;
  /** Subscribe to layout/scroll/zoom/edit updates affecting the anchor rect. */
  subscribeAnchor?: (listener: () => void) => () => void;
  /** Restore keyboard focus to the originating editor surface when review closes. */
  restoreFocus?: () => void;
  proposal?: WorkAgentProposalRequest;
}
