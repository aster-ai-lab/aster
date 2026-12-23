import type { WorkSelectionTools } from '../work-agent-request';
import type { Editor, Extensions } from '@tiptap/core';
import type { Node as ProseMirrorNode } from '@tiptap/pm/model';
import { Selection, type Transaction } from '@tiptap/pm/state';
import { officeMessage } from '../../../i18n/office-locale';
import { useEditor } from '@tiptap/react';
import {
  type CSSProperties,
  useCallback,
  useDeferredValue,
  useEffect,
  useImperativeHandle,
  useMemo,
  useRef,
  useState,
} from 'react';
import type { WorkOfficeCollaborationSession } from '../../../collaboration/office-collaboration';
import type { WorkOfficeCollaborationParticipant } from '../../../collaboration/office-collaboration-presence';
import {
  createWorkOfficeMarkdownCollaborationBinding,
  readWorkOfficeMarkdownCollaboration,
  type WorkOfficeMarkdownCollaborationBinding,
} from '../../../collaboration/office-markdown-collaboration';
import {
  type WorkspaceContextMenuEvent,
  workspaceContextMenuPosition,
  workspaceTextControlSelectionBounds,
} from '../../workspace/components/workspace-context-menu';
import { WorkEditorLoadingState } from '../components/work-editor-loading-state';
import { setMarkdownTaskChecked } from '../work-markdown-task';
import {
  createWorkMarkdownExtensions,
  markdownTaskCheckboxLabel,
} from '../work-markdown-extensions';
import {
  computeMarkdownSourceEditRange,
  createWorkMarkdownSourceSelectionAction,
  createWorkMarkdownSourceSelectionSnapshot,
  createWorkMarkdownVisualSelectionAction,
  createWorkMarkdownVisualSelectionSnapshot,
  type MarkdownSourceMutation,
  type WorkGetMarkdownSelectionMenuItems,
  type WorkMarkdownSelectionSnapshot,
} from '../work-markdown-selection-menu';
import type { WorkMarkdownContent } from '../work-types';
import { ControlledEditorComposition } from './controlled-editor-composition';
import { useOfficeMessages } from './office-messages-context';
import { isOfficeShortcutBlocked } from './office-shortcuts';
import {
  type MarkdownEditingSurface,
  restoreMarkdownEditingSurfaceFocus,
} from './markdown-editor-focus';
import {
  MarkdownSelectionContextMenu,
  type MarkdownSelectionMenuState,
} from './markdown-selection-context-menu';
import {
  applyMarkdownSourceCommand,
  type MarkdownSourceCommand,
  type MarkdownSourceEdit,
  type MarkdownSourceSelection,
  type MarkdownSourceSelectionState,
  replaceMarkdownSourceSelection,
} from './markdown-source-commands';
import { MarkdownToolbar } from './markdown-toolbar';
import {
  type MarkdownSourceAgentHighlight,
  type MarkdownViewMode,
  MarkdownWorkspace,
} from './markdown-workspace';
import { useOfficeEditorInitialFocus } from './office-editor-focus-handoff';
import { useOfficeCollaborationLocationNavigator } from './office-collaboration-presence-context';
import { useOfficePublishPresenceLocation } from './office-collaboration-presence-ui';
import { mergeOfficeTiptapExtensions } from './office-tiptap-extensions';
import {
  type MarkdownHistoryEdit,
  useMarkdownSourceHistory,
} from './use-markdown-source-history';
import {
  stepOfficeZoom,
  useOfficeEditorWheelZoom,
} from './use-office-editor-wheel-zoom';
import {
  type WorkOfficeFileAction,
  WorkOfficePreviewBar,
} from './work-office-chrome';

export { markdownTaskCheckboxLabel };

export interface MarkdownEditorProps {
  textReviewRef?: import('./text-review').TextReviewRef;
  /** The host must initialize and synchronize this session before mounting. */
  collaboration?: WorkOfficeCollaborationSession;
  autoFocus?: boolean;
  content: WorkMarkdownContent;
  /** Stable document owner retains undo history across tab remounts; never shared between documents. */
  historyKey?: object;
  extensions?: Extensions;
  preview: boolean;
  /**
   * `note` is a writing page. `document` keeps the office ribbon.
   * `workspace` is a file tab: source first, desktop density in a narrow pane.
   */
  presentation?: 'document' | 'note' | 'workspace';
  saveStatus?: string;
  fileActions?: readonly WorkOfficeFileAction[];
  renderSelectionTools?: WorkSelectionTools;
  getSelectionMenuItems?: WorkGetMarkdownSelectionMenuItems;
  onChange: (content: WorkMarkdownContent) => void;
  /** Cmd/Ctrl+S. The note host saves; the file menu stays optional. */
  onSave?: (markdown: string) => void | Promise<void>;
  /** The writing surface can take input. Hosts use this to retire their opening state. */
  onReady?: () => void;
  /** Select current LF source; reveal explicitly opens source, including a read-only preview. */
  sourceSelection?: { text: string; start: number; end: number; reveal?: boolean };
}

const MARKDOWN_PREVIEW_SYNC_DELAY = 160;
const EMPTY_MARKDOWN_EXTENSIONS: Extensions = [];

/** Real ProseMirror root. An unmounted editor reports itself destroyed and throws on `view.dom`. */
function markdownEditorRoot(editor: Editor): HTMLElement | null {
  if (editor.isDestroyed) return null;
  return editor.view.dom;
}

function markdownTaskIndex(
  doc: ProseMirrorNode,
  target: ProseMirrorNode,
): number {
  let index = 0;
  let found = -1;
  doc.descendants((node) => {
    if (node.type.name !== 'taskItem') return true;
    if (found < 0 && (node === target || node.eq(target))) found = index;
    index += 1;
    return true;
  });
  return found;
}

const NOTE_SCROLL_THUMB = 36;

