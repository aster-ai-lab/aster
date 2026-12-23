import { reviewSections } from './text-review';
import { maximumProposalTargets } from '../work-agent-proposal';
import type { Editor } from '@tiptap/core';
import { Sparkles } from 'lucide-react';
import { useCallback, useEffect, useImperativeHandle, useMemo, useRef, useState } from 'react';
import type { WorkOfficeCollaborationSession } from '../../../collaboration/office-collaboration';
import type { WorkOfficeCollaborationFrameCaret } from '../../../collaboration/office-collaboration-frame-caret';
import type { WorkOfficeCollaborationParticipant } from '../../../collaboration/office-collaboration-presence';
import {
  createWorkOfficePresentationCollaborationBinding,
  readWorkOfficePresentationCollaboration,
  type WorkOfficePresentationCollaborationBinding,
} from '../../../collaboration/office-presentation-collaboration';
import { officeMessage } from '../../../i18n/office-locale';
import {
  WorkspaceContextMenu,
  type WorkspaceContextMenuEvent,
  workspaceContextMenuPosition,
} from '../../workspace/components/workspace-context-menu';
import { presentationAgentMenuItems } from '../components/work-editor-agent-menus';
import { createWorkAgentProposalRequest } from '../work-agent-proposal';
import type {
  WorkAgentAnchorRect,
  WorkAgentPresence,
  WorkSuggestionHighlightState,
} from '../work-agent-request';
import { applyPresentationAgentProposalChanges } from '../work-agent-proposal-apply';
import {
  presentationAgentProposalTargets,
  presentationAgentSelection,
  presentationElementText,
  presentationNotesProposalTarget,
} from '../work-presentation-agent-context';
import {
  canGroupPresentationElements,
  canUngroupPresentationElements,
  presentationSelectionUnits,
} from '../work-presentation-groups';
import {
  presentationSlideViewFromDesign,
  withPresentationDesignMetadata,
} from '../work-presentation-layouts';
import type {
  WorkPresentationContent,
  WorkSlide,
  WorkSlideElement,
} from '../work-types';
import { useOfficeCollaborationLocationNavigator } from './office-collaboration-presence-context';
import { useOfficePublishPresenceLocation } from './office-collaboration-presence-ui';
import { OfficeFileInput } from './office-controls';
import { useOfficeEditorInitialFocus } from './office-editor-focus-handoff';
import { useOfficeMessages } from './office-messages-context';
import { useOfficeTaskPaneEscape } from './office-task-pane';
import { createPresentationArrangementController } from './presentation-arrangement-controller';
import { PresentationChartPanel } from './presentation-chart-panel';
import { PresentationFrameCaretProvider } from './presentation-collaboration-presence';
import { createPresentationEditorExtensions } from './presentation-command-controller';
import type { PresentationEditorCommands } from './presentation-command-types';
import {
  PresentationCommentsPanel,
  presentationCommentCount,
} from './presentation-comments-panel';
import { presentationCoreContextMenuItems } from './presentation-context-menu';
import { PresentationDesignPanel } from './presentation-design-panel';
import {
  type PresentationObjectFocusState,
  type PresentationWorkspaceFocusState,
  presentationCommandsWithObjectFocus,
  presentationInitialEditingElementId,
  presentationWorkspaceFocusTarget,
  restorePresentationWorkspaceFocus,
} from './presentation-editor-focus';
import { updatePresentationElements } from './presentation-editor-operations';
import type {
  PresentationAgentMenuState,
  PresentationDesignMode,
  PresentationEditorProps,
} from './presentation-editor-types';
import { PresentationPlayer, PresentationPreview } from './presentation-player';
import { PresentationInlinePreview } from './presentation-inline-preview';
import {
  presentationElementSupportsTextFormatting,
  selectedPresentationElements,
} from './presentation-selection';
import { PresentationStatusBar } from './presentation-status-bar';
import {
  applyPresentationTextFormatting,
  presentationTextToolbarState,
} from './presentation-text-editor';
import { presentationElementToolbarState } from './presentation-text-formatting';
import { PresentationToolbar } from './presentation-toolbar';
import { PresentationWorkspace } from './presentation-workspace';
import { useOfficeEditorKeyboardShortcuts } from './use-office-editor-keyboard-shortcuts';
import { useOfficeEditorRuntime } from './use-office-editor-runtime';
import {
  stepOfficeZoom,
  useOfficeEditorWheelZoom,
} from './use-office-editor-wheel-zoom';
import { usePresentationAnimationCommands } from './use-presentation-animation-commands';
import { usePresentationClipboard } from './use-presentation-clipboard';
import { usePresentationDesignCommands } from './use-presentation-design-commands';
import { usePresentationElementCommands } from './use-presentation-element-commands';
import { usePresentationGeometry } from './use-presentation-geometry';
import { usePresentationHistory } from './use-presentation-history';
import { usePresentationReviewCommands } from './use-presentation-review-commands';
import { usePresentationSelection } from './use-presentation-selection';
import { usePresentationSlideCommands } from './use-presentation-slide-commands';
import {
  type PresentationTransformCommit,
  usePresentationTransform,
} from './use-presentation-transform';
import { WorkOfficePreviewBar } from './work-office-chrome';

export type { PresentationEditorProps } from './presentation-editor-types';

type PresentationTaskPane = 'comments' | 'design' | null;
type PresentationTextFormattingAttribute = 'bold' | 'italic' | 'underline';
const EMPTY_PRESENTATION_PRESENCE_ELEMENT_IDS: readonly string[] = [];

export function PresentationEditor(props: PresentationEditorProps) {
  if (props.collaboration) {
    return (
      <CollaborativePresentationEditor
        {...props}
        collaboration={props.collaboration}
      />
    );
  }
  return <PresentationEditorSurface {...props} />;
}

