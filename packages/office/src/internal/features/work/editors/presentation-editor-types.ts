import type { WorkOfficeCollaborationSession } from '../../../collaboration/office-collaboration';
import type { WorkEditorAgentRequest, WorkSelectionTools } from '../work-agent-request';
import type { WorkPresentationContent } from '../work-types';
import type { WorkOfficeFileAction } from './work-office-chrome';

export type PresentationDesignMode = 'slide' | 'layout' | 'master';

export interface PresentationEditorProps {
  textReviewRef?: import('./text-review').TextReviewRef;
  autoFocus?: boolean;
  collaboration?: WorkOfficeCollaborationSession;
  content: WorkPresentationContent;
  defaultRibbonCollapsed?: boolean;
  preview: boolean;
  previewMode?: 'inline' | 'slideshow';
  saveStatus?: string;
  fileActions?: readonly WorkOfficeFileAction[];
  kernelWasmUrl?: string;
  onChange: (content: WorkPresentationContent) => void;
  renderSelectionTools?: WorkSelectionTools;
  onAgentRequest?: (request: WorkEditorAgentRequest) => void | Promise<void>;
  onStartSlideshow?: () => void;
}

export interface PresentationAgentMenuState {
  x: number;
  y: number;
  selection: string;
  target: 'slide' | 'element';
  slideId: string;
  elementId: string | null;
}