function bindNoteOverlayScrollbars(root: HTMLElement): () => void {
  const timers = new Map<HTMLElement, number>();
  const thumbs = new Map<HTMLElement, HTMLDivElement>();
  const place = (scroller: HTMLElement) => {
    const host = scroller.classList.contains('work-markdown-pane')
      ? scroller
      : scroller.closest('.work-markdown-pane');
    if (!(host instanceof HTMLElement)) return;
    let thumb = thumbs.get(scroller);
    if (!thumb) {
      thumb = document.createElement('div');
      thumb.className = 'work-markdown-overlay-thumb';
      thumb.dataset.visible = 'false';
      thumb.setAttribute('aria-hidden', 'true');
      host.append(thumb);
      thumbs.set(scroller, thumb);
    }
    const overflow = scroller.scrollHeight - scroller.clientHeight;
    if (overflow <= 1) {
      thumb.dataset.visible = 'false';
      return;
    }
    const travel = Math.max(host.clientHeight - NOTE_SCROLL_THUMB - 16, 0);
    thumb.style.transform = `translateY(${(scroller.scrollTop / overflow) * travel}px)`;
    thumb.dataset.visible = 'true';
    const previous = timers.get(scroller);
    if (previous) window.clearTimeout(previous);
    timers.set(
      scroller,
      window.setTimeout(() => {
        thumb.dataset.visible = 'false';
      }, 700),
    );
  };
  const onScroll = (event: Event) => {
    const target = event.target;
    if (!(target instanceof HTMLElement) || target === root || !root.contains(target)) return;
    place(target);
  };
  root.addEventListener('scroll', onScroll, true);
  return () => {
    root.removeEventListener('scroll', onScroll, true);
    for (const timer of timers.values()) window.clearTimeout(timer);
    for (const thumb of thumbs.values()) thumb.remove();
  };
}