function CollaborativePresentationEditor(
  props: PresentationEditorProps & {
    collaboration: WorkOfficeCollaborationSession;
  },
) {
  const { collaboration } = props;
  const collaborationRef = useRef(collaboration);
  if (collaborationRef.current !== collaboration) {
    throw new Error(
      'PresentationEditor collaboration sessions cannot be replaced while mounted. Remount the editor for another shared presentation.',
    );
  }
  const [sharedContent, setSharedContent] = useState(() =>
    readWorkOfficePresentationCollaboration(collaboration),
  );
  const contentRef = useRef(sharedContent);
  const bindingRef = useRef<
    WorkOfficePresentationCollaborationBinding | undefined
  >(undefined);
  const [, refreshHistory] = useState(0);
  const [frameCaret, setFrameCaret] = useState<Extract<
    WorkOfficeCollaborationFrameCaret,
    { kind: 'presentation' }
  > | null>(null);
  const onChangeRef = useRef(props.onChange);
  onChangeRef.current = props.onChange;
  contentRef.current = sharedContent;

  useEffect(() => {
    const binding =
      createWorkOfficePresentationCollaborationBinding(collaboration);
    bindingRef.current = binding;
    const unsubscribeContent = binding.subscribe((change) => {
      const caret = change.caret?.kind === 'presentation' ? change.caret : null;
      setFrameCaret(caret?.indexUtf16 === undefined ? null : caret);
      contentRef.current = change.content;
      setSharedContent(change.content);
      onChangeRef.current(change.content);
    });
    const unsubscribeError = binding.subscribeError((error) => {
      queueMicrotask(() => {
        throw error;
      });
    });
    const unsubscribeHistory = binding.subscribeHistory(() =>
      refreshHistory((value) => value + 1),
    );
    const current = binding.content();
    contentRef.current = current;
    setSharedContent(current);
    return () => {
      unsubscribeContent();
      unsubscribeError();
      unsubscribeHistory();
      if (bindingRef.current === binding) bindingRef.current = undefined;
      binding.destroy();
    };
  }, [collaboration]);

  const commit = useCallback((next: WorkPresentationContent) => {
    const previous = contentRef.current;
    if (bindingRef.current?.replace(previous, next)) {
      contentRef.current = next;
    }
  }, []);
  const history = {
    canRedo: bindingRef.current?.canRedo() ?? false,
    canUndo: bindingRef.current?.canUndo() ?? false,
    redo: () => bindingRef.current?.redo() ?? false,
    undo: () => bindingRef.current?.undo() ?? false,
  };
  return (
    <PresentationFrameCaretProvider caret={frameCaret}>
      <PresentationEditorSurface
        {...props}
        content={sharedContent}
        collaborationHistory={history}
        onChange={commit}
        preview={props.preview || collaboration.mode !== 'edit'}
      />
    </PresentationFrameCaretProvider>
  );
}

interface PresentationEditorSurfaceProps extends PresentationEditorProps {
  collaborationHistory?: {
    canRedo: boolean;
    canUndo: boolean;
    redo: () => boolean;
    undo: () => boolean;
  };
}

function PresentationEditorSurface(props: PresentationEditorSurfaceProps) {
  const messages = useOfficeMessages();
  const { content, fileActions, preview } = props;
  if (preview) {
    if (props.previewMode === 'inline') {
      return <PresentationInlinePreview content={content} />;
    }
    return (
      <section className="work-presentation-editor preview">
        <WorkOfficePreviewBar
          ariaLabel={officeMessage(messages, 'presentation.editor.previewAria')}
          label={officeMessage(messages, 'presentation.editor.previewLabel')}
          detail={officeMessage(messages, 'presentation.editor.previewDetail', {
            count: String(content.slides.length),
          })}
          fileActions={fileActions}
          className="work-presentation-ribbon"
        />
        <PresentationPreview content={content} />
      </section>
    );
  }
  const initialSlide = content.slides[0];
  if (!initialSlide) return null;
  return <PresentationEditingSurface {...props} initialSlide={initialSlide} />;
}

function PresentationEditingSurface({
  initialSlide,
  autoFocus = true,
  collaborationHistory,
  content,
  defaultRibbonCollapsed = false,
  preview,
  saveStatus,
  fileActions,
  kernelWasmUrl,
  onChange,
  renderSelectionTools,
  onAgentRequest,
  textReviewRef,
  onStartSlideshow,
}: PresentationEditorSurfaceProps & { initialSlide: WorkSlide }) {
  const messages = useOfficeMessages();
  const resolvedSaveStatus =
    saveStatus ?? officeMessage(messages, 'presentation.editor.saved');
  const contentRef = useRef(content);
  const presentationCommandsRef = useRef<PresentationEditorCommands | null>(
    null,
  );
  const [selectedSlideId, setSelectedSlideId] = useState(
    content.slides[0]?.id ?? '',
  );
  const [activeTextEditor, setActiveTextEditor] = useState<{
    elementId: string;
    editor: Editor;
  } | null>(null);
  const [, setTextSelectionVersion] = useState(0);
  const [taskPane, setTaskPane] = useState<PresentationTaskPane>(null);
  const [dismissedChartPaneElementId, setDismissedChartPaneElementId] =
    useState<string | null>(null);
  const commentsOpen = taskPane === 'comments';
  const designOpen = taskPane === 'design';
  const [designMode, setDesignMode] = useState<PresentationDesignMode>('slide');
  const [activeCommentId, setActiveCommentId] = useState<string | null>(null);
  const [agentMenu, setAgentMenu] = useState<PresentationAgentMenuState | null>(
    null,
  );
  const [pendingSuggestion, setPendingSuggestion] = useState<{
    slideId: string;
    elementId?: string | null;
    notes?: boolean;
    tone?: 'pending' | 'reviewing' | 'conflict';
    presence?: WorkAgentPresence | null;
  } | null>(null);
  const agentAnchorListenersRef = useRef(new Set<() => void>());
  const [viewMode, setViewMode] = useState<'normal' | 'sorter'>('normal');
  const [notesVisible, setNotesVisible] = useState(true);
  const [slideshowStartIndex, setSlideshowStartIndex] = useState<number | null>(
    null,
  );
  const [zoom, setZoom] = useState(90);
  useEffect(() => {
    for (const listener of agentAnchorListenersRef.current) listener();
  }, [selectedSlideId, zoom, viewMode, notesVisible, designMode]);
  const slideshowReturnFocusRef = useRef<HTMLElement | null>(null);
  const commentsInvokerRef = useRef<HTMLElement | null>(null);
  const presentationRootRef = useRef<HTMLElement>(null);
  const canvasRef = useRef<HTMLElement>(null);
  const objectFocusStateRef = useRef<PresentationObjectFocusState>({
    editingElementId: null,
    selectedElementIds: [],
  });
  const workspaceFocusStateRef = useRef<PresentationWorkspaceFocusState>({
    editingElementId: null,
    selectedElementIds: [],
    selectedSlideId: selectedSlideId,
    viewMode: 'normal',
  });
  const restoreObjectFocus = useCallback(
    () =>
      restorePresentationWorkspaceFocus(
        presentationRootRef.current,
        () => workspaceFocusStateRef.current,
      ),
    [],
  );
  const imageInputRef = useRef<HTMLInputElement>(null);
  const geometry = usePresentationGeometry(kernelWasmUrl, !preview);
  const designContent = useMemo(
    () => withPresentationDesignMetadata(content),
    [content],
  );
  const selectedSlide =
    designContent.slides.find((slide) => slide.id === selectedSlideId) ??
    designContent.slides[0] ??
    initialSlide;
  const selectedLayout =
    designContent.layouts?.find(
      (layout) => layout.id === selectedSlide?.layoutId,
    ) ?? designContent.layouts?.[0];
  const selectedMaster =
    designContent.masters?.find(
      (master) => master.id === selectedLayout?.masterId,
    ) ?? designContent.masters?.[0];
  const activeElements =
    designMode === 'layout'
      ? (selectedLayout?.elements ?? [])
      : designMode === 'master'
        ? (selectedMaster?.elements ?? [])
        : (selectedSlide?.elements ?? []);
  const selection = usePresentationSelection(
    activeElements,
    autoFocus ? presentationInitialEditingElementId(activeElements) : null,
  );
  const presentationPresenceLocation = useMemo(
    () => ({
      kind: 'presentation' as const,
      slideId: selectedSlide.id,
      elementIds:
        designMode === 'slide'
          ? selection.selectedElementIds
          : EMPTY_PRESENTATION_PRESENCE_ELEMENT_IDS,
    }),
    [designMode, selectedSlide.id, selection.selectedElementIds],
  );
  useOfficePublishPresenceLocation(presentationPresenceLocation);
  const navigateToSlide = useCallback(
    (slideId: string, targets: readonly string[], kind: 'participant' | 'review' | 'notes') => {
      const slide = contentRef.current.slides.find(candidate => candidate.id === slideId);
      if (!slide) return false;
      const elementIds = targets.filter(id => slide.elements.some(element => element.id === id));
      if (kind === 'review' && elementIds.length !== targets.length) return false;
      if (kind === 'notes') setNotesVisible(true);
      setDesignMode('slide');
      setViewMode('normal');
      setSelectedSlideId(slide.id);
      selection.replace(elementIds);
      const focusTarget = () => {
        const root = presentationRootRef.current;
        if (!root) return;
        const selectedElementId = elementIds.at(-1);
        const target = kind === 'notes'
          ? root.querySelector<HTMLElement>('.work-slide-notes textarea')
          : selectedElementId
          ? Array.from(
              root.querySelectorAll<HTMLElement>('[data-slide-element-id]'),
            ).find(
              (candidate) =>
                candidate.dataset.slideElementId === selectedElementId,
            )
          : Array.from(
              root.querySelectorAll<HTMLElement>('[data-slide-thumbnail]'),
            ).find((candidate) => candidate.dataset.slideId === slide.id);
        target?.scrollIntoView({ block: 'nearest', inline: 'nearest' });
        target?.focus({ preventScroll: true });
      };
      focusTarget();
      requestAnimationFrame(focusTarget);
      return true;
    },
    [selection.replace],
  );
  const navigateToPresentationParticipant = useCallback(
    (participant: WorkOfficeCollaborationParticipant): boolean => {
      const location = participant.location;
      return location?.kind === 'presentation' &&
        navigateToSlide(location.slideId, location.elementIds, 'participant');
    },
    [navigateToSlide],
  );
  useOfficeCollaborationLocationNavigator(navigateToPresentationParticipant);
  const selectedElements = selectedPresentationElements(
    activeElements,
    selection.selectedElementIds,
  );
  const selectionUnits = presentationSelectionUnits(
    activeElements,
    selection.selectedElementIds,
  );
  const selectedElementId = selection.selectedElementIds.at(-1) ?? null;
  const selectedElement =
    activeElements.find((element) => element.id === selectedElementId) ?? null;
  const singleSelectedElement =
    selectedElements.length === 1 ? selectedElement : null;
  const selectedTextEditor =
    activeTextEditor?.elementId === selection.editingElementId &&
    !activeTextEditor.editor.isDestroyed
      ? activeTextEditor.editor
      : null;
  objectFocusStateRef.current = {
    editingElementId: selection.editingElementId,
    selectedElementIds: selection.selectedElementIds,
  };
  workspaceFocusStateRef.current = {
    ...objectFocusStateRef.current,
    selectedSlideId: selectedSlide.id,
    viewMode,
  };
  useOfficeEditorInitialFocus({
    enabled: autoFocus,
    getTarget: () => {
      const root = presentationRootRef.current;
      return root
        ? (presentationWorkspaceFocusTarget(
            root,
            workspaceFocusStateRef.current,
          ) ?? null)
        : null;
    },
    isTargetReady: (target) =>
      target.tabIndex >= 0 &&
      !target.hasAttribute('disabled') &&
      target.getAttribute('aria-disabled') !== 'true',
  });
  useEffect(() => {
    setDismissedChartPaneElementId(null);
  }, [selectedElementId]);
  const toolbarSelectedElement = selectedElement
    ? selectedTextEditor && !selectedTextEditor.state.selection.empty
      ? presentationTextToolbarState(selectedTextEditor, selectedElement)
      : presentationElementToolbarState(selectedElement)
    : null;
  const slideView = selectedSlide
    ? presentationSlideViewFromDesign(designContent, selectedSlide)
    : undefined;
  const activeBackground =
    designMode === 'layout'
      ? (selectedLayout?.background ?? selectedMaster?.background ?? '#ffffff')
      : designMode === 'master'
        ? (selectedMaster?.background ?? '#ffffff')
        : (slideView?.background ?? selectedSlide?.background ?? '#ffffff');
  const inheritedElements =
    designMode === 'slide'
      ? (slideView?.inheritedElements ?? [])
      : designMode === 'layout'
        ? (selectedMaster?.elements.filter((element) => !element.placeholder) ??
          [])
        : [];
  const placeholderGuides =
    designMode === 'slide'
      ? (slideView?.placeholderElements.filter(
          (definition) =>
            !activeElements.some(
              (element) =>
                element.placeholder?.key === definition.placeholder?.key,
            ),
        ) ?? [])
      : [];
  const canvasName =
    designMode === 'layout'
      ? officeMessage(messages, 'presentation.editor.layoutCanvas', {
          name:
            selectedLayout?.name ??
            officeMessage(messages, 'presentation.editor.layoutFallback'),
        })
      : designMode === 'master'
        ? officeMessage(messages, 'presentation.editor.masterCanvas', {
            name:
              selectedMaster?.name ??
              officeMessage(messages, 'presentation.editor.masterFallback'),
          })
        : officeMessage(messages, 'presentation.editor.slideCanvas', {
            name:
              selectedSlide?.name ??
              officeMessage(messages, 'presentation.editor.slideFallback'),
          });
  const activeTargetId =
    designMode === 'layout'
      ? selectedLayout?.id
      : designMode === 'master'
        ? selectedMaster?.id
        : selectedSlide?.id;
  const commitElementTransform = useCallback(
    (changes: readonly PresentationTransformCommit[]) => {
      if (!activeTargetId || !changes.length) return;
      const patches = new Map(
        changes.map((change) => [change.elementId, change.patch]),
      );
      updatePresentationElements(
        contentRef.current,
        designMode,
        activeTargetId,
        (elements) =>
          elements.map((element) => {
            const patch = patches.get(element.id);
            return patch ? { ...element, ...patch } : element;
          }),
        (next) => {
          presentationCommandsRef.current?.setPresentationContent(next);
        },
      );
    },
    [activeTargetId, designMode],
  );
  const transform = usePresentationTransform({
    canvasRef,
    elements: activeElements,
    geometry,
    onCommit: commitElementTransform,
    onSelect: (elementId) => selection.select(elementId),
    selectedElementIds: selection.selectedElementIds,
    snapTargets: [
      ...inheritedElements,
      ...placeholderGuides,
      ...activeElements,
    ],
  });
  const agentMenuSlide = agentMenu
    ? (content.slides.find((slide) => slide.id === agentMenu.slideId) ?? null)
    : null;
  const agentMenuElement =
    agentMenuSlide && agentMenu?.elementId
      ? (agentMenuSlide.elements.find(
          (element) => element.id === agentMenu.elementId,
        ) ?? null)
      : null;
  const aspectRatio = `${content.width ?? 13.333} / ${content.height ?? 7.5}`;
  contentRef.current = content;
  const openContextMenu = (
    event: WorkspaceContextMenuEvent,
    slide: WorkSlide,
    slideIndex: number,
    element?: WorkSlideElement | null,
  ) => {
    event.preventDefault();
    event.stopPropagation();
    const position = workspaceContextMenuPosition(event);
    setAgentMenu({
      x: position.x,
      y: position.y,
      selection: presentationAgentSelection(
        slide,
        slideIndex,
        content.slides.length,
        element,
        messages,
      ),
      target: element ? 'element' : 'slide',
      slideId: slide.id,
      elementId: element?.id ?? null,
    });
  };

  useEffect(() => {
    if (!content.slides.some((slide) => slide.id === selectedSlideId)) {
      setSelectedSlideId(content.slides[0]?.id ?? '');
      selection.clear();
    }
  }, [content.slides, selectedSlideId, selection.clear]);

  const controlledHistory = usePresentationHistory({
    content,
    onChange,
    selectedSlideId,
    onSelectSlide: (slideId) => {
      setSelectedSlideId(slideId);
      selection.clear();
    },
  });
  const history = collaborationHistory ?? controlledHistory;
  const presentationSlides = usePresentationSlideCommands({
    content,
    onChange,
    onClearSelection: selection.clear,
    onSelectSlide: setSelectedSlideId,
    selectedSlide,
  });
  const presentationAnimations = usePresentationAnimationCommands({
    content,
    onChange,
    selectedElementId:
      designMode === 'slide' && singleSelectedElement
        ? singleSelectedElement.id
        : undefined,
    selectedSlide,
  });

  const presentationElements = usePresentationElementCommands({
    activeElements,
    activeTargetId,
    content,
    contentRef,
    designMode,
    onChange,
    onEditElement: selection.edit,
    onSelectElements: selection.replace,
    selectedElementIds: selection.selectedElementIds,
    selectedElements,
    selectedSlide,
  });

  const clipboard = usePresentationClipboard({
    content,
    mode: designMode,
    targetId: activeTargetId,
    selectedSlide,
    selectedElements,
    onChange,
    onSelectSlide: setSelectedSlideId,
    onSelectElements: selection.replace,
  });
  const closeComments = useCallback(() => {
    setTaskPane((current) => (current === 'comments' ? null : current));
  }, []);
  const openComments = useCallback(
    (invoker?: HTMLElement | null) => {
      const activeElement =
        typeof document !== 'undefined' &&
        document.activeElement instanceof HTMLElement
          ? document.activeElement
          : null;
      const candidate = invoker ?? activeElement;
      const fallback =
        presentationRootRef.current?.querySelector<HTMLElement>(
          `.work-presentation-ribbon button[aria-label^="${officeMessage(messages, 'presentation.action.viewComments')}"]`,
        ) ?? null;
      commentsInvokerRef.current =
        candidate?.isConnected &&
        !candidate.matches(':disabled') &&
        !candidate.closest('[hidden], [aria-hidden="true"]')
          ? candidate
          : fallback;
      if (designMode !== 'slide') {
        setDesignMode('slide');
        selection.clear();
      }
      setTaskPane('comments');
    },
    [designMode, messages, selection.clear],
  );
  const toggleComments = useCallback(() => {
    if (commentsOpen) {
      closeComments();
      return;
    }
    openComments(
      typeof document !== 'undefined' &&
        document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null,
    );
  }, [closeComments, commentsOpen, openComments]);
  const setDesignPanelOpen = useCallback((open: boolean) => {
    setTaskPane((current) =>
      open ? 'design' : current === 'design' ? null : current,
    );
  }, []);
  const presentationReview = usePresentationReviewCommands({
    content,
    onChange,
    onClearSelection: selection.clear,
    onCloseComments: closeComments,
    onOpenComments: openComments,
    onSelectComment: setActiveCommentId,
    onSelectSlide: setSelectedSlideId,
    selectedElement,
    selectedSlide,
  });

  const presentationDesign = usePresentationDesignCommands({
    activeElements,
    activeTargetId,
    designContent,
    designMode,
    designOpen,
    onChange,
    onClearSelection: selection.clear,
    onCloseComments: closeComments,
    onEditElement: selection.edit,
    onSetDesignMode: setDesignMode,
    onSetDesignOpen: setDesignPanelOpen,
    selectedLayout,
    selectedMaster,
    selectedSlide,
  });
  const chartPaneOpen =
    !designOpen &&
    !commentsOpen &&
    designMode === 'slide' &&
    viewMode === 'normal' &&
    singleSelectedElement?.type === 'chart' &&
    Boolean(singleSelectedElement.chart) &&
    dismissedChartPaneElementId !== selectedElementId;
  const closeChartPane = useCallback(() => {
    if (!selectedElementId) return;
    setDismissedChartPaneElementId(selectedElementId);
    window.setTimeout(restoreObjectFocus, 0);
  }, [restoreObjectFocus, selectedElementId]);
  const closeVisibleTaskPane = useCallback(() => {
    if (designOpen) {
      presentationDesign.close();
      return;
    }
    if (commentsOpen) {
      closeComments();
      return;
    }
    closeChartPane();
  }, [
    closeChartPane,
    closeComments,
    commentsOpen,
    designOpen,
    presentationDesign,
  ]);
  useOfficeTaskPaneEscape(
    Boolean(designOpen || commentsOpen || chartPaneOpen),
    closeVisibleTaskPane,
  );
  const arrangement = createPresentationArrangementController({
    getContent: () => contentRef.current,
    geometry,
    mode: designMode,
    onChange,
    selectedElementIds: selection.selectedElementIds,
    selectedElements,
    targetId: activeTargetId,
  });
  const canGroupSelection = canGroupPresentationElements(
    activeElements,
    selection.selectedElementIds,
  );
  const canUngroupSelection = canUngroupPresentationElements(
    activeElements,
    selection.selectedElementIds,
  );
  const textFormattingAvailable =
    selectedElements.length > 0 &&
    selectedElements.every(presentationElementSupportsTextFormatting);
  const toggleTextFormatting = useCallback(
    (attribute: PresentationTextFormattingAttribute): boolean => {
      if (
        selectedTextEditor &&
        !selectedTextEditor.state.selection.empty &&
        toolbarSelectedElement
      ) {
        const value = !toolbarSelectedElement[attribute];
        return applyPresentationTextFormatting(
          selectedTextEditor,
          attribute === 'bold'
            ? { bold: value }
            : attribute === 'italic'
              ? { italic: value }
              : { underline: value },
        );
      }
      if (attribute === 'bold') return clipboard.toggleBold();
      if (attribute === 'italic') return clipboard.toggleItalic();
      return clipboard.toggleUnderline();
    },
    [
      clipboard.toggleBold,
      clipboard.toggleItalic,
      clipboard.toggleUnderline,
      selectedTextEditor,
      toolbarSelectedElement,
    ],
  );
  const startPresentationSlideshow = useCallback(
    (source: 'beginning' | 'current') => {
      const currentIndex = content.slides.findIndex(
        (slide) => slide.id === selectedSlide.id,
      );
      const activeElement = document.activeElement;
      slideshowReturnFocusRef.current =
        activeElement instanceof HTMLElement && activeElement !== document.body
          ? activeElement
          : document.querySelector<HTMLElement>(
              `[data-presentation-slideshow-source="${source}"]`,
            );
      setAgentMenu(null);
      setSlideshowStartIndex(
        source === 'current' ? Math.max(0, currentIndex) : 0,
      );
      onStartSlideshow?.();
    },
    [content.slides, onStartSlideshow, selectedSlide.id],
  );
  const presentationExtensions = useMemo(
    createPresentationEditorExtensions,
    [],
  );
  const presentationEditor = useOfficeEditorRuntime(
    {
      animations: {
        canMoveAnimation: (animationClass, direction) =>
          designMode === 'slide' &&
          presentationAnimations.canMoveAnimation(animationClass, direction),
        canPreviewAnimations:
          designMode === 'slide' && Boolean(selectedSlide.animations?.length),
        canSetAnimation:
          designMode === 'slide' && presentationAnimations.canSetAnimation,
        canUpdateAnimation: (animationClass, patch) =>
          designMode === 'slide' &&
          presentationAnimations.canUpdateAnimation(animationClass, patch),
        moveAnimation: presentationAnimations.moveAnimation,
        previewAnimations: () => startPresentationSlideshow('current'),
        setAnimation: presentationAnimations.setAnimation,
        updateAnimation: presentationAnimations.updateAnimation,
      },
      clipboard: {
        canCopySelection:
          selectedElements.length > 0 ||
          (designMode === 'slide' && Boolean(selectedSlide)),
        canCutSelection:
          selectedElements.length > 0 ||
          (designMode === 'slide' && Boolean(selectedSlide)),
        canPasteSelection: true,
        copySelection: clipboard.copySelection,
        cutSelection: clipboard.cutSelection,
        pasteSelection: clipboard.pasteSelection,
      },
      design: {
        addPlaceholder: presentationDesign.addPlaceholder,
        applyLayout: presentationDesign.applyLayout,
        canDeleteLayout: (designContent.layouts?.length ?? 0) >= 2,
        close: presentationDesign.close,
        createLayout: presentationDesign.createLayout,
        deleteLayout: presentationDesign.deleteLayout,
        edit: presentationDesign.edit,
        renameLayout: presentationDesign.renameLayout,
        renameMaster: presentationDesign.renameMaster,
        setLayoutBackground: presentationDesign.setLayoutBackground,
        setMasterBackground: presentationDesign.setMasterBackground,
        toggleLayoutBackground: presentationDesign.toggleLayoutBackground,
      },
      document: {
        setContent: (next) => {
          contentRef.current = next;
          onChange(next);
        },
      },
      elements: {
        canAlignElement: selectionUnits.length >= 1,
        canDistributeElements: selectionUnits.length >= 3,
        canGroupElements: canGroupSelection,
        canReorderElement: selectedElements.length > 0,
        canRotateSelection:
          designMode === 'slide' && selectedElements.length > 0,
        canUngroupElements: canUngroupSelection,
        canUpdateElement: selectedElements.length > 0,
        alignElement: arrangement.align,
        distributeElements: arrangement.distribute,
        groupElements: presentationElements.groupSelection,
        reorderElement: arrangement.reorder,
        rotateSelection: presentationElements.rotateSelection,
        ungroupElements: presentationElements.ungroupSelection,
        updateElement: (patch, options) => {
          if (
            selectedTextEditor &&
            !selectedTextEditor.state.selection.empty &&
            applyPresentationTextFormatting(selectedTextEditor, patch, {
              restoreFocus: options.restoreTextFocus,
            })
          ) {
            return;
          }
          presentationElements.updateElement(patch);
        },
        updateTextElement: presentationElements.updateTextElement,
      },
      history,
      insert: {
        enabled: Boolean(activeTargetId),
        addChart: presentationElements.addChart,
        addElement: presentationElements.addElement,
        addImage: presentationElements.addImage,
        addTable: presentationElements.addTable,
        instantiatePlaceholder: presentationElements.instantiatePlaceholder,
        requestImage: () => imageInputRef.current?.click(),
      },
      keyboard: {
        editingElementId: selection.editingElementId,
        selectedElement,
        selectedElementCount: selectedElements.length,
      },
      review: {
        canAddComment: Boolean(selectedSlide),
        addComment: presentationReview.addComment,
        closeComments: presentationReview.closeComments,
        deleteComment: presentationReview.deleteComment,
        locateComment: presentationReview.locateComment,
        openComment: presentationReview.openComment,
        toggleComments,
        updateComment: presentationReview.updateComment,
      },
      selection: {
        canDeleteSelection:
          selectedElements.length > 0 && Boolean(activeTargetId),
        canDuplicateSelection:
          selectedElements.length > 0 && Boolean(activeTargetId),
        canEditElement: (id) =>
          activeElements.some((element) => element.id === id),
        canExitEditing: Boolean(selection.editingElementId),
        canNudgeSelection:
          selectedElements.length > 0 && Boolean(activeTargetId),
        canToggleBold: textFormattingAvailable,
        canToggleItalic: textFormattingAvailable,
        canToggleUnderline: textFormattingAvailable,
        deleteSelection: clipboard.deleteSelection,
        duplicateSelection: clipboard.duplicateSelection,
        editElement: selection.edit,
        exitEditing: selection.exitEditing,
        nudgeSelection: clipboard.nudgeSelection,
        selectElement: selection.select,
        selectElements: selection.replace,
        toggleBold: () => toggleTextFormatting('bold'),
        toggleItalic: () => toggleTextFormatting('italic'),
        toggleUnderline: () => toggleTextFormatting('underline'),
      },
      slides: {
        canAddSlide: designMode === 'slide',
        canApplyTransitionToAll: (transition) =>
          designMode === 'slide' &&
          presentationSlides.canApplyTransitionToAll(transition),
        canDeleteSlide: designMode === 'slide' && content.slides.length > 1,
        canDuplicateSlide: designMode === 'slide' && Boolean(selectedSlide),
        canMoveSlide: designMode === 'slide' && content.slides.length > 1,
        canSetTransition: designMode === 'slide',
        addSlide: presentationSlides.addSlide,
        applyTransitionToAll: presentationSlides.applyTransitionToAll,
        deleteSlide: presentationSlides.deleteSlide,
        deleteSlideById: presentationSlides.deleteSlideById,
        duplicateSlide: presentationSlides.duplicateSlide,
        moveSlide: presentationSlides.moveSlide,
        selectSlide: (slideId, returnToSlideMode) => {
          setSelectedSlideId(slideId);
          selection.clear();
          if (returnToSlideMode) setDesignMode('slide');
        },
        setBackground: presentationDesign.setActiveBackground,
        setTransition: presentationSlides.setTransition,
        updateNotes: presentationSlides.updateNotes,
      },
      view: {
        canStartSlideshow: designMode === 'slide' && content.slides.length > 0,
        setViewMode,
        startSlideshow: startPresentationSlideshow,
        toggleDesign: presentationDesign.toggleDesignPanel,
      },
    },
    presentationExtensions,
  );
  const presentationCommands = presentationEditor.commands;
  presentationCommandsRef.current = presentationCommands;
  const presentationCan = presentationEditor.can();
  const presentationToolbarCommands = useMemo(
    () =>
      presentationCommandsWithObjectFocus(
        presentationCommands,
        restoreObjectFocus,
      ),
    [presentationCommands, restoreObjectFocus],
  );
  useOfficeEditorKeyboardShortcuts(presentationEditor, {
    onHandled: restoreObjectFocus,
    scopeRef: presentationRootRef,
  });
  useOfficeEditorWheelZoom({
    scopeRef: presentationRootRef,
    onZoomIn: () => setZoom((current) => stepOfficeZoom(current, 'in')),
    onZoomOut: () => setZoom((current) => stepOfficeZoom(current, 'out')),
  });

  useImperativeHandle(textReviewRef, () => () => {
    if (preview || collaborationHistory || designMode !== 'slide' || activeTextEditor?.editor.isFocused) return;
    const current = contentRef.current;
    const sections = [];
    let count = 0;
    for (const slide of current.slides) {
      const targets = presentationAgentProposalTargets(slide, null, messages)
        .filter(target => target.before.trim())
        .map(target => ({ ...target, label: slide.name + ' · ' + target.label }));
      sections.push({ key: slide.id, targets });
      count += targets.length;
      if (count > maximumProposalTargets) break;
    }
    return reviewSections(current, sections, (draft, key, changes) => {
      const outcome = applyPresentationAgentProposalChanges(draft, key, changes);
      if (!outcome.result.conflicts.length) return outcome.content;
    }, (draft) => presentationCommands.setPresentationContent(draft));
  });

  const buildPresentationAgentItems = (targetContext: {
    slide: WorkSlide | null;
    slideId: string;
    element: WorkSlideElement | null;
    elementId: string | null;
    selection: string;
    target: 'slide' | 'element';
  }) => {
    if (!onAgentRequest) return [];
    const targetSlideId = targetContext.slideId;
    const targetElementId = targetContext.elementId;
    return presentationAgentMenuItems(
      messages,
      targetContext.selection,
      targetContext.target,
      (request) => {
        const isNotes = request.proposal?.targets[0]?.id === 'notes';
        const singleTarget =
          request.proposal?.targets.length === 1
            ? request.proposal.targets[0]
            : undefined;
        const refreshProposal =
          singleTarget && request.proposal
            ? () => {
                const liveSlideIndex = contentRef.current.slides.findIndex(
                  (slide) => slide.id === targetSlideId,
                );
                if (liveSlideIndex < 0) return undefined;
                const liveSlide = contentRef.current.slides[liveSlideIndex];
                const applyLive = (
                  changes: Parameters<
                    typeof applyPresentationAgentProposalChanges
                  >[2],
                ) => {
                  const outcome = applyPresentationAgentProposalChanges(
                    contentRef.current,
                    targetSlideId,
                    changes,
                    liveSlide,
                  );
                  if (outcome.result.appliedTargetIds.length) {
                    presentationCommands.setPresentationContent(
                      outcome.content,
                    );
                  }
                  return outcome.result;
                };
                if (singleTarget.id === 'notes') {
                  const liveElement = targetElementId
                    ? (liveSlide.elements.find(
                        (element) => element.id === targetElementId,
                      ) ?? null)
                    : null;
                  const notesTarget = presentationNotesProposalTarget(
                    liveSlide,
                    messages,
                  );
                  return createWorkAgentProposalRequest({
                    title: request.proposal!.title,
                    description: notesTarget.label,
                    readOnlyContext: presentationAgentSelection(
                      liveSlide,
                      liveSlideIndex,
                      contentRef.current.slides.length,
                      liveElement,
                      messages,
                    ),
                    targets: [notesTarget],
                    apply: applyLive,
                  });
                }
                if (singleTarget.id.startsWith('text:')) {
                  const elementId = singleTarget.id.slice('text:'.length);
                  const liveElement = liveSlide.elements.find(
                    (element) => element.id === elementId,
                  );
                  if (
                    !liveElement ||
                    (liveElement.textRuns?.length ?? 0) > 1
                  ) {
                    return undefined;
                  }
                  return createWorkAgentProposalRequest({
                    title: request.proposal!.title,
                    description: request.proposal!.description,
                    targets: [
                      {
                        id: singleTarget.id,
                        label: singleTarget.label,
                        before: presentationElementText(liveElement),
                      },
                    ],
                    apply: applyLive,
                  });
                }
                const tableMatch = singleTarget.id.match(
                  /^table:(.+):(\d+):(\d+)$/,
                );
                if (tableMatch) {
                  const [, elementId, rowText, colText] = tableMatch;
                  const liveElement = liveSlide.elements.find(
                    (element) => element.id === elementId,
                  );
                  const liveCell =
                    liveElement?.table?.rows[Number(rowText)]?.[
                      Number(colText)
                    ];
                  if (liveCell === undefined) return undefined;
                  return createWorkAgentProposalRequest({
                    title: request.proposal!.title,
                    description: request.proposal!.description,
                    targets: [
                      {
                        id: singleTarget.id,
                        label: singleTarget.label,
                        before: liveCell,
                      },
                    ],
                    apply: applyLive,
                  });
                }
                return undefined;
              }
            : undefined;
        const setHighlight = (state: WorkSuggestionHighlightState) => {
          setPendingSuggestion((previous) =>
            state === 'idle'
              ? null
              : {
                  slideId: targetSlideId,
                  elementId: isNotes ? null : targetElementId,
                  notes: isNotes,
                  tone: state,
                  presence: previous?.presence ?? null,
                },
          );
        };
        const setPresence = (presence: WorkAgentPresence | null) => {
          if (!presence || presence.state === 'idle') {
            setPendingSuggestion(null);
            return;
          }
          setPendingSuggestion({
            slideId: targetSlideId,
            elementId: isNotes ? null : targetElementId,
            notes: isNotes,
            tone: presence.state,
            presence,
          });
        };
        const getAnchorRect = (): WorkAgentAnchorRect | null => {
          const root = presentationRootRef.current;
          const stage =
            root?.querySelector<HTMLElement>('.work-slide-stage') ??
            root;
          if (!root || !stage || !stage.isConnected) return null;
          const clipDom = stage.getBoundingClientRect();
          if (clipDom.width <= 0 || clipDom.height <= 0) return null;
          const clipRect = {
            left: clipDom.left,
            top: clipDom.top,
            right: clipDom.right,
            bottom: clipDom.bottom,
          };
          const slideIdx = contentRef.current.slides.findIndex(
            (slide) => slide.id === targetSlideId,
          );
          const locationHint =
            slideIdx >= 0 ? `#${slideIdx + 1}` : undefined;
          if (
            workspaceFocusStateRef.current.selectedSlideId !== targetSlideId ||
            workspaceFocusStateRef.current.viewMode !== 'normal'
          ) {
            return {
              left: clipRect.left + 20,
              top: clipRect.top + 20,
              width: 120,
              height: 40,
              clipRect,
              visible: false,
              locationHint,
            };
          }
          const targetNode = isNotes
            ? stage.querySelector<HTMLElement>('.work-slide-notes textarea')
            : targetElementId
              ? stage.querySelector<HTMLElement>(
                  `[data-slide-element-id="${CSS.escape(targetElementId)}"]`,
                )
              : stage.querySelector<HTMLElement>('.work-slide-canvas');
          if (!targetNode || !targetNode.isConnected) {
            return {
              left: clipRect.left + 20,
              top: clipRect.top + 20,
              width: 120,
              height: 40,
              clipRect,
              visible: false,
              locationHint,
            };
          }
          const r = targetNode.getBoundingClientRect();
          const visible =
            r.bottom > clipRect.top + 4 &&
            r.top < clipRect.bottom - 4 &&
            r.right > clipRect.left + 4 &&
            r.left < clipRect.right - 4;
          return {
            left: r.left,
            top: r.top,
            width: Math.max(24, r.width),
            height: Math.max(24, r.height),
            clipRect,
            visible,
            locationHint,
          };
        };
        const subscribeAnchor = (listener: () => void) => {
          let rafId = 0;
          const notify = () => {
            if (rafId) return;
            rafId = requestAnimationFrame(() => {
              rafId = 0;
              listener();
            });
          };
          agentAnchorListenersRef.current.add(notify);
          const root = presentationRootRef.current;
          root?.addEventListener('scroll', notify, { passive: true, capture: true });
          window.addEventListener('resize', notify, { passive: true });
          let observer: ResizeObserver | undefined;
          if (root && typeof ResizeObserver !== 'undefined') {
            observer = new ResizeObserver(notify);
            observer.observe(root);
          }
          return () => {
            if (rafId) cancelAnimationFrame(rafId);
            agentAnchorListenersRef.current.delete(notify);
            root?.removeEventListener('scroll', notify, true);
            window.removeEventListener('resize', notify);
            observer?.disconnect();
          };
        };
        return onAgentRequest({
          ...request,
          locateText: () =>
            navigateToSlide(
              targetSlideId,
              targetElementId && !isNotes ? [targetElementId] : [],
              isNotes ? 'notes' : 'review',
            ),
          refresh: refreshProposal,
          setSuggestionPending: (pending) => {
            setHighlight(pending ? 'pending' : 'idle');
          },
          setSuggestionHighlight: setHighlight,
          setAgentPresence: setPresence,
          getAnchorRect,
          subscribeAnchor,
          restoreFocus: () => {
            if (
              navigateToSlide(
                targetSlideId,
                targetElementId && !isNotes ? [targetElementId] : [],
                isNotes ? 'notes' : 'review',
              )
            ) {
              return;
            }
            presentationRootRef.current
              ?.querySelector<HTMLElement>(
                '[data-slide-thumbnail][aria-current="page"]',
              )
              ?.focus({ preventScroll: true });
          },
        });
      },
      targetContext.slide
        ? {
            rewriteTargets: presentationAgentProposalTargets(
              targetContext.slide,
              targetContext.element,
              messages,
            ),
            notesTarget: presentationNotesProposalTarget(
              targetContext.slide,
              messages,
            ),
            apply: (changes) => {
              const outcome = applyPresentationAgentProposalChanges(
                contentRef.current,
                targetContext.slideId,
                changes,
                targetContext.slide!,
              );
              if (outcome.result.appliedTargetIds.length)
                presentationCommands.setPresentationContent(outcome.content);
              return outcome.result;
            },
          }
        : undefined,
    );
  };

  const triggerPresentationAi = (intent?: 'notes') => {
    if (!onAgentRequest || designMode !== 'slide') return false;
    const targetElement = toolbarSelectedElement;
    const slideIndex = content.slides.findIndex(
      (slide) => slide.id === selectedSlide.id,
    );
    const selectionText = presentationAgentSelection(
      selectedSlide,
      slideIndex >= 0 ? slideIndex : 0,
      content.slides.length,
      targetElement,
      messages,
    );
    const items = buildPresentationAgentItems({
      slide: selectedSlide,
      slideId: selectedSlide.id,
      element: targetElement,
      elementId: targetElement?.id ?? null,
      selection: selectionText,
      target: targetElement ? 'element' : 'slide',
    });
    const preferred =
      items.find((item) => item.id === (intent ?? 'rewrite')) ??
      items.find((item) => item.id === 'notes');
    if (!preferred) return false;
    void preferred.onSelect();
    return true;
  };

  return (
    <section
      ref={presentationRootRef}
      className="work-presentation-editor"
      data-notes={notesVisible ? 'visible' : 'hidden'}
      data-presentation-geometry-engine={geometry.engine ?? undefined}
      data-presentation-geometry-state={geometry.pending ? 'running' : 'idle'}
      data-presentation-transform-state={
        transform.dragging ? 'dragging' : 'idle'
      }
      onKeyDownCapture={(event) => {
        if (
          (event.metaKey || event.ctrlKey) &&
          !event.altKey &&
          !event.shiftKey &&
          event.key.toLowerCase() === 'k' &&
          !event.nativeEvent.isComposing &&
          event.keyCode !== 229 &&
          triggerPresentationAi()
        ) {
          event.preventDefault();
          event.stopPropagation();
        }
      }}
    >
      {designMode === 'slide' && onAgentRequest && selectedElements.length === 1 &&
        selectedElement?.text.trim() && renderSelectionTools?.({
          format: 'pptx',
          label: selectedElement.text.trim().slice(0, 64),
          run: triggerPresentationAi,
        })}
      <OfficeFileInput
        ref={imageInputRef}
        accept="image/*"
        aria-label={officeMessage(
          messages,
          'presentation.editor.insertImageAria',
        )}
        onFileSelect={(file) => presentationToolbarCommands.addImage(file)}
      />
      <PresentationToolbar
        selectedSlide={selectedSlide}
        fileActions={fileActions}
        defaultRibbonCollapsed={defaultRibbonCollapsed}
        selectedElement={toolbarSelectedElement}
        selectedUnitCount={selectionUnits.length}
        can={presentationCan}
        textFormattingAvailable={textFormattingAvailable}
        commentsOpen={commentsOpen}
        commentCount={presentationCommentCount(content.slides)}
        designOpen={designOpen}
        editingDesign={designMode !== 'slide'}
        background={activeBackground}
        transition={selectedSlide.transition}
        notesVisible={notesVisible}
        tabAccessory={
          onAgentRequest && designMode === 'slide' ? (
            <button
              type="button"
              className="work-office-ribbon-ai-trigger"
              data-office-ai-trigger="presentation"
              aria-label={messages['agent.rewrite']}
              title={messages['agent.rewrite']}
              onMouseDown={(event) => event.preventDefault()}
              onClick={() => {
                triggerPresentationAi();
              }}
            >
              <Sparkles size={13} aria-hidden="true" />
              <span>AI</span>
            </button>
          ) : undefined
        }
        viewMode={viewMode}
        onToggleNotes={() => {
          setNotesVisible((visible) => !visible);
          queueMicrotask(() => restoreObjectFocus());
        }}
        commands={presentationToolbarCommands}
      />
      {designOpen && selectedLayout && selectedMaster && (
        <PresentationDesignPanel
          can={presentationCan}
          commands={presentationCommands}
          content={designContent}
          slide={selectedSlide}
          layout={selectedLayout}
          master={selectedMaster}
          mode={designMode}
        />
      )}
      {commentsOpen && designMode === 'slide' && (
        <PresentationCommentsPanel
          slides={content.slides}
          activeCommentId={activeCommentId}
          commands={presentationCommands}
          restoreFocusTarget={() => {
            const invoker = commentsInvokerRef.current;
            if (
              invoker?.isConnected &&
              !invoker.matches(':disabled') &&
              !invoker.closest('[hidden], [aria-hidden="true"]')
            ) {
              return invoker;
            }
            return (
              presentationRootRef.current?.querySelector<HTMLElement>(
                `.work-presentation-ribbon button[aria-label^="${officeMessage(messages, 'presentation.action.viewComments')}"]`,
              ) ?? null
            );
          }}
        />
      )}
      <div className="work-presentation-workspace">
        <PresentationWorkspace
          activeBackground={activeBackground}
          activeCommentId={activeCommentId}
          activeElements={transform.displayElements}
          aspectRatio={aspectRatio}
          canvasName={canvasName}
          canvasRef={canvasRef}
          commands={{
            ...presentationCommands,
            // Sorter Enter/double-click and View ribbon switches share WPS focus restoration.
            setViewMode: presentationToolbarCommands.setViewMode,
          }}
          content={content}
          designContent={designContent}
          designMode={designMode}
          editingElementId={selection.editingElementId}
          pendingSuggestion={pendingSuggestion}
          inheritedElements={inheritedElements}
          placeholderGuides={placeholderGuides}
          selectedElementIds={selection.selectedElementIds}
          selectedLayout={selectedLayout}
          selectedMaster={selectedMaster}
          selectedSlide={selectedSlide}
          notesVisible={notesVisible}
          viewMode={viewMode}
          zoom={zoom}
          snapGuides={transform.guides}
          onBeginDrag={transform.beginDrag}
          onContinueDrag={transform.continueDrag}
          onDragCancel={transform.cancelDrag}
          onDragEnd={transform.endDrag}
          onOpenContextMenu={openContextMenu}
          onTextEditorChange={(elementId, editor) =>
            setActiveTextEditor((current) =>
              editor
                ? { elementId, editor }
                : current?.elementId === elementId
                  ? null
                  : current,
            )
          }
          onTextSelectionChange={() =>
            setTextSelectionVersion((version) => version + 1)
          }
        />
        {chartPaneOpen && singleSelectedElement.chart && (
          <PresentationChartPanel
            chart={singleSelectedElement.chart}
            onChange={(chart) =>
              presentationCommands.updateElement({
                chart,
                altText:
                  chart.title ||
                  officeMessage(
                    messages,
                    'presentation.editor.chartAltFallback',
                  ),
              })
            }
            onDelete={presentationCommands.deleteSelection}
            restoreFocusTarget={() =>
              presentationRootRef.current?.querySelector<HTMLElement>(
                '.work-slide-element.chart.selected',
              ) ?? null
            }
            onClose={closeChartPane}
          />
        )}
      </div>
      <PresentationStatusBar
        content={content}
        selectedSlide={selectedSlide}
        viewMode={viewMode}
        zoom={zoom}
        saveStatus={resolvedSaveStatus}
        onViewModeChange={presentationToolbarCommands.setViewMode}
        onZoomChange={setZoom}
      />
      {designMode === 'slide' && agentMenu && (
        <WorkspaceContextMenu
          label={
            agentMenu.target === 'element'
              ? officeMessage(messages, 'presentation.editor.agentElement')
              : officeMessage(messages, 'presentation.editor.agentSlide')
          }
          x={agentMenu.x}
          y={agentMenu.y}
          items={[
            ...presentationCoreContextMenuItems({
              catalog: messages,
              can: presentationCan,
              commands: presentationCommands,
              slideId: agentMenu.slideId,
              target: agentMenu.target,
            }),
            ...(onAgentRequest
              ? buildPresentationAgentItems({
                  slide: agentMenuSlide,
                  slideId: agentMenu.slideId,
                  element: agentMenuElement,
                  elementId: agentMenu.elementId,
                  selection: agentMenu.selection,
                  target: agentMenu.target,
                }).map((item, index) =>
                  index === 0 ? { ...item, separatorBefore: true } : item,
                )
              : []),
          ]}
          onClose={() => setAgentMenu(null)}
        />
      )}
      {slideshowStartIndex !== null && (
        <div
          className="work-presentation-slideshow-layer"
          role="dialog"
          aria-label={officeMessage(
            messages,
            'presentation.editor.slideshowAria',
          )}
          aria-modal="true"
        >
          <PresentationPlayer
            autoFullscreen
            content={content}
            initialIndex={slideshowStartIndex}
            onExit={() => {
              const returnFocus = slideshowReturnFocusRef.current;
              setSlideshowStartIndex(null);
              restorePresentationSlideshowFocus(
                returnFocus,
                officeMessage(messages, 'presentation.editor.slideshowAria'),
              );
            }}
          />
        </div>
      )}
      {presentationReview.dialog}
    </section>
  );
}

function restorePresentationSlideshowFocus(
  target: HTMLElement | null,
  slideshowAria: string,
): void {
  let remainingAttempts = 30;
  const restore = () => {
    if (!target?.isConnected || remainingAttempts <= 0) return;
    remainingAttempts -= 1;
    const activeElement = document.activeElement;
    const canRestore =
      !activeElement ||
      activeElement === document.body ||
      activeElement === document.documentElement ||
      !activeElement.isConnected;
    if (canRestore) target.focus({ preventScroll: true });

    const nextActiveElement = document.activeElement;
    const slideshowOpen = Boolean(
      document.querySelector(
        `[role="dialog"][aria-label="${CSS.escape(slideshowAria)}"]`,
      ),
    );
    if (
      slideshowOpen ||
      nextActiveElement === target ||
      nextActiveElement === document.body ||
      nextActiveElement === document.documentElement ||
      !nextActiveElement?.isConnected
    ) {
      window.setTimeout(restore, 16);
    }
  };
  window.setTimeout(restore, 0);
}