export function MarkdownEditor({
  autoFocus = true,
  collaboration,
  content,
  historyKey,
  extensions: additionalExtensions = EMPTY_MARKDOWN_EXTENSIONS,
  preview,
  presentation = 'document',
  fileActions,
  renderSelectionTools,
  getSelectionMenuItems,
  onChange,
  textReviewRef,
  onReady,
  sourceSelection,
  onSave,
}: MarkdownEditorProps) {
  const messages = useOfficeMessages();
  const collaborationRef = useRef(collaboration);
  if (collaborationRef.current !== collaboration) {
    throw new Error(
      'MarkdownEditor collaboration sessions cannot be replaced while mounted. Remount the editor for another shared document.',
    );
  }
  const collaborationBindingRef = useRef<
    WorkOfficeMarkdownCollaborationBinding | undefined
  >(undefined);
  const collaborative = collaboration !== undefined;
  const collaborationEditable = !collaboration || collaboration.mode === 'edit';
  const readOnly = preview || !collaborationEditable;
  const initialContent = collaboration
    ? readWorkOfficeMarkdownCollaboration(collaboration)
    : content;
  const contentRef = useRef(initialContent);
  const onChangeRef = useRef(onChange);
  const onSaveRef = useRef(onSave);
  onSaveRef.current = onSave;
  const editorRef = useRef<Editor | null>(null);
  const sourceChangeListenersRef = useRef(
    new Set<(mutation: MarkdownSourceMutation | null) => void>(),
  );
  const notifySourceMutation = useCallback(
    (mutation: MarkdownSourceMutation | null) => {
      for (const listener of sourceChangeListenersRef.current) {
        listener(mutation);
      }
    },
    [],
  );
  const compositionRef = useRef<ControlledEditorComposition | null>(null);
  compositionRef.current ??= new ControlledEditorComposition();
  const composition = compositionRef.current;
  const publishVisualMarkdownRef = useRef<(editor: Editor) => void>(
    () => undefined,
  );
  const updateSourceRef = useRef<
    (markdown: string, options?: { immediatePreview?: boolean }) => void
  >(() => undefined);
  const historyActionsRef = useRef<{ undo: () => boolean; redo: () => boolean }>({
    undo: () => false,
    redo: () => false,
  });
  const visualInputTypeRef = useRef<string | undefined>(undefined);
  const onReadOnlyCheckedRef = useRef<
    (node: ProseMirrorNode, checked: boolean) => boolean
  >(() => false);
  const receivedContentRef = useRef(content);
  // The workspace opens in source mode. Parse the latest draft on the first
  // switch to split or visual, keeping the hidden editor and its revision in sync.
  const initialMarkdownRef = useRef(
    presentation === 'workspace' && !readOnly && !collaborative
      ? ''
      : initialContent.markdown,
  );
  const appliedMarkdownRef = useRef(initialMarkdownRef.current);
  const visualMarkdownRef = useRef<string | null>(null);
  const emittedMarkdownRef = useRef<string | null>(null);
  const sourceMarkdownRef = useRef(initialContent.markdown);
  const previewTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const sourceTextareaRef = useRef<HTMLTextAreaElement>(null);
  const markdownRootRef = useRef<HTMLElement>(null);
  const [sourceMarkdown, setSourceMarkdown] = useState(initialContent.markdown);
  const [selectionMenu, setSelectionMenu] =
    useState<MarkdownSelectionMenuState | null>(null);
  const [sourceSelectionRequest, setSourceSelectionRequest] = useState<
    | (MarkdownSourceEdit['selection'] & {
        revision: number;
      })
    | undefined
  >();
  const [revealedSelection, setRevealedSelection] =
    useState<MarkdownEditorProps['sourceSelection']>();
  const [viewMode, setViewMode] = useState<MarkdownViewMode>(
    presentation === 'workspace' ? 'source' : presentation === 'note' ? 'visual' : 'split',
  );
  const [zoom, setZoom] = useState(100);
  const [selectionVersion, setSelectionVersion] = useState(0);
  const [compositionRevision, setCompositionRevision] = useState(0);
  const [presenceSurface, setPresenceSurface] = useState<'source' | 'visual'>(
    preview ? 'visual' : 'source',
  );
  const [sourcePresenceSelection, setSourcePresenceSelection] =
    useState<MarkdownSourceSelection>({
      start: 0,
      end: 0,
      direction: 'none',
    });
  const {
    canRedo: canRedoSource,
    canUndo: canUndoSource,
    record: recordSourceHistory,
    redo: redoSourceHistory,
    reset: resetSourceHistory,
    undo: undoSourceHistory,
    updateSelection: updateSourceHistorySelection,
    updateVisual: updateVisualHistory,
  } = useMarkdownSourceHistory(
    initialContent.markdown,
    collaborative ? undefined : historyKey,
  );
  if (!collaborative) contentRef.current = content;
  onChangeRef.current = onChange;

  const [, refreshCollaborationHistory] = useState(0);
  const [collaborationReady, setCollaborationReady] = useState(!collaborative);

  const cancelPreviewSync = useCallback(() => {
    if (previewTimerRef.current === null) return;
    clearTimeout(previewTimerRef.current);
    previewTimerRef.current = null;
  }, []);

  const writingPlaceholder =
    presentation === 'note'
      ? officeMessage(messages, 'markdown.workspace.notePlaceholder')
      : undefined;
  const extensions = useMemo(
    () =>
      mergeOfficeTiptapExtensions(
        'MarkdownEditor',
        createWorkMarkdownExtensions({
          collaborative,
          placeholder: writingPlaceholder,
          onReadOnlyChecked: (node, checked) =>
            onReadOnlyCheckedRef.current(node, checked),
        }),
        additionalExtensions,
      ),
    [additionalExtensions, collaborative, writingPlaceholder],
  );
  const editorProps = useMemo(
    () => ({
      attributes: {
        'aria-label': officeMessage(messages, 'markdown.editor.areaAria'),
        'aria-multiline': 'true',
        role: 'textbox',
        spellcheck: 'true',
      },
      handleDOMEvents: {
        beforeinput: (_view: unknown, event: InputEvent) => {
          if (readOnly || event.isComposing) return false;
          const inputType = event.inputType;
          if (inputType === 'historyUndo' || inputType === 'historyRedo') {
            event.preventDefault();
            const action = inputType === 'historyUndo' ? 'undo' : 'redo';
            historyActionsRef.current[action]();
            return true;
          }
          visualInputTypeRef.current = inputType || undefined;
          return false;
        },
        compositionstart: () => {
          composition.start();
          return false;
        },
        compositionend: () => {
          const current = editorRef.current;
          if (current) {
            composition.end(current, (settled) => {
              publishVisualMarkdownRef.current(settled);
              setCompositionRevision((value) => value + 1);
            });
          }
          return false;
        },
      },
      handleKeyDown: (_view: unknown, event: KeyboardEvent) => {
        if (
          readOnly ||
          event.isComposing ||
          event.altKey ||
          !(event.metaKey || event.ctrlKey)
        ) {
          return false;
        }
        const key = event.key.toLocaleLowerCase();
        if (key === 'z') {
          historyActionsRef.current[event.shiftKey ? 'redo' : 'undo']();
          return true;
        }
        if (key === 'y' && !event.shiftKey) {
          historyActionsRef.current.redo();
          return true;
        }
        return false;
      },
    }),
    [composition, messages, readOnly],
  );
  const publishVisualMarkdown = useCallback(
    (current: Editor) => {
      const markdown = current.getMarkdown();
      if (markdown === appliedMarkdownRef.current || markdown === visualMarkdownRef.current) return;
      visualMarkdownRef.current = markdown;
      cancelPreviewSync();
      if (collaborative) {
        appliedMarkdownRef.current = markdown;
        collaborationBindingRef.current?.replace(markdown);
        return;
      }
      const next = { ...contentRef.current, markdown };
      appliedMarkdownRef.current = markdown;
      emittedMarkdownRef.current = markdown;
      sourceMarkdownRef.current = markdown;
      notifySourceMutation(null);
      contentRef.current = next;
      setSourceMarkdown(markdown);
      const inputType = visualInputTypeRef.current;
      visualInputTypeRef.current = undefined;
      recordSourceHistory(
        {
          markdown,
          selection: textareaSelection(sourceTextareaRef.current, markdown.length),
          visual: {
            doc: current.state.doc,
            selection: current.state.selection,
            storedMarks: current.state.storedMarks,
          },
        },
        { typing: inputType !== undefined, inputType },
      );
      onChangeRef.current(next);
    },
    [cancelPreviewSync, collaborative, recordSourceHistory],
  );
  publishVisualMarkdownRef.current = publishVisualMarkdown;
  const editor = useEditor(
    {
      extensions,
      content: initialMarkdownRef.current,
      contentType: 'markdown',
      editable: !readOnly && viewMode === 'visual',
      editorProps,
      onCreate: ({ editor: current }) => {
        editorRef.current = current;
        visualMarkdownRef.current = current.getMarkdown();
      },
      onDestroy: () => {
        editorRef.current = null;
        composition.destroy();
      },
      onUpdate: ({ editor: current, transaction }) => {
        if (!transaction.docChanged || composition.isBlocking(current)) return;
        publishVisualMarkdownRef.current(current);
      },
      onSelectionUpdate: () => setSelectionVersion((value) => value + 1),
    },
    [extensions],
  );

  useEffect(() => {
    if (!editor || collaborative || viewMode !== 'visual') return;
    const remember = () =>
      updateVisualHistory({
        doc: editor.state.doc,
        selection: editor.state.selection,
        storedMarks: editor.state.storedMarks,
      });
    const before = ({ transaction }: { transaction: Transaction }) => {
      if (
        transaction.docChanged &&
        !transaction.getMeta('preventUpdate') &&
        transaction.getMeta('addToHistory') !== false
      ) {
        remember();
      }
    };
    editor.on('beforeTransaction', before);
    editor.on('selectionUpdate', remember);
    return () => {
      editor.off('beforeTransaction', before);
      editor.off('selectionUpdate', remember);
    };
  }, [collaborative, editor, updateVisualHistory, viewMode]);

  const applyMarkdownToEditor = useCallback(
    (markdown: string) => {
      cancelPreviewSync();
      if (
        !editor ||
        editor.isDestroyed ||
        composition.isBlocking(editor) ||
        appliedMarkdownRef.current === markdown
      ) {
        return;
      }
      appliedMarkdownRef.current = markdown;
      editor.commands.setWorkMarkdown(markdown, { emitUpdate: false });
      visualMarkdownRef.current = editor.getMarkdown();
    },
    [cancelPreviewSync, composition, editor],
  );

  const queueMarkdownPreview = useCallback(
    (markdown: string, immediate = false) => {
      cancelPreviewSync();
      if (
        !editor ||
        editor.isDestroyed ||
        appliedMarkdownRef.current === markdown
      ) {
        return;
      }
      if (immediate) {
        applyMarkdownToEditor(markdown);
        return;
      }
      previewTimerRef.current = setTimeout(() => {
        previewTimerRef.current = null;
        applyMarkdownToEditor(markdown);
      }, MARKDOWN_PREVIEW_SYNC_DELAY);
    },
    [applyMarkdownToEditor, cancelPreviewSync, editor],
  );

  useEffect(() => {
    if (!collaboration) return;
    const binding = createWorkOfficeMarkdownCollaborationBinding(collaboration);
    collaborationBindingRef.current = binding;
    setCollaborationReady(true);
    return () => {
      if (collaborationBindingRef.current === binding) {
        collaborationBindingRef.current = undefined;
      }
      binding.destroy();
    };
  }, [collaboration]);

  useEffect(() => {
    if (!collaboration) return;
    const binding = collaborationBindingRef.current;
    if (!binding) return;
    const unsubscribeContent = binding.subscribe(({ content: next }) => {
      contentRef.current = next;
      sourceMarkdownRef.current = next.markdown;
      notifySourceMutation(null);
      setSourceMarkdown(next.markdown);
      if (preview || viewMode !== 'source') {
        queueMarkdownPreview(next.markdown, viewMode === 'visual');
      }
      onChangeRef.current(next);
    });
    const unsubscribeHistory = binding.subscribeHistory(() =>
      refreshCollaborationHistory((value) => value + 1),
    );
    const current = binding.content();
    if (current.markdown !== sourceMarkdownRef.current) {
      contentRef.current = current;
      sourceMarkdownRef.current = current.markdown;
      notifySourceMutation(null);
      setSourceMarkdown(current.markdown);
      if (preview || viewMode !== 'source') {
        queueMarkdownPreview(current.markdown, viewMode === 'visual');
      }
      onChangeRef.current(current);
    }
    return () => {
      unsubscribeContent();
      unsubscribeHistory();
    };
  }, [collaboration, preview, queueMarkdownPreview, viewMode]);

  useEffect(() => cancelPreviewSync, [cancelPreviewSync]);

  useEffect(() => {
    if (!editor) return;
    const visualEditorReadOnly = readOnly || viewMode !== 'visual';
    let checkboxFrame: number | null = null;
    const applyTaskCheckboxState = () => {
      const dom = markdownEditorRoot(editor);
      if (!dom) return;
      for (const checkbox of dom.querySelectorAll<HTMLInputElement>(
        'li[data-type="taskItem"] > label input[type="checkbox"]',
      )) {
        checkbox.disabled = readOnly;
        checkbox.setAttribute('aria-disabled', String(readOnly));
      }
    };
    const scheduleTaskCheckboxState = () => {
      if (checkboxFrame !== null) cancelAnimationFrame(checkboxFrame);
      checkboxFrame = requestAnimationFrame(() => {
        checkboxFrame = null;
        applyTaskCheckboxState();
      });
    };
    const applyViewState = () => {
      const dom = markdownEditorRoot(editor);
      if (!dom) return;
      editor.setEditable(!visualEditorReadOnly, false);
      dom.setAttribute(
        'aria-label',
        visualEditorReadOnly
          ? officeMessage(messages, 'markdown.editor.previewAria')
          : officeMessage(messages, 'markdown.editor.areaAria'),
      );
      dom.setAttribute('role', visualEditorReadOnly ? 'document' : 'textbox');
      if (visualEditorReadOnly) {
        dom.setAttribute('aria-readonly', 'true');
        dom.removeAttribute('aria-multiline');
        dom.tabIndex = 0;
      } else {
        dom.setAttribute('aria-readonly', 'false');
        dom.setAttribute('aria-multiline', 'true');
        dom.removeAttribute('tabindex');
      }
      applyTaskCheckboxState();
      scheduleTaskCheckboxState();
    };
    editor.on('mount', applyViewState);
    editor.on('update', applyTaskCheckboxState);
    editor.on('transaction', scheduleTaskCheckboxState);
    applyViewState();
    return () => {
      if (checkboxFrame !== null) cancelAnimationFrame(checkboxFrame);
      editor.off('mount', applyViewState);
      editor.off('update', applyTaskCheckboxState);
      editor.off('transaction', scheduleTaskCheckboxState);
    };
  }, [editor, messages, readOnly, viewMode]);

  useEffect(() => {
    if (collaborative) return;
    if (
      !editor ||
      composition.isBlocking(editor) ||
      receivedContentRef.current === content
    ) {
      return;
    }
    receivedContentRef.current = content;
    const markdown = content.markdown;
    if (sourceMarkdownRef.current !== markdown) {
      sourceMarkdownRef.current = markdown;
      notifySourceMutation(null);
      setSourceMarkdown(markdown);
    }
    if (emittedMarkdownRef.current === markdown) {
      emittedMarkdownRef.current = null;
      return;
    }
    emittedMarkdownRef.current = null;
    resetSourceHistory(
      markdown,
      textareaSelection(sourceTextareaRef.current, markdown.length),
    );
    if (readOnly || viewMode !== 'source') {
      queueMarkdownPreview(markdown, true);
    }
  }, [
    content,
    collaborative,
    composition,
    compositionRevision,
    editor,
    readOnly,
    queueMarkdownPreview,
    resetSourceHistory,
    viewMode,
  ]);

  const updateSource = useCallback(
    (
      markdown: string,
      options?: {
        immediatePreview?: boolean;
        mutation?: MarkdownSourceMutation | null;
      },
    ) => {
      if (markdown === sourceMarkdownRef.current) return;
      if (collaborative) {
        collaborationBindingRef.current?.replace(markdown);
        return;
      }
      sourceMarkdownRef.current = markdown;
      notifySourceMutation(options?.mutation ?? null);
      setSourceMarkdown(markdown);
      const next = { ...contentRef.current, markdown };
      contentRef.current = next;
      emittedMarkdownRef.current = markdown;
      onChangeRef.current(next);
      if (viewMode !== 'source') {
        queueMarkdownPreview(markdown, options?.immediatePreview === true);
      }
    },
    [collaborative, notifySourceMutation, queueMarkdownPreview, viewMode],
  );
  updateSourceRef.current = updateSource;

  useEffect(() => {
    if (!onSave || readOnly) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (
        event.repeat ||
        event.altKey ||
        event.shiftKey ||
        event.isComposing ||
        !(event.metaKey || event.ctrlKey) ||
        (event.key.toLowerCase() !== 's' && event.code !== 'KeyS') ||
        isOfficeShortcutBlocked(event.target)
      ) {
        return;
      }
      const root = markdownRootRef.current;
      const save = onSaveRef.current;
      if (!root || !save) return;
      const target = event.target;
      const inEditor = target instanceof Node && root.contains(target);
      const field =
        target instanceof HTMLElement &&
        (target.isContentEditable ||
          target.tagName === 'INPUT' ||
          target.tagName === 'TEXTAREA' ||
          target.tagName === 'SELECT');
      if (!inEditor && field) return;
      event.preventDefault();
      event.stopPropagation();
      void save(sourceMarkdownRef.current);
    };
    window.addEventListener('keydown', onKeyDown, true);
    return () => window.removeEventListener('keydown', onKeyDown, true);
  }, [onSave, readOnly]);
  onReadOnlyCheckedRef.current = (node, checked) => {
    if (readOnly || viewMode === 'visual') return false;
    const current = editorRef.current;
    if (!current) return false;
    const index = markdownTaskIndex(current.state.doc, node);
    if (index < 0) return false;
    const markdown = setMarkdownTaskChecked(
      sourceMarkdownRef.current,
      index,
      checked,
    );
    if (!collaborative) {
      recordSourceHistory({
        markdown,
        selection: textareaSelection(sourceTextareaRef.current, markdown.length),
      });
    }
    updateSourceRef.current(markdown, { immediatePreview: true });
    return true;
  };

  const getSourceSelection =
    useCallback((): MarkdownSourceSelectionState | null => {
      const source = sourceTextareaRef.current;
      if (!source) return null;
      const selection = textareaSelection(
        source,
        sourceMarkdownRef.current.length,
      );
      return {
        markdown: sourceMarkdownRef.current,
        selection,
        text: sourceMarkdownRef.current.slice(selection.start, selection.end),
      };
    }, []);

  const requestSourceSelection = useCallback(
    (selection: MarkdownSourceSelection) => {
      setSourceSelectionRequest((current) => ({
        ...selection,
        revision: (current?.revision ?? 0) + 1,
      }));
    },
    [],
  );

  const applySourceEdit = useCallback(
    (edit: MarkdownSourceEdit): boolean => {
      if (!collaborative) recordSourceHistory(edit);
      updateSource(edit.markdown);
      requestSourceSelection(edit.selection);
      return true;
    },
    [collaborative, recordSourceHistory, requestSourceSelection, updateSource],
  );

  useImperativeHandle(textReviewRef, () => () => {
    const before = sourceMarkdownRef.current;
    if (readOnly || collaborative || viewMode === 'visual' || !before.trim()) return;
    return {
      revision: before,
      targets: [{ id: 'source', label: 'Markdown', before }],
      prepare(changes) {
        const change = changes[0];
        if (changes.length !== 1 || change?.id !== 'source' || change.before !== before) return;
        const edit = replaceMarkdownSourceSelection(
          before,
          { start: 0, end: before.length, direction: 'none' },
          change.after,
        );
        return () => applySourceEdit(edit);
      },
    };
  });

  const changeSource = useCallback(
    (
      markdown: string,
      selection: MarkdownSourceSelection,
      inputType?: string,
    ) => {
      const mutation = computeMarkdownSourceEditRange(
        sourceMarkdownRef.current,
        markdown,
        selection,
      );
      const edit = { markdown, selection };
      if (!collaborative) {
        if (!recordSourceHistory(edit, { typing: true, inputType })) return;
      }
      updateSource(markdown, { mutation });
    },
    [collaborative, recordSourceHistory, updateSource],
  );

  const applySourceHistory = useCallback(
    (edit: MarkdownHistoryEdit | null): boolean => {
      if (!edit) return false;
      updateSource(edit.markdown);
      const current = editorRef.current;
      if (edit.visual && current && !current.isDestroyed) {
        cancelPreviewSync();
        const transaction = current.state.tr.replaceWith(
          0,
          current.state.doc.content.size,
          current.state.schema.nodeFromJSON(edit.visual.doc.toJSON()).content,
        );
        transaction
          .setSelection(
            Selection.fromJSON(transaction.doc, edit.visual.selection.toJSON()),
          )
          .setStoredMarks(
            edit.visual.storedMarks?.map((mark) =>
              current.state.schema.markFromJSON(mark.toJSON()),
            ) ?? null,
          )
          .setMeta('addToHistory', false)
          .setMeta('preventUpdate', true);
        current.view.dispatch(transaction);
        appliedMarkdownRef.current = edit.markdown;
        visualMarkdownRef.current = current.getMarkdown();
      } else if (viewMode !== 'source') {
        applyMarkdownToEditor(edit.markdown);
      }
      requestSourceSelection(edit.selection);
      return true;
    },
    [
      applyMarkdownToEditor,
      cancelPreviewSync,
      requestSourceSelection,
      updateSource,
      viewMode,
    ],
  );

  const undoSource = useCallback(() => {
    if (collaborative) return collaborationBindingRef.current?.undo() ?? false;
    return applySourceHistory(undoSourceHistory());
  }, [applySourceHistory, collaborative, undoSourceHistory]);
  const redoSource = useCallback(() => {
    if (collaborative) return collaborationBindingRef.current?.redo() ?? false;
    return applySourceHistory(redoSourceHistory());
  }, [applySourceHistory, collaborative, redoSourceHistory]);
  historyActionsRef.current = { undo: undoSource, redo: redoSource };

  const runSourceCommand = useCallback(
    (command: MarkdownSourceCommand): boolean => {
      const current = getSourceSelection();
      if (!current) return false;
      return applySourceEdit(
        applyMarkdownSourceCommand(
          current.markdown,
          current.selection,
          command,
        ),
      );
    },
    [applySourceEdit, getSourceSelection],
  );

  const replaceSourceSelection = useCallback(
    (
      replacement: string,
      selectedRange?: { start: number; end: number },
      target?: MarkdownSourceSelectionState,
    ): boolean => {
      const current = target ?? getSourceSelection();
      if (!current) return false;
      if (current.markdown !== sourceMarkdownRef.current) return false;
      return applySourceEdit(
        replaceMarkdownSourceSelection(
          current.markdown,
          current.selection,
          replacement,
          selectedRange,
        ),
      );
    },
    [applySourceEdit, getSourceSelection],
  );

  const handleSourceSelectionChange = useCallback(
    (selection: MarkdownSourceSelection) => {
      if (!collaborative) updateSourceHistorySelection(selection);
      setSourcePresenceSelection(selection);
      setSelectionVersion((value) => value + 1);
    },
    [collaborative, updateSourceHistorySelection],
  );
  const handleVisualIntent = useCallback(() => {
    setPresenceSurface('visual');
    applyMarkdownToEditor(sourceMarkdownRef.current);
  }, [applyMarkdownToEditor]);
  const handleSourceIntent = useCallback(() => {
    setPresenceSurface('source');
  }, []);

  const openSourceSelectionMenu = useCallback(
    (event: WorkspaceContextMenuEvent<HTMLTextAreaElement>): boolean => {
      if (!getSelectionMenuItems) return false;
      const current = getSourceSelection();
      if (!current) return false;
      const snapshot = createWorkMarkdownSourceSelectionSnapshot(
        current.markdown,
        current.selection,
        contentRef.current,
      );
      if (!snapshot) return false;
      event.preventDefault();
      event.stopPropagation();
      const position = workspaceContextMenuPosition(
        event,
        workspaceTextControlSelectionBounds(event.currentTarget),
      );
      const items = getSelectionMenuItems(snapshot);
      setSelectionMenu(
        items.length
          ? {
              x: position.x,
              y: position.y,
              snapshot,
              items,
            }
          : null,
      );
      return items.length > 0;
    },
    [getSelectionMenuItems, getSourceSelection],
  );

  const openVisualSelectionMenu = useCallback(
    (event: WorkspaceContextMenuEvent<HTMLElement>): boolean => {
      if (!editor || !editor.isEditable || !getSelectionMenuItems) return false;
      const snapshot = createWorkMarkdownVisualSelectionSnapshot(
        editor,
        contentRef.current,
      );
      if (!snapshot) return false;
      event.preventDefault();
      event.stopPropagation();
      const position = workspaceContextMenuPosition(event);
      const items = getSelectionMenuItems(snapshot);
      setSelectionMenu(
        items.length
          ? {
              x: position.x,
              y: position.y,
              snapshot,
              items,
            }
          : null,
      );
      return items.length > 0;
    },
    [editor, getSelectionMenuItems],
  );

  const [agentHighlight, setAgentHighlight] =
    useState<MarkdownSourceAgentHighlight | null>(null);

  const createSourceSelectionAction = useCallback(
    (snapshot: WorkMarkdownSelectionSnapshot) =>
      createWorkMarkdownSourceSelectionAction(
        snapshot,
        () => sourceMarkdownRef.current,
        applySourceEdit,
        {
          subscribeSourceChange: (listener) => {
            sourceChangeListenersRef.current.add(listener);
            return () => {
              sourceChangeListenersRef.current.delete(listener);
            };
          },
          setPresence: (range, presence) => {
            if (!range || !presence || presence.state === 'idle') {
              setAgentHighlight(null);
              return;
            }
            setAgentHighlight({ from: range.from, to: range.to, presence });
          },
          getAnchorRect: (range) => {
            const root = markdownRootRef.current;
            const textarea = sourceTextareaRef.current;
            const sourcePane = textarea?.closest<HTMLElement>('.work-markdown-pane.source');
            const clipEl = root ?? sourcePane;
            if (!clipEl || !clipEl.isConnected) return null;
            const clipDom = clipEl.getBoundingClientRect();
            const visDom = (sourcePane ?? clipEl).getBoundingClientRect();
            if (clipDom.width <= 0 || clipDom.height <= 0) return null;
            const clipRect = {
              left: clipDom.left,
              top: clipDom.top,
              right: clipDom.right,
              bottom: clipDom.bottom,
            };
            const marker = root?.querySelector<HTMLElement>(
              '[data-markdown-agent-range="true"]',
            );
            if (marker) {
              const r = marker.getBoundingClientRect();
              const visible =
                r.bottom > visDom.top + 4 &&
                r.top < visDom.bottom - 4 &&
                r.right > visDom.left + 4 &&
                r.left < visDom.right - 4;
              const line =
                sourceMarkdownRef.current.slice(0, range.from).split('\n').length;
              return {
                left: r.left,
                top: r.top,
                width: Math.max(12, r.width),
                height: Math.max(18, r.height),
                clipRect,
                visible,
                locationHint: `L${line}`,
              };
            }
            if (!textarea || !textarea.isConnected) {
              const line =
                sourceMarkdownRef.current.slice(0, range.from).split('\n').length;
              return {
                left: clipRect.left + 20,
                top: clipRect.top + 20,
                width: 80,
                height: 20,
                clipRect,
                visible: false,
                locationHint: `L${line}`,
              };
            }
            const tRect = textarea.getBoundingClientRect();
            return {
              left: tRect.left + 16,
              top: tRect.top + 16,
              width: Math.min(180, Math.max(40, tRect.width - 32)),
              height: 22,
              clipRect,
              visible: true,
            };
          },
          subscribeAnchor: (listener) => {
            let rafId = 0;
            const notify = () => {
              if (rafId) return;
              rafId = requestAnimationFrame(() => {
                rafId = 0;
                listener();
              });
            };
            const textarea = sourceTextareaRef.current;
            const root = markdownRootRef.current;
            textarea?.addEventListener('scroll', notify, { passive: true });
            root?.addEventListener('scroll', notify, { passive: true, capture: true });
            window.addEventListener('resize', notify, { passive: true });
            const unsubSource = (() => {
              const fn = () => notify();
              sourceChangeListenersRef.current.add(fn);
              return () => sourceChangeListenersRef.current.delete(fn);
            })();
            let observer: ResizeObserver | undefined;
            if (root && typeof ResizeObserver !== 'undefined') {
              observer = new ResizeObserver(notify);
              observer.observe(root);
            }
            return () => {
              if (rafId) cancelAnimationFrame(rafId);
              textarea?.removeEventListener('scroll', notify);
              root?.removeEventListener('scroll', notify, true);
              window.removeEventListener('resize', notify);
              unsubSource();
              observer?.disconnect();
            };
          },
          locateRange: (start, end) => {
            const textarea = sourceTextareaRef.current;
            if (!textarea || !textarea.isConnected) return false;
            textarea.focus();
            textarea.setSelectionRange(start, end);
            return true;
          },
          restoreFocus: () => {
            const textarea = sourceTextareaRef.current;
            if (textarea?.isConnected) textarea.focus();
          },
        },
      ),
    [applySourceEdit],
  );

  const changeViewMode = useCallback(
    (mode: MarkdownViewMode) => {
      const focusSurface: MarkdownEditingSurface =
        mode === 'visual' ? 'visual' : 'source';
      setPresenceSurface(focusSurface);
      if (mode !== 'source') {
        applyMarkdownToEditor(sourceMarkdownRef.current);
      }
      setViewMode(mode);
      restoreMarkdownEditingSurfaceFocus(() => {
        if (focusSurface === 'source') return sourceTextareaRef.current;
        return editor && !editor.isDestroyed ? editor.view.dom : null;
      });
    },
    [applyMarkdownToEditor, editor],
  );

  const markdownPresenceLocation = useMemo(() => {
    void selectionVersion;
    const surface = readOnly ? 'visual' : presenceSurface;
    if (surface === 'source') {
      const maximum = sourceMarkdownRef.current.length;
      const start = Math.max(
        0,
        Math.min(maximum, sourcePresenceSelection.start),
      );
      const end = Math.max(0, Math.min(maximum, sourcePresenceSelection.end));
      const backward = sourcePresenceSelection.direction === 'backward';
      return {
        kind: 'markdown' as const,
        surface,
        anchor: backward ? end : start,
        head: backward ? start : end,
      };
    }
    if (!editor || editor.isDestroyed) return null;
    const { anchor, head } = editor.state.selection;
    return { kind: 'markdown' as const, surface, anchor, head };
  }, [
    editor,
    presenceSurface,
    readOnly,
    selectionVersion,
    sourcePresenceSelection,
  ]);
  useOfficePublishPresenceLocation(markdownPresenceLocation);
  const navigateToMarkdownParticipant = useCallback(
    (participant: WorkOfficeCollaborationParticipant): boolean => {
      const location = participant.location;
      if (!editor || editor.isDestroyed || location?.kind !== 'markdown') {
        return false;
      }
      const surface = location.surface ?? 'source';
      if (surface === 'source') {
        if (
          readOnly ||
          location.anchor > sourceMarkdownRef.current.length ||
          location.head > sourceMarkdownRef.current.length
        ) {
          return false;
        }
        setPresenceSurface('source');
        if (viewMode === 'visual') setViewMode('source');
        requestSourceSelection({
          start: Math.min(location.anchor, location.head),
          end: Math.max(location.anchor, location.head),
          direction: location.anchor > location.head ? 'backward' : 'forward',
        });
        return true;
      }
      const maximum = editor.state.doc.content.size;
      if (location.anchor > maximum || location.head > maximum) return false;
      setPresenceSurface('visual');
      if (viewMode !== 'visual') {
        applyMarkdownToEditor(sourceMarkdownRef.current);
        setViewMode('visual');
      }
      const from = Math.min(location.anchor, location.head);
      const to = Math.max(location.anchor, location.head);
      requestAnimationFrame(() => {
        if (editor.isDestroyed) return;
        editor
          .chain()
          .focus()
          .setTextSelection({ from, to })
          .scrollIntoView()
          .run();
      });
      return true;
    },
    [applyMarkdownToEditor, editor, readOnly, requestSourceSelection, viewMode],
  );
  useOfficeCollaborationLocationNavigator(navigateToMarkdownParticipant);

  const deferredMarkdown = useDeferredValue(sourceMarkdown);
  const canUndoMarkdown = collaborative
    ? (collaborationBindingRef.current?.canUndo() ?? false)
    : canUndoSource;
  const canRedoMarkdown = collaborative
    ? (collaborationBindingRef.current?.canRedo() ?? false)
    : canRedoSource;
  const metrics = useMemo(
    () => markdownMetrics(deferredMarkdown),
    [deferredMarkdown],
  );
  const editorStyle = {
    '--work-markdown-zoom': zoom,
  } as CSSProperties;
  useOfficeEditorWheelZoom({
    enabled: Boolean(editor),
    scopeRef: markdownRootRef,
    onZoomIn: () =>
      setZoom((current) =>
        stepOfficeZoom(current, 'in', { minimum: 60, maximum: 180 }),
      ),
    onZoomOut: () =>
      setZoom((current) =>
        stepOfficeZoom(current, 'out', { minimum: 60, maximum: 180 }),
      ),
  });

  useOfficeEditorInitialFocus({
    enabled:
      autoFocus &&
      !readOnly &&
      collaborationReady &&
      Boolean(editor && !editor.isDestroyed),
    getTarget: () => {
      if (viewMode !== 'visual') return sourceTextareaRef.current;
      return !editor || editor.isDestroyed ? null : editor.view.dom;
    },
    isTargetReady: (target) =>
      target instanceof HTMLTextAreaElement
        ? !target.disabled && !target.readOnly
        : target.getAttribute('contenteditable') === 'true',
  });

  useEffect(() => {
    if (presentation !== 'note') return;
    const root = markdownRootRef.current;
    if (!root) return;
    return bindNoteOverlayScrollbars(root);
  }, [presentation, editor, readOnly, viewMode]);

  useEffect(() => {
    if (!editor || !collaborationReady) return;
    onReady?.();
  }, [collaborationReady, editor, onReady]);

  useEffect(() => {
    if (readOnly || viewMode === 'visual' || !editor || !collaborationReady) return;
    const syncSourceSelection = () => {
      if (sourceTextareaRef.current) {
        setSelectionVersion((value) => value + 1);
      }
    };
    const onSelectionChange = () => {
      if (document.activeElement === sourceTextareaRef.current) {
        syncSourceSelection();
      }
    };
    const textarea = sourceTextareaRef.current;
    document.addEventListener('selectionchange', onSelectionChange);
    textarea?.addEventListener('select', syncSourceSelection);
    return () => {
      document.removeEventListener('selectionchange', onSelectionChange);
      textarea?.removeEventListener('select', syncSourceSelection);
    };
  }, [collaborationReady, editor, readOnly, viewMode]);

  useEffect(() => {
    if (!sourceSelection?.reveal && revealedSelection) setRevealedSelection(undefined);
    if (!sourceSelection) return;
    const { text, start, end } = sourceSelection;
    if (
      sourceMarkdownRef.current !== text || !Number.isSafeInteger(start) ||
      !Number.isSafeInteger(end) || start < 0 || end < start ||
      end > text.length || composition.isBlocking(editor)
    ) return;
    if (sourceSelection.reveal && revealedSelection !== sourceSelection) {
      setSourceSelectionRequest(undefined);
      setRevealedSelection(sourceSelection);
      if (viewMode !== 'source') changeViewMode('source');
    }
    if (viewMode === 'visual') return;
    const field = sourceTextareaRef.current;
    if (!field || field.value !== text) return;
    requestSourceSelection({ start, end, direction: 'forward' });
  }, [changeViewMode, composition, editor, requestSourceSelection, revealedSelection, sourceSelection, viewMode]);

  if (!editor || !collaborationReady) {
    return (
      <WorkEditorLoadingState
        title={officeMessage(messages, 'markdown.editor.loading')}
      />
    );
  }

  if (readOnly) {
    const previewMode = sourceSelection?.reveal && revealedSelection === sourceSelection
      ? viewMode : 'visual';
    return (
      <section
        ref={markdownRootRef}
        className={markdownEditorClass(presentation, true)}
        data-markdown-view={previewMode}
        style={editorStyle}
      >
        {presentation !== 'workspace' && <WorkOfficePreviewBar
          ariaLabel={officeMessage(
            messages,
            'markdown.editor.previewToolsAria',
          )}
          label={officeMessage(messages, 'markdown.editor.previewLabel')}
          detail={officeMessage(messages, 'markdown.editor.previewDetail', {
            count: String(metrics.lineCount),
          })}
          fileActions={fileActions}
          className="work-markdown-ribbon"
        />}
        <MarkdownWorkspace
          editor={editor}
          markdown={sourceMarkdown}
          mode={previewMode}
          readOnly
          sourceRef={sourceTextareaRef}
          sourceSelectionRequest={sourceSelectionRequest}
          sourcePlaceholder={writingPlaceholder}
          onSourceChange={(markdown) => updateSource(markdown)}
          onVisualIntent={handleVisualIntent}
        />
      </section>
    );
  }

  const resolveToolbarSelectionAction = () => {
    if (!getSelectionMenuItems) return undefined;
    // Reference selectionVersion so toolbar AI button tracks live selection state.
    void selectionVersion;
    const currentSnapshot =
      viewMode === 'visual'
        ? editor && editor.isEditable
          ? createWorkMarkdownVisualSelectionSnapshot(editor, contentRef.current)
          : null
        : (() => {
            const current = getSourceSelection();
            return current
              ? createWorkMarkdownSourceSelectionSnapshot(
                  current.markdown,
                  current.selection,
                  contentRef.current,
                )
              : null;
          })();
    const items = currentSnapshot ? getSelectionMenuItems(currentSnapshot) : [];
    const primary = items[0];
    const label = primary?.label ?? officeMessage(messages, 'markdown.selection.menu');
    return {
      label,
      title: primary ? primary.label : label,
      selectedText: currentSnapshot?.selection.text,
      disabled: !primary || Boolean(primary.disabled),
      onSelect: () => {
        if (!currentSnapshot || !primary || primary.disabled) return;
        const action =
          currentSnapshot.selection.surface === 'source'
            ? createSourceSelectionAction(currentSnapshot)
            : createWorkMarkdownVisualSelectionAction(editor, currentSnapshot);
        void Promise.resolve(primary.onSelect(action.context)).finally(() =>
          action.dispose(),
        );
      },
    };
  };

  const selectionAction = resolveToolbarSelectionAction();
  return (
    <section
      ref={markdownRootRef}
      className={markdownEditorClass(presentation, false)}
      data-markdown-view={viewMode}
      style={editorStyle}
    >
      {selectionAction?.selectedText && !selectionAction.disabled && renderSelectionTools?.({
        format: 'markdown',
        label: selectionAction.selectedText.slice(0, 64),
        run: selectionAction.onSelect,
      })}
      <MarkdownToolbar
        editor={editor}
        fileActions={fileActions}
        sourceEditing={viewMode !== 'visual'}
        canSourceRedo={canRedoMarkdown}
        canSourceUndo={canUndoMarkdown}
        viewMode={viewMode}
        compactModes={presentation === 'note'}
        selectionAction={selectionAction}
        modes={
          presentation === 'note'
            ? ['visual', 'split', 'source']
            : presentation === 'workspace'
              ? ['source', 'split', 'visual']
              : ['visual', 'source', 'split']
        }
        getSourceFocusTarget={() => sourceTextareaRef.current}
        getSourceSelection={getSourceSelection}
        onSourceCommand={runSourceCommand}
        onSourceRedo={redoSource}
        onSourceReplace={replaceSourceSelection}
        onSourceUndo={undoSource}
        onViewModeChange={changeViewMode}
      />
      <MarkdownWorkspace
        editor={editor}
        markdown={sourceMarkdown}
        mode={viewMode}
        visualReadOnly={viewMode === 'split'}
        sourceRef={sourceTextareaRef}
        sourcePlaceholder={writingPlaceholder}
        sourceSelectionRequest={sourceSelectionRequest}
        onSourceChange={changeSource}
        onSourceCommand={runSourceCommand}
        onSourceContextMenu={
          getSelectionMenuItems ? openSourceSelectionMenu : undefined
        }
        onSourceRedo={redoSource}
        onSourceIntent={handleSourceIntent}
        onSourceSelectionChange={handleSourceSelectionChange}
        onSourceUndo={undoSource}
        onVisualContextMenu={
          getSelectionMenuItems && viewMode === 'visual'
            ? openVisualSelectionMenu
            : undefined
        }
        onVisualIntent={handleVisualIntent}
        agentHighlight={agentHighlight}
        onAgentShortcut={() => {
          const action = resolveToolbarSelectionAction();
          if (!action || action.disabled) return false;
          action.onSelect();
          return true;
        }}
      />
      {selectionMenu && (
        <MarkdownSelectionContextMenu
          editor={editor}
          menu={selectionMenu}
          createSourceAction={createSourceSelectionAction}
          onClose={() => setSelectionMenu(null)}
        />
      )}
    </section>
  );
}

function markdownEditorClass(
  presentation: 'document' | 'note' | 'workspace',
  preview: boolean,
): string {
  const tone = presentation === 'document' ? '' : ` ${presentation}`;
  return `work-markdown-editor${tone}${preview ? ' preview' : ''}`;
}

function textareaSelection(
  textarea: HTMLTextAreaElement | null,
  fallbackPosition: number,
): MarkdownSourceSelection {
  if (!textarea) {
    return {
      start: fallbackPosition,
      end: fallbackPosition,
      direction: 'none',
    };
  }
  return {
    start: textarea.selectionStart,
    end: textarea.selectionEnd,
    direction: textarea.selectionDirection,
  };
}

function markdownMetrics(markdown: string): {
  lineCount: number;
  characterCount: number;
} {
  return {
    lineCount: markdown
      ? markdown.replace(/\r\n?/g, '\n').split('\n').length
      : 1,
    characterCount: Array.from(markdown).length,
  };
}
