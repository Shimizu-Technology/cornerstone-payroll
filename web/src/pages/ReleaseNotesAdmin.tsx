import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent, type ReactElement } from 'react';
import {
  CheckCircle2,
  EyeOff,
  ImagePlus,
  Pencil,
  Plus,
  Send,
  ShieldCheck,
  Trash2,
} from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { ActionFeedback } from '@/components/ui/action-feedback';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { MajorReleaseBannerContent } from '@/components/release-notes/MajorReleaseBanner';
import { EarlierChangeSummaryItem, ReleaseNoteCard } from '@/components/release-notes/ReleaseNoteCard';
import { useCompany } from '@/contexts/CompanyContext';
import { ApiError } from '@/services/api';
import {
  adminReleaseNotesApi,
  formatReleaseDate,
  formatReleaseNoteWhoItAffects,
  notifyReleaseNotesChanged,
  resolveReleaseNotePath,
  resolveReleaseNoteWhoItAffects,
  type AdminReleaseNoteItem,
  type AdminReleaseNoteWritePayload,
  type ReleaseNoteAudience,
  type ReleaseNoteCategory,
  type ReleaseNoteGateOptions,
  type ReleaseNoteItem,
  type ReleaseNoteStatus,
} from '@/services/release-notes-api';

type StatusFilter = 'all' | ReleaseNoteStatus;
type AudienceFilter = 'all' | 'firm_staff' | 'client_portal';

type PendingEditorTransition =
  | { type: 'close' }
  | { type: 'new' }
  | { type: 'edit'; note: AdminReleaseNoteItem };

interface EditorFormState {
  title: string;
  what_changed: string;
  why: string;
  where_label: string;
  where_path: string;
  who_it_affects: string;
  audience: Exclude<ReleaseNoteAudience, 'employee'>;
  category: ReleaseNoteCategory;
  released_on: string;
  module_switch_key: string;
  platform_module_key: string;
  required_capability: string;
  major: boolean;
}

const EMPTY_GATES: ReleaseNoteGateOptions = {
  module_switch_keys: [],
  platform_module_keys: [],
  required_capabilities: [],
};

const STATUS_BADGE_STYLES: Record<ReleaseNoteStatus, { label: string; className: string }> = {
  draft: {
    label: 'Draft',
    className: 'bg-neutral-100 text-neutral-800',
  },
  approved: {
    label: 'Approved',
    className: 'bg-warning-50 text-warning-900 ring-1 ring-inset ring-warning-200/80',
  },
  published: {
    label: 'Published',
    className: 'bg-success-50 text-success-800 ring-1 ring-inset ring-success-200/80',
  },
};

const AUDIENCE_LABELS: Record<ReleaseNoteAudience, string> = {
  firm_staff: 'Firm staff',
  client_portal: 'Client portal',
  employee: 'Employees',
};

function todayIsoDate(): string {
  const now = new Date();
  const year = now.getFullYear();
  const month = String(now.getMonth() + 1).padStart(2, '0');
  const day = String(now.getDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}

function emptyForm(): EditorFormState {
  return {
    title: '',
    what_changed: '',
    why: '',
    where_label: '',
    where_path: '',
    who_it_affects: '',
    audience: 'firm_staff',
    category: 'new',
    released_on: todayIsoDate(),
    module_switch_key: '',
    platform_module_key: '',
    required_capability: '',
    major: false,
  };
}

function formFromNote(note: AdminReleaseNoteItem): EditorFormState {
  return {
    title: note.title,
    what_changed: note.what_changed,
    why: note.why,
    where_label: note.where_label ?? '',
    where_path: note.where_path ?? '',
    who_it_affects: note.who_it_affects ?? '',
    audience: note.audience === 'client_portal' ? 'client_portal' : 'firm_staff',
    category: note.category,
    released_on: note.released_on,
    module_switch_key: note.module_switch_key ?? '',
    platform_module_key: note.platform_module_key ?? '',
    required_capability: note.required_capability ?? '',
    major: note.major,
  };
}

function formsEqual(a: EditorFormState, b: EditorFormState): boolean {
  return (
    a.title === b.title &&
    a.what_changed === b.what_changed &&
    a.why === b.why &&
    a.where_label === b.where_label &&
    a.where_path === b.where_path &&
    a.who_it_affects === b.who_it_affects &&
    a.audience === b.audience &&
    a.category === b.category &&
    a.released_on === b.released_on &&
    a.module_switch_key === b.module_switch_key &&
    a.platform_module_key === b.platform_module_key &&
    a.required_capability === b.required_capability &&
    a.major === b.major
  );
}

function extractReleaseNoteFromError(error: ApiError): AdminReleaseNoteItem | null {
  if (!error.data || typeof error.data !== 'object') return null;
  const candidate = (error.data as { release_note?: unknown }).release_note;
  if (!candidate || typeof candidate !== 'object') return null;
  if (typeof (candidate as { id?: unknown }).id !== 'number') return null;
  return candidate as AdminReleaseNoteItem;
}

function extractErrorCode(error: ApiError): string | null {
  if (!error.data || typeof error.data !== 'object') return null;
  const code = (error.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : null;
}

const STALE_NOTE_MESSAGE = 'This note changed since you opened it, review it again';
const SAVE_CONFLICT_MESSAGE =
  'This note changed since you opened it. Your edits are kept below. Review the latest version before saving again.';
const UNSAVED_CHANGES_MESSAGE = 'Save or discard your changes first';

interface OrgRequestContext {
  orgId: number | null;
  generation: number;
}

export function ReleaseNotesAdmin(): ReactElement {
  const { activeCompanyId, activeOrganizationId } = useCompany();

  const [notes, setNotes] = useState<AdminReleaseNoteItem[]>([]);
  const [gateOptions, setGateOptions] = useState<ReleaseNoteGateOptions>(EMPTY_GATES);
  const [canApprove, setCanApprove] = useState(false);
  const [loading, setLoading] = useState(true);
  const [hasLoadedSuccessfully, setHasLoadedSuccessfully] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);

  const [statusFilter, setStatusFilter] = useState<StatusFilter>('all');
  const [audienceFilter, setAudienceFilter] = useState<AudienceFilter>('all');

  const [editingNoteId, setEditingNoteId] = useState<number | 'new' | null>(null);
  const [editorBaseNote, setEditorBaseNote] = useState<AdminReleaseNoteItem | null>(null);
  const [editorSessionId, setEditorSessionId] = useState(0);
  const [form, setForm] = useState<EditorFormState>(emptyForm);
  const [savingSessions, setSavingSessions] = useState<Set<number>>(() => new Set());
  const [uploadingSessions, setUploadingSessions] = useState<Set<number>>(() => new Set());
  const [busyNoteIds, setBusyNoteIds] = useState<Set<number>>(() => new Set());
  const [feedback, setFeedback] = useState<{ tone: 'success' | 'error'; message: string } | null>(null);
  const [pendingTransition, setPendingTransition] = useState<PendingEditorTransition | null>(null);
  const [confirmDeleteNoteId, setConfirmDeleteNoteId] = useState<number | null>(null);

  const [screenshotFile, setScreenshotFile] = useState<File | null>(null);
  const [screenshotPreviewUrl, setScreenshotPreviewUrl] = useState<string | null>(null);
  const [screenshotCaption, setScreenshotCaption] = useState('');
  const [showStatusFilterFade, setShowStatusFilterFade] = useState(false);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const editorSectionRef = useRef<HTMLElement | null>(null);
  const shouldScrollEditorRef = useRef(false);
  const statusFilterRef = useRef<HTMLDivElement | null>(null);
  const deleteButtonRefs = useRef<Map<number, HTMLButtonElement>>(new Map());
  const cancelDeleteButtonRef = useRef<HTMLButtonElement | null>(null);
  const restoreDeleteFocusNoteIdRef = useRef<number | null>(null);

  const editorSessionRef = useRef(0);
  const editingNoteIdRef = useRef<number | 'new' | null>(null);
  const newFormBaselineRef = useRef<EditorFormState>(emptyForm());
  const loadRequestRef = useRef(0);
  const previousOrgIdRef = useRef<number | null | undefined>(undefined);
  const orgContextRef = useRef<OrgRequestContext>({
    orgId: activeOrganizationId,
    generation: 0,
  });

  if (orgContextRef.current.orgId !== activeOrganizationId) {
    orgContextRef.current = {
      orgId: activeOrganizationId,
      generation: orgContextRef.current.generation + 1,
    };
  }

  editingNoteIdRef.current = editingNoteId;

  const isCurrentOrgContext = useCallback(
    (expected: OrgRequestContext): boolean =>
      orgContextRef.current.orgId === expected.orgId &&
      orgContextRef.current.generation === expected.generation,
    [],
  );

  const advanceEditorSession = useCallback((): number => {
    editorSessionRef.current += 1;
    setEditorSessionId(editorSessionRef.current);
    return editorSessionRef.current;
  }, []);

  const loadNotes = useCallback(async () => {
    const requestId = ++loadRequestRef.current;
    const requestOrg = orgContextRef.current;
    setLoading(true);
    setLoadError(null);
    try {
      const response = await adminReleaseNotesApi.list();
      if (loadRequestRef.current !== requestId || !isCurrentOrgContext(requestOrg)) return;
      setNotes(response.release_notes);
      setGateOptions(response.gate_options);
      setCanApprove(response.permissions.can_approve);
      setHasLoadedSuccessfully(true);
    } catch (caught) {
      if (loadRequestRef.current !== requestId || !isCurrentOrgContext(requestOrg)) return;
      setLoadError(caught instanceof Error ? caught.message : 'Could not load release notes.');
    } finally {
      if (loadRequestRef.current === requestId && isCurrentOrgContext(requestOrg)) {
        setLoading(false);
      }
    }
  }, [isCurrentOrgContext]);

  useEffect(() => {
    if (previousOrgIdRef.current !== undefined && previousOrgIdRef.current !== activeOrganizationId) {
      advanceEditorSession();
      setEditingNoteId(null);
      setEditorBaseNote(null);
      setPendingTransition(null);
      setConfirmDeleteNoteId(null);
      setScreenshotFile(null);
      setScreenshotCaption('');
      if (fileInputRef.current) fileInputRef.current.value = '';
      setFeedback(null);
      setNotes([]);
      setHasLoadedSuccessfully(false);
    }
    previousOrgIdRef.current = activeOrganizationId;
    void loadNotes();
  }, [activeOrganizationId, advanceEditorSession, loadNotes]);

  useEffect(() => {
    if (!screenshotFile || typeof URL.createObjectURL !== 'function') {
      setScreenshotPreviewUrl(null);
      return undefined;
    }
    const url = URL.createObjectURL(screenshotFile);
    setScreenshotPreviewUrl(url);
    return () => {
      if (typeof URL.revokeObjectURL === 'function') {
        URL.revokeObjectURL(url);
      }
    };
  }, [screenshotFile]);

  useEffect(() => {
    if (editingNoteId === null || !shouldScrollEditorRef.current) return;
    shouldScrollEditorRef.current = false;
    const section = editorSectionRef.current;
    if (section && typeof section.scrollIntoView === 'function') {
      section.scrollIntoView({ behavior: 'smooth', block: 'start' });
    }
  }, [editingNoteId, editorSessionId]);

  const cancelDeleteConfirmation = useCallback((noteId: number) => {
    restoreDeleteFocusNoteIdRef.current = noteId;
    setConfirmDeleteNoteId(null);
  }, []);

  useEffect(() => {
    if (confirmDeleteNoteId !== null) {
      restoreDeleteFocusNoteIdRef.current = null;
      cancelDeleteButtonRef.current?.focus();
      return;
    }
    if (restoreDeleteFocusNoteIdRef.current !== null) {
      const noteIdToFocus = restoreDeleteFocusNoteIdRef.current;
      restoreDeleteFocusNoteIdRef.current = null;
      deleteButtonRefs.current.get(noteIdToFocus)?.focus();
    }
  }, [confirmDeleteNoteId]);

  useEffect(() => {
    if (confirmDeleteNoteId === null || pendingTransition !== null) return undefined;
    const activeId = confirmDeleteNoteId;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.preventDefault();
        cancelDeleteConfirmation(activeId);
      }
    };
    document.addEventListener('keydown', onKeyDown);
    return () => document.removeEventListener('keydown', onKeyDown);
  }, [confirmDeleteNoteId, pendingTransition, cancelDeleteConfirmation]);

  const editingNote = typeof editingNoteId === 'number' ? editorBaseNote : null;
  const isSavingCurrentSession = savingSessions.has(editorSessionId);
  const isUploadingCurrentSession = uploadingSessions.has(editorSessionId);

  const hasUnsavedChanges = useMemo(() => {
    if (editingNoteId === 'new') {
      return !formsEqual(form, newFormBaselineRef.current);
    }
    if (editingNote) {
      return !formsEqual(form, formFromNote(editingNote));
    }
    return false;
  }, [editingNoteId, editingNote, form]);

  const isEditorNoteDirtyOrSaving = Boolean(editingNote && (hasUnsavedChanges || isSavingCurrentSession));

  const isNoteBlockedByUnsavedEdits = useCallback(
    (noteId: number): boolean => Boolean(editingNote && editingNote.id === noteId && (hasUnsavedChanges || isSavingCurrentSession)),
    [editingNote, hasUnsavedChanges, isSavingCurrentSession],
  );

  const filteredNotes = useMemo(
    () =>
      notes.filter((note) => {
        if (statusFilter !== 'all' && note.status !== statusFilter) return false;
        if (audienceFilter !== 'all' && note.audience !== audienceFilter) return false;
        return true;
      }),
    [notes, statusFilter, audienceFilter],
  );

  const statusCounts = useMemo(() => {
    const counts = { all: notes.length, draft: 0, approved: 0, published: 0 };
    for (const note of notes) {
      counts[note.status] += 1;
    }
    return counts;
  }, [notes]);

  const updateStatusFilterFade = useCallback(() => {
    const el = statusFilterRef.current;
    if (!el) {
      setShowStatusFilterFade(false);
      return;
    }
    setShowStatusFilterFade(el.scrollWidth - el.clientWidth - el.scrollLeft > 2);
  }, []);

  useEffect(() => {
    updateStatusFilterFade();
    const el = statusFilterRef.current;
    if (!el) return undefined;
    window.addEventListener('resize', updateStatusFilterFade);
    let observer: ResizeObserver | null = null;
    if (typeof ResizeObserver !== 'undefined') {
      observer = new ResizeObserver(updateStatusFilterFade);
      observer.observe(el);
    }
    return () => {
      window.removeEventListener('resize', updateStatusFilterFade);
      observer?.disconnect();
    };
  }, [statusCounts, updateStatusFilterFade]);

  const upsertNote = useCallback(
    (updated: AdminReleaseNoteItem, expectedOrg: OrgRequestContext) => {
      if (!isCurrentOrgContext(expectedOrg)) return;
      setNotes((prev) => {
        const exists = prev.some((item) => item.id === updated.id);
        if (!exists) return [updated, ...prev];
        return prev.map((item) => (item.id === updated.id ? updated : item));
      });
    },
    [isCurrentOrgContext],
  );

  const syncServerNote = useCallback(
    (
      updated: AdminReleaseNoteItem,
      expectedSessionId: number,
      expectedOrg: OrgRequestContext,
      options: { preserveForm?: boolean } = {},
    ) => {
      if (!isCurrentOrgContext(expectedOrg)) return;
      upsertNote(updated, expectedOrg);
      if (editorSessionRef.current === expectedSessionId) {
        setEditingNoteId(updated.id);
        setEditorBaseNote(updated);
        if (!options.preserveForm) {
          setForm(formFromNote(updated));
        }
      }
    },
    [isCurrentOrgContext, upsertNote],
  );

  const syncServerNoteForListAction = useCallback(
    (updated: AdminReleaseNoteItem, sessionAtStart: number, expectedOrg: OrgRequestContext) => {
      if (!isCurrentOrgContext(expectedOrg)) return;
      upsertNote(updated, expectedOrg);
      if (editingNoteIdRef.current === updated.id && editorSessionRef.current === sessionAtStart) {
        setEditorBaseNote(updated);
        setForm(formFromNote(updated));
      }
    },
    [isCurrentOrgContext, upsertNote],
  );

  const addBusyNote = useCallback((noteId: number) => {
    setBusyNoteIds((prev) => {
      const next = new Set(prev);
      next.add(noteId);
      return next;
    });
  }, []);

  const removeBusyNote = useCallback((noteId: number) => {
    setBusyNoteIds((prev) => {
      if (!prev.has(noteId)) return prev;
      const next = new Set(prev);
      next.delete(noteId);
      return next;
    });
  }, []);

  const clearSelectedScreenshot = () => {
    setScreenshotFile(null);
    if (fileInputRef.current) fileInputRef.current.value = '';
  };

  const applyEditorTransition = (transition: PendingEditorTransition) => {
    setPendingTransition(null);
    setConfirmDeleteNoteId(null);
    advanceEditorSession();
    setScreenshotFile(null);
    setScreenshotCaption('');
    if (fileInputRef.current) fileInputRef.current.value = '';

    if (transition.type === 'close') {
      shouldScrollEditorRef.current = false;
      setEditingNoteId(null);
      setEditorBaseNote(null);
      return;
    }

    shouldScrollEditorRef.current = true;

    if (transition.type === 'new') {
      const blank = emptyForm();
      newFormBaselineRef.current = blank;
      setEditingNoteId('new');
      setEditorBaseNote(null);
      setForm(blank);
      setFeedback(null);
      return;
    }

    setEditingNoteId(transition.note.id);
    setEditorBaseNote(transition.note);
    setForm(formFromNote(transition.note));
    setFeedback(null);
  };

  const requestEditorTransition = (transition: PendingEditorTransition) => {
    if (editingNoteId !== null && hasUnsavedChanges && !isSavingCurrentSession) {
      setPendingTransition(transition);
      return;
    }
    applyEditorTransition(transition);
  };

  const startNewNote = () => {
    requestEditorTransition({ type: 'new' });
  };

  const startEditing = (note: AdminReleaseNoteItem) => {
    if (isNoteBlockedByUnsavedEdits(note.id)) {
      setFeedback({ tone: 'error', message: UNSAVED_CHANGES_MESSAGE });
      return;
    }
    requestEditorTransition({ type: 'edit', note });
  };

  const closeEditor = () => {
    requestEditorTransition({ type: 'close' });
  };

  const discardChanges = () => {
    if (editingNote) {
      setForm(formFromNote(editingNote));
      setFeedback(null);
    } else if (editingNoteId === 'new') {
      setForm(newFormBaselineRef.current);
      setFeedback(null);
    }
  };

  const handleConflictError = (
    caught: unknown,
    fallbackMessage: string,
    options: {
      orgContext: OrgRequestContext;
      sessionId?: number;
      listSessionAtStart?: number;
      defaultMessageOnStale?: boolean;
      preserveFormOnConflict?: boolean;
    },
  ) => {
    if (!isCurrentOrgContext(options.orgContext)) return;

    const isActiveSession =
      options.sessionId === undefined || editorSessionRef.current === options.sessionId;

    if (caught instanceof ApiError) {
      const code = extractErrorCode(caught);
      const isConflict = caught.status === 409 || code === 'not_published';
      if (isConflict) {
        const freshNote = extractReleaseNoteFromError(caught);
        if (freshNote) {
          if (options.sessionId !== undefined) {
            syncServerNote(freshNote, options.sessionId, options.orgContext, {
              preserveForm: options.preserveFormOnConflict,
            });
          } else if (options.listSessionAtStart !== undefined) {
            syncServerNoteForListAction(freshNote, options.listSessionAtStart, options.orgContext);
          } else {
            upsertNote(freshNote, options.orgContext);
          }
        } else {
          void loadNotes();
        }
        if (isActiveSession) {
          setFeedback({
            tone: 'error',
            message: options.preserveFormOnConflict
              ? SAVE_CONFLICT_MESSAGE
              : code === 'stale_release_note' || (options.defaultMessageOnStale && caught.status === 409)
                ? STALE_NOTE_MESSAGE
                : caught.message,
          });
        }
        return;
      }
    }

    if (isActiveSession) {
      setFeedback({
        tone: 'error',
        message: caught instanceof Error ? caught.message : fallbackMessage,
      });
    }
  };

  const handleSave = async (event: FormEvent) => {
    event.preventDefault();
    const requestSessionId = editorSessionRef.current;
    const requestOrg = orgContextRef.current;
    const targetMode = editingNoteId;
    const baseNote = editorBaseNote;

    if (targetMode !== 'new' && (typeof targetMode !== 'number' || !baseNote)) return;

    setSavingSessions((prev) => {
      const next = new Set(prev);
      next.add(requestSessionId);
      return next;
    });
    setFeedback(null);

    const payload: AdminReleaseNoteWritePayload = {
      title: form.title.trim(),
      what_changed: form.what_changed.trim(),
      why: form.why.trim(),
      where_label: form.where_label.trim() || null,
      where_path: form.where_path.trim() || null,
      who_it_affects: form.who_it_affects.trim() || null,
      audience: form.audience,
      category: form.category,
      released_on: form.released_on,
      module_switch_key: form.module_switch_key || null,
      platform_module_key: form.platform_module_key || null,
      required_capability: form.audience === 'firm_staff' ? (form.required_capability || null) : null,
      major: form.category === 'summary' ? false : form.major,
    };

    try {
      if (targetMode === 'new') {
        const response = await adminReleaseNotesApi.create(payload);
        if (!isCurrentOrgContext(requestOrg)) return;
        syncServerNote(response.release_note, requestSessionId, requestOrg);
        if (editorSessionRef.current === requestSessionId) {
          setFeedback({ tone: 'success', message: 'Draft saved. You can now attach screenshots, approve, or publish.' });
        }
      } else if (typeof targetMode === 'number' && baseNote) {
        const response = await adminReleaseNotesApi.update(targetMode, payload, baseNote.lock_version);
        if (!isCurrentOrgContext(requestOrg)) return;
        syncServerNote(response.release_note, requestSessionId, requestOrg);
        notifyReleaseNotesChanged();
        if (editorSessionRef.current === requestSessionId) {
          setFeedback({ tone: 'success', message: 'Release note saved.' });
        }
      }
    } catch (caught) {
      handleConflictError(caught, 'Could not save release note.', {
        orgContext: requestOrg,
        sessionId: requestSessionId,
        preserveFormOnConflict: true,
      });
    } finally {
      setSavingSessions((prev) => {
        if (!prev.has(requestSessionId)) return prev;
        const next = new Set(prev);
        next.delete(requestSessionId);
        return next;
      });
    }
  };

  const handleApprove = async (note: AdminReleaseNoteItem, fromEditor = false) => {
    if (isNoteBlockedByUnsavedEdits(note.id)) {
      setFeedback({ tone: 'error', message: UNSAVED_CHANGES_MESSAGE });
      return;
    }
    if (busyNoteIds.has(note.id)) return;

    const sessionAtStart = editorSessionRef.current;
    const requestOrg = orgContextRef.current;
    addBusyNote(note.id);
    setFeedback(null);
    try {
      const response = await adminReleaseNotesApi.approve(note.id, note.lock_version);
      if (!isCurrentOrgContext(requestOrg)) return;
      if (fromEditor) {
        syncServerNote(response.release_note, sessionAtStart, requestOrg);
      } else {
        syncServerNoteForListAction(response.release_note, sessionAtStart, requestOrg);
      }
      if (!fromEditor || editorSessionRef.current === sessionAtStart) {
        setFeedback({ tone: 'success', message: `Approved "${response.release_note.title}" for client portal publishing.` });
      }
    } catch (caught) {
      handleConflictError(caught, 'Could not approve release note.', {
        orgContext: requestOrg,
        sessionId: fromEditor ? sessionAtStart : undefined,
        listSessionAtStart: fromEditor ? undefined : sessionAtStart,
        defaultMessageOnStale: true,
      });
    } finally {
      removeBusyNote(note.id);
    }
  };

  const handlePublish = async (note: AdminReleaseNoteItem, fromEditor = false) => {
    if (isNoteBlockedByUnsavedEdits(note.id)) {
      setFeedback({ tone: 'error', message: UNSAVED_CHANGES_MESSAGE });
      return;
    }
    if (busyNoteIds.has(note.id)) return;

    const sessionAtStart = editorSessionRef.current;
    const requestOrg = orgContextRef.current;
    addBusyNote(note.id);
    setFeedback(null);
    try {
      const response = await adminReleaseNotesApi.publish(note.id, note.lock_version);
      if (!isCurrentOrgContext(requestOrg)) return;
      if (fromEditor) {
        syncServerNote(response.release_note, sessionAtStart, requestOrg);
      } else {
        syncServerNoteForListAction(response.release_note, sessionAtStart, requestOrg);
      }
      notifyReleaseNotesChanged();
      if (!fromEditor || editorSessionRef.current === sessionAtStart) {
        setFeedback({ tone: 'success', message: `Published "${response.release_note.title}".` });
      }
    } catch (caught) {
      handleConflictError(caught, 'Could not publish release note.', {
        orgContext: requestOrg,
        sessionId: fromEditor ? sessionAtStart : undefined,
        listSessionAtStart: fromEditor ? undefined : sessionAtStart,
      });
    } finally {
      removeBusyNote(note.id);
    }
  };

  const handleUnpublish = async (note: AdminReleaseNoteItem, fromEditor = false) => {
    if (isNoteBlockedByUnsavedEdits(note.id)) {
      setFeedback({ tone: 'error', message: UNSAVED_CHANGES_MESSAGE });
      return;
    }
    if (busyNoteIds.has(note.id)) return;

    const sessionAtStart = editorSessionRef.current;
    const requestOrg = orgContextRef.current;
    addBusyNote(note.id);
    setFeedback(null);
    try {
      const response = await adminReleaseNotesApi.unpublish(note.id, note.lock_version);
      if (!isCurrentOrgContext(requestOrg)) return;
      if (fromEditor) {
        syncServerNote(response.release_note, sessionAtStart, requestOrg);
      } else {
        syncServerNoteForListAction(response.release_note, sessionAtStart, requestOrg);
      }
      notifyReleaseNotesChanged();
      if (!fromEditor || editorSessionRef.current === sessionAtStart) {
        setFeedback({ tone: 'success', message: `Unpublished "${response.release_note.title}" and returned it to draft.` });
      }
    } catch (caught) {
      handleConflictError(caught, 'Could not unpublish release note.', {
        orgContext: requestOrg,
        sessionId: fromEditor ? sessionAtStart : undefined,
        listSessionAtStart: fromEditor ? undefined : sessionAtStart,
      });
    } finally {
      removeBusyNote(note.id);
    }
  };

  const handleDeleteDraft = async (note: AdminReleaseNoteItem) => {
    if (isNoteBlockedByUnsavedEdits(note.id)) {
      setFeedback({ tone: 'error', message: UNSAVED_CHANGES_MESSAGE });
      return;
    }
    if (busyNoteIds.has(note.id)) return;

    const sessionAtStart = editorSessionRef.current;
    const requestOrg = orgContextRef.current;
    setConfirmDeleteNoteId(null);
    addBusyNote(note.id);
    setFeedback(null);
    try {
      await adminReleaseNotesApi.destroy(note.id, note.lock_version);
      if (!isCurrentOrgContext(requestOrg)) return;
      setNotes((prev) => prev.filter((item) => item.id !== note.id));
      if (editingNoteIdRef.current === note.id && editorSessionRef.current === sessionAtStart) {
        applyEditorTransition({ type: 'close' });
      }
      setFeedback({ tone: 'success', message: `Deleted draft "${note.title}".` });
    } catch (caught) {
      handleConflictError(caught, 'Could not delete draft.', {
        orgContext: requestOrg,
        listSessionAtStart: sessionAtStart,
      });
    } finally {
      removeBusyNote(note.id);
    }
  };

  const handleUploadScreenshot = async () => {
    if (!editingNote || !screenshotFile) return;
    if (isEditorNoteDirtyOrSaving) {
      setFeedback({ tone: 'error', message: UNSAVED_CHANGES_MESSAGE });
      return;
    }
    if (!screenshotCaption.trim()) {
      setFeedback({ tone: 'error', message: 'Enter an image description before uploading a screenshot.' });
      return;
    }

    const requestSessionId = editorSessionRef.current;
    const requestOrg = orgContextRef.current;
    const targetNote = editingNote;
    const fileToUpload = screenshotFile;
    const captionToUpload = screenshotCaption.trim();

    setUploadingSessions((prev) => {
      const next = new Set(prev);
      next.add(requestSessionId);
      return next;
    });
    setFeedback(null);
    try {
      const response = await adminReleaseNotesApi.uploadScreenshot(
        targetNote.id,
        fileToUpload,
        captionToUpload,
        targetNote.lock_version,
      );
      if (!isCurrentOrgContext(requestOrg)) return;
      syncServerNote(response.release_note, requestSessionId, requestOrg);
      if (editorSessionRef.current === requestSessionId) {
        setScreenshotFile(null);
        setScreenshotCaption('');
        if (fileInputRef.current) fileInputRef.current.value = '';
        setFeedback({ tone: 'success', message: 'Private screenshot uploaded.' });
      }
    } catch (caught) {
      handleConflictError(caught, 'Could not upload screenshot.', {
        orgContext: requestOrg,
        sessionId: requestSessionId,
      });
    } finally {
      setUploadingSessions((prev) => {
        if (!prev.has(requestSessionId)) return prev;
        const next = new Set(prev);
        next.delete(requestSessionId);
        return next;
      });
    }
  };

  const handleDeleteScreenshot = async (screenshotId: number) => {
    if (!editingNote) return;
    if (isEditorNoteDirtyOrSaving) {
      setFeedback({ tone: 'error', message: UNSAVED_CHANGES_MESSAGE });
      return;
    }

    const requestSessionId = editorSessionRef.current;
    const requestOrg = orgContextRef.current;
    const targetNote = editingNote;

    setUploadingSessions((prev) => {
      const next = new Set(prev);
      next.add(requestSessionId);
      return next;
    });
    setFeedback(null);
    try {
      const response = await adminReleaseNotesApi.deleteScreenshot(
        targetNote.id,
        screenshotId,
        targetNote.lock_version,
      );
      if (!isCurrentOrgContext(requestOrg)) return;
      syncServerNote(response.release_note, requestSessionId, requestOrg);
      if (editorSessionRef.current === requestSessionId) {
        setFeedback({ tone: 'success', message: 'Screenshot removed.' });
      }
    } catch (caught) {
      handleConflictError(caught, 'Could not remove screenshot.', {
        orgContext: requestOrg,
        sessionId: requestSessionId,
      });
    } finally {
      setUploadingSessions((prev) => {
        if (!prev.has(requestSessionId)) return prev;
        const next = new Set(prev);
        next.delete(requestSessionId);
        return next;
      });
    }
  };

  const resolvedPreviewWherePath = resolveReleaseNotePath(form.where_path.trim() || null, activeCompanyId);
  const wherePreviewHint = useMemo(() => {
    const label = form.where_label.trim();
    const rawPath = form.where_path.trim();
    if (!label || resolvedPreviewWherePath) return null;
    if (!rawPath) {
      return 'Add a Where path (starting with /) to show the Take me there button in the preview.';
    }
    if (rawPath.includes(':companyId') && !activeCompanyId) {
      return 'Select a client company to preview links that use :companyId.';
    }
    return 'Where path must start with / (for example /pay-periods) to show the Take me there button.';
  }, [activeCompanyId, form.where_label, form.where_path, resolvedPreviewWherePath]);

  const previewNote: ReleaseNoteItem = useMemo(
    () => ({
      id: editingNote?.id ?? 0,
      title: form.title.trim(),
      what_changed: form.what_changed.trim(),
      why: form.why.trim(),
      where_label: form.where_label.trim() || null,
      where_path: resolvedPreviewWherePath,
      who_it_affects: resolveReleaseNoteWhoItAffects(form, gateOptions),
      audience: form.audience,
      category: form.category,
      released_on: form.released_on || todayIsoDate(),
      published_at: editingNote?.published_at ?? null,
      major: form.category === 'summary' ? false : form.major,
      unread: false,
      screenshots: editingNote?.screenshots ?? [],
    }),
    [editingNote, form, gateOptions, resolvedPreviewWherePath],
  );

  const isEditingPublishedClientAsOrgAdmin =
    Boolean(editingNote && editingNote.audience === 'client_portal' && editingNote.status === 'published' && !canApprove);

  const editorNeedsClientApproval = Boolean(
    editingNote && editingNote.audience === 'client_portal' && !editingNote.approved_at,
  );
  const saveDisabled =
    isSavingCurrentSession ||
    isEditingPublishedClientAsOrgAdmin ||
    (editingNote !== null && !hasUnsavedChanges);

  return (
    <div>
      <Header
        organizationWide
        title="Release Notes"
        description="Write, preview, approve, and publish updates for firm staff and client portal users."
        mobileSticky={false}
        actions={
          <Button
            type="button"
            onClick={startNewNote}
            className="min-h-11 gap-2 px-4 text-[15px] sm:min-h-11"
          >
            <Plus className="h-4 w-4" aria-hidden="true" />
            New release note
          </Button>
        }
      />

      <div className="mx-auto max-w-6xl space-y-6 p-4 sm:p-6 lg:p-8">
        {feedback && (
          <ActionFeedback tone={feedback.tone} message={feedback.message} />
        )}

        {loadError && (
          <Alert tone="error" className="space-y-3 p-5 text-[15px] leading-6">
            <div>
              <p className="font-semibold text-danger-950">
                We couldn&apos;t load release notes right now.
              </p>
              <p className="mt-1 text-danger-900">{loadError}</p>
            </div>
            <div>
              <Button
                type="button"
                variant="outline"
                onClick={() => void loadNotes()}
                className="min-h-11 bg-white px-5 text-[15px] sm:min-h-11"
              >
                Try again
              </Button>
            </div>
          </Alert>
        )}

        {editingNoteId !== null && (
          <section
            ref={editorSectionRef}
            aria-label="Release note editor and preview"
            className="grid scroll-mt-24 items-start gap-6 lg:grid-cols-2 lg:scroll-mt-40"
          >
            <form
              onSubmit={(event) => void handleSave(event)}
              className="space-y-5 rounded-xl border border-neutral-200 bg-white p-5 sm:p-6"
            >
              <div className="flex flex-wrap items-center justify-between gap-3 border-b border-neutral-100 pb-4">
                <div>
                  <h2 className="font-display text-xl font-bold text-neutral-950">
                    {editingNoteId === 'new' ? 'New release note' : 'Edit release note'}
                  </h2>
                  {editingNote && (
                    <p className="mt-1 text-[15px] text-neutral-600">
                      Status: <span className="font-semibold text-neutral-900">{STATUS_BADGE_STYLES[editingNote.status].label}</span>
                      {editingNote.approved_by_name && (
                        <> · Approved by {editingNote.approved_by_name}</>
                      )}
                    </p>
                  )}
                </div>
                <div className="flex flex-wrap items-center gap-2">
                  <a
                    href="#release-note-live-preview"
                    className="inline-flex min-h-11 items-center rounded-full px-3 text-[15px] font-semibold text-primary-800 hover:bg-primary-50 hover:underline lg:hidden"
                  >
                    Jump to preview
                  </a>
                  <Button
                    type="button"
                    variant="outline"
                    onClick={closeEditor}
                    className="min-h-11 px-4 text-[15px] sm:min-h-11"
                  >
                    Close editor
                  </Button>
                </div>
              </div>

              {isEditingPublishedClientAsOrgAdmin && (
                <Alert tone="info" className="text-[15px] leading-6">
                  Only super admins can edit a published client-facing note. Unpublish it first to edit as a draft.
                </Alert>
              )}

              <div className="space-y-1.5">
                <label htmlFor="rn-title" className="block text-[15px] font-semibold text-neutral-900">
                  Title
                </label>
                <Input
                  id="rn-title"
                  type="text"
                  required
                  maxLength={200}
                  value={form.title}
                  onChange={(e) => setForm((prev) => ({ ...prev, title: e.target.value }))}
                  placeholder="Clear headline"
                  className="h-11 text-base sm:text-base"
                />
              </div>

              <div className="grid gap-4 sm:grid-cols-3">
                <div className="space-y-1.5">
                  <label htmlFor="rn-audience" className="block text-[15px] font-semibold text-neutral-900">
                    Audience
                  </label>
                  <Select
                    id="rn-audience"
                    value={form.audience}
                    disabled={editingNote?.status === 'published'}
                    onChange={(e) =>
                      setForm((prev) => ({
                        ...prev,
                        audience: e.target.value as Exclude<ReleaseNoteAudience, 'employee'>,
                        required_capability: e.target.value === 'client_portal' ? '' : prev.required_capability,
                      }))
                    }
                    className="h-11 pr-9 text-[15px] sm:text-[15px]"
                  >
                    <option value="firm_staff">Firm staff</option>
                    <option value="client_portal">Client portal</option>
                  </Select>
                </div>

                <div className="space-y-1.5">
                  <label htmlFor="rn-category" className="block text-[15px] font-semibold text-neutral-900">
                    Category
                  </label>
                  <Select
                    id="rn-category"
                    value={form.category}
                    onChange={(e) => {
                      const nextCategory = e.target.value as ReleaseNoteCategory;
                      setForm((prev) => ({
                        ...prev,
                        category: nextCategory,
                        major: nextCategory === 'summary' ? false : prev.major,
                      }));
                    }}
                    className="h-11 pr-9 text-[15px] sm:text-[15px]"
                  >
                    <option value="new">New</option>
                    <option value="changed">Changed</option>
                    <option value="fixed">Fixed</option>
                    <option value="moved">Moved</option>
                    <option value="summary">Earlier changes summary</option>
                  </Select>
                </div>

                <div className="space-y-1.5">
                  <label htmlFor="rn-released-on" className="block text-[15px] font-semibold text-neutral-900">
                    Release date
                  </label>
                  <Input
                    id="rn-released-on"
                    type="date"
                    required
                    value={form.released_on}
                    onChange={(e) => setForm((prev) => ({ ...prev, released_on: e.target.value }))}
                    className="h-11 text-[15px] sm:text-[15px]"
                  />
                </div>
              </div>

              {form.audience === 'client_portal' && (
                <Alert tone="warning" className="text-[15px] leading-6">
                  Client portal updates stay in draft until a super admin approves them. Editing an approved draft resets it to draft for re-approval.
                </Alert>
              )}

              <div className="space-y-1.5">
                <label htmlFor="rn-what-changed" className="block text-[15px] font-semibold text-neutral-900">
                  What changed
                </label>
                <Textarea
                  id="rn-what-changed"
                  required
                  rows={4}
                  value={form.what_changed}
                  onChange={(e) => setForm((prev) => ({ ...prev, what_changed: e.target.value }))}
                  placeholder="Describe what people will notice."
                  className="text-base leading-6 sm:text-base"
                />
              </div>

              <div className="space-y-1.5">
                <label htmlFor="rn-why" className="block text-[15px] font-semibold text-neutral-900">
                  Why
                </label>
                <Textarea
                  id="rn-why"
                  required
                  rows={3}
                  value={form.why}
                  onChange={(e) => setForm((prev) => ({ ...prev, why: e.target.value }))}
                  placeholder="Explain why this helps or what problem it solves."
                  className="text-base leading-6 sm:text-base"
                />
              </div>

              <div className="space-y-2">
                <div className="grid gap-4 sm:grid-cols-2">
                  <div className="space-y-1.5">
                    <label htmlFor="rn-where-label" className="block text-[15px] font-semibold text-neutral-900">
                      Where label (optional)
                    </label>
                    <Input
                      id="rn-where-label"
                      type="text"
                      maxLength={120}
                      value={form.where_label}
                      onChange={(e) => setForm((prev) => ({ ...prev, where_label: e.target.value }))}
                      placeholder="e.g. Pay Periods"
                      className="h-11 text-[15px] sm:text-[15px]"
                    />
                  </div>

                  <div className="space-y-1.5">
                    <label htmlFor="rn-where-path" className="block text-[15px] font-semibold text-neutral-900">
                      Where path (optional)
                    </label>
                    <Input
                      id="rn-where-path"
                      type="text"
                      maxLength={300}
                      value={form.where_path}
                      onChange={(e) => setForm((prev) => ({ ...prev, where_path: e.target.value }))}
                      placeholder="e.g. /pay-periods or /companies/:companyId/policies"
                      className="h-11 text-[15px] sm:text-[15px]"
                    />
                  </div>
                </div>
                {wherePreviewHint && (
                  <p className="text-[15px] leading-6 text-warning-900">{wherePreviewHint}</p>
                )}
              </div>

              <div className="space-y-1.5">
                <label htmlFor="rn-who-it-affects" className="block text-[15px] font-semibold text-neutral-900">
                  Who it affects (optional custom label)
                </label>
                <Input
                  id="rn-who-it-affects"
                  type="text"
                  maxLength={200}
                  value={form.who_it_affects}
                  onChange={(e) => setForm((prev) => ({ ...prev, who_it_affects: e.target.value }))}
                  placeholder="Leave blank to describe audience and selected gate automatically"
                  className="h-11 text-[15px] sm:text-[15px]"
                />
              </div>

              <fieldset className="space-y-4 rounded-xl border border-neutral-200 bg-neutral-50 p-4">
                <legend className="px-1 text-[15px] font-semibold text-neutral-900">
                  Optional visibility gates
                </legend>
                <p className="text-[15px] leading-6 text-neutral-700">
                  Only people whose workspace has these switches, modules, or permissions will see this update.
                </p>

                <div className="space-y-1.5">
                  <label htmlFor="rn-module-switch" className="block text-[15px] font-medium text-neutral-900">
                    Feature switch
                  </label>
                  <Select
                    id="rn-module-switch"
                    value={form.module_switch_key}
                    onChange={(e) => setForm((prev) => ({ ...prev, module_switch_key: e.target.value }))}
                    className="h-11 pr-9 text-[15px] sm:text-[15px]"
                  >
                    <option value="">No feature switch gate</option>
                    {gateOptions.module_switch_keys.map((option) => (
                      <option key={option.key} value={option.key}>
                        {option.label}
                      </option>
                    ))}
                  </Select>
                </div>

                <div className="space-y-1.5">
                  <label htmlFor="rn-platform-module" className="block text-[15px] font-medium text-neutral-900">
                    Platform module
                  </label>
                  <Select
                    id="rn-platform-module"
                    value={form.platform_module_key}
                    onChange={(e) => setForm((prev) => ({ ...prev, platform_module_key: e.target.value }))}
                    className="h-11 pr-9 text-[15px] sm:text-[15px]"
                  >
                    <option value="">No platform module gate</option>
                    {gateOptions.platform_module_keys.map((option) => (
                      <option key={option.key} value={option.key}>
                        {option.label}
                      </option>
                    ))}
                  </Select>
                </div>

                {form.audience === 'firm_staff' && (
                  <div className="space-y-1.5">
                    <label htmlFor="rn-capability" className="block text-[15px] font-medium text-neutral-900">
                      Staff capability
                    </label>
                    <Select
                      id="rn-capability"
                      value={form.required_capability}
                      onChange={(e) => setForm((prev) => ({ ...prev, required_capability: e.target.value }))}
                      className="h-11 pr-9 text-[15px] sm:text-[15px]"
                    >
                      <option value="">Any firm staff member</option>
                      {gateOptions.required_capabilities.map((option) => (
                        <option key={option.key} value={option.key}>
                          {option.label}
                        </option>
                      ))}
                    </Select>
                  </div>
                )}
              </fieldset>

              <label className="flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 px-4 py-3">
                <input
                  type="checkbox"
                  checked={form.category === 'summary' ? false : form.major}
                  disabled={form.category === 'summary'}
                  onChange={(e) => setForm((prev) => ({ ...prev, major: e.target.checked }))}
                  className="mt-1 h-5 w-5 shrink-0 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
                />
                <span className="text-[15px] leading-6 text-neutral-800">
                  <span className="font-semibold text-neutral-900">Major update</span> — show a one-time top banner until each person opens or dismisses it.
                </span>
              </label>

              {/* Save / Discard controls — kept separate from publishing workflow so buttons never shift */}
              <div className="space-y-4 border-t border-neutral-200 pt-4">
                <div className="space-y-2.5">
                  <div className="flex flex-wrap items-center gap-3">
                    <Button
                      type="submit"
                      disabled={saveDisabled}
                      className="min-h-11 px-5 text-[15px] sm:min-h-11"
                    >
                      {isSavingCurrentSession ? 'Saving…' : editingNoteId === 'new' ? 'Create draft' : 'Save changes'}
                    </Button>

                    {hasUnsavedChanges && (
                      <Button
                        type="button"
                        variant="outline"
                        disabled={isSavingCurrentSession}
                        onClick={discardChanges}
                        className="min-h-11 px-4 text-[15px] sm:min-h-11"
                      >
                        Discard changes
                      </Button>
                    )}
                  </div>

                  {isEditorNoteDirtyOrSaving ? (
                    <p role="status" className="text-[15px] font-medium text-warning-900">
                      {UNSAVED_CHANGES_MESSAGE}
                    </p>
                  ) : editingNote ? (
                    <p className="text-[15px] text-neutral-600">
                      All edits saved.
                    </p>
                  ) : null}
                </div>

                {/* Publishing workflow controls */}
                {editingNote && (
                  <div
                    data-testid="editor-workflow-actions"
                    className="space-y-2.5 rounded-xl border border-neutral-200 bg-neutral-50 p-4"
                  >
                    <p className="text-[15px] font-semibold text-neutral-900">
                      Publishing workflow
                    </p>

                    {editorNeedsClientApproval && (
                      <p className="text-[15px] leading-6 text-warning-900">
                        {canApprove
                          ? 'Approve this client note before publishing.'
                          : 'Super admin approval is required before publishing a client portal note.'}
                      </p>
                    )}

                    <div className="flex flex-wrap items-center gap-3">
                      {editorNeedsClientApproval && canApprove && (
                        <Button
                          type="button"
                          variant="primary"
                          disabled={busyNoteIds.has(editingNote.id) || isEditorNoteDirtyOrSaving}
                          title={isEditorNoteDirtyOrSaving ? UNSAVED_CHANGES_MESSAGE : undefined}
                          onClick={() => void handleApprove(editingNote, true)}
                          className="min-h-11 gap-2 px-4 text-[15px] sm:min-h-11"
                        >
                          <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                          Approve for clients
                        </Button>
                      )}

                      {editingNote.status !== 'published' && (
                        <Button
                          type="button"
                          variant={editorNeedsClientApproval ? 'outline' : 'primary'}
                          disabled={
                            busyNoteIds.has(editingNote.id) ||
                            isEditorNoteDirtyOrSaving ||
                            editorNeedsClientApproval
                          }
                          title={
                            isEditorNoteDirtyOrSaving
                              ? UNSAVED_CHANGES_MESSAGE
                              : editorNeedsClientApproval
                                ? 'Super admin approval is required before publishing a client portal note.'
                                : undefined
                          }
                          onClick={() => void handlePublish(editingNote, true)}
                          className="min-h-11 gap-2 px-4 text-[15px] sm:min-h-11"
                        >
                          <Send className="h-4 w-4" aria-hidden="true" />
                          Publish
                        </Button>
                      )}

                      {editingNote.status === 'published' && (
                        <Button
                          type="button"
                          variant="outline"
                          disabled={busyNoteIds.has(editingNote.id) || isEditorNoteDirtyOrSaving}
                          title={isEditorNoteDirtyOrSaving ? UNSAVED_CHANGES_MESSAGE : undefined}
                          onClick={() => void handleUnpublish(editingNote, true)}
                          className="min-h-11 gap-2 bg-white px-4 text-[15px] sm:min-h-11"
                        >
                          <EyeOff className="h-4 w-4" aria-hidden="true" />
                          Unpublish
                        </Button>
                      )}
                    </div>
                  </div>
                )}
              </div>

              {editingNoteId === 'new' && (
                <div className="rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-3.5">
                  <h3 className="text-base font-semibold text-neutral-900">Private screenshots</h3>
                  <p className="mt-1 text-[15px] leading-6 text-neutral-600">
                    Save this draft first to attach screenshots.
                  </p>
                </div>
              )}

              {editingNote && (
                <div className="space-y-4 border-t border-neutral-200 pt-5">
                  <div>
                    <h3 className="text-base font-semibold text-neutral-950">Private screenshots</h3>
                    <p className="mt-1 text-[15px] leading-6 text-neutral-700">
                      Use screenshots from the demo company only. Images are stored privately and served only to signed-in users who can view this note.
                    </p>
                  </div>

                  {editingNote.screenshots.length > 0 && (
                    <ul className="space-y-2.5">
                      {editingNote.screenshots.map((shot) => (
                        <li
                          key={shot.id}
                          className="flex flex-wrap items-center justify-between gap-3 rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-3"
                        >
                          <div className="min-w-0 flex-1">
                            <p className="text-[15px] font-medium text-neutral-900">{shot.caption}</p>
                            <p className="text-[15px] text-neutral-600">
                              {shot.original_filename || 'Screenshot'}
                              {shot.byte_size ? ` · ${Math.max(1, Math.round(shot.byte_size / 1024))} KB` : ''}
                            </p>
                          </div>
                          <Button
                            type="button"
                            variant="outline"
                            disabled={
                              isUploadingCurrentSession ||
                              isEditingPublishedClientAsOrgAdmin ||
                              isEditorNoteDirtyOrSaving
                            }
                            title={isEditorNoteDirtyOrSaving ? UNSAVED_CHANGES_MESSAGE : undefined}
                            onClick={() => void handleDeleteScreenshot(shot.id)}
                            className="min-h-11 gap-1.5 bg-white px-3.5 text-[15px] sm:min-h-11"
                          >
                            <Trash2 className="h-4 w-4" aria-hidden="true" />
                            Remove
                          </Button>
                        </li>
                      ))}
                    </ul>
                  )}

                  <div className="space-y-4 rounded-xl border border-neutral-200 p-4">
                    <div>
                      <p className="text-[15px] font-medium text-neutral-900">
                        Screenshot image (PNG, JPEG, or WebP, up to 5 MB)
                      </p>
                      <div className="mt-2 flex flex-wrap items-center gap-3">
                        <label
                          htmlFor="rn-screenshot-file"
                          className={`inline-flex min-h-11 cursor-pointer items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 py-2 text-[15px] font-semibold text-neutral-800 transition hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-800 focus-within:ring-2 focus-within:ring-primary-300 focus-within:ring-offset-2 ${
                            isUploadingCurrentSession || isEditingPublishedClientAsOrgAdmin
                              ? 'pointer-events-none opacity-60'
                              : ''
                          }`}
                        >
                          <ImagePlus className="h-4 w-4" aria-hidden="true" />
                          <span>{screenshotFile ? 'Change image' : 'Choose image'}</span>
                          <span className="sr-only"> — Screenshot image</span>
                          <input
                            key={`screenshot-file-${editorSessionId}`}
                            ref={fileInputRef}
                            id="rn-screenshot-file"
                            type="file"
                            accept="image/png,image/jpeg,image/webp"
                            disabled={isUploadingCurrentSession || isEditingPublishedClientAsOrgAdmin}
                            onChange={(e) => setScreenshotFile(e.target.files?.[0] ?? null)}
                            className="sr-only"
                          />
                        </label>
                        {screenshotFile && (
                          <Button
                            type="button"
                            variant="outline"
                            disabled={isUploadingCurrentSession || isEditingPublishedClientAsOrgAdmin}
                            onClick={clearSelectedScreenshot}
                            className="min-h-11 px-4 text-[15px] sm:min-h-11"
                          >
                            Clear selection
                          </Button>
                        )}
                      </div>

                      {screenshotFile && (
                        <div className="mt-3 flex items-center gap-3 rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                          {screenshotPreviewUrl && (
                            <img
                              src={screenshotPreviewUrl}
                              alt="Selected screenshot preview"
                              className="h-16 w-24 shrink-0 rounded-lg border border-neutral-200 bg-white object-contain"
                            />
                          )}
                          <div className="min-w-0 flex-1">
                            <p className="truncate text-[15px] font-medium text-neutral-900">{screenshotFile.name}</p>
                            <p className="text-[15px] text-neutral-600">
                              {Math.max(1, Math.round(screenshotFile.size / 1024))} KB · Ready to upload
                            </p>
                          </div>
                        </div>
                      )}
                    </div>

                    <div className="space-y-1.5">
                      <label htmlFor="rn-screenshot-caption" className="block text-[15px] font-medium text-neutral-900">
                        Image description (required)
                      </label>
                      <Input
                        id="rn-screenshot-caption"
                        type="text"
                        maxLength={300}
                        disabled={isUploadingCurrentSession || isEditingPublishedClientAsOrgAdmin}
                        value={screenshotCaption}
                        onChange={(e) => setScreenshotCaption(e.target.value)}
                        placeholder="Describe what the screenshot shows"
                        className="h-11 text-[15px] sm:text-[15px]"
                      />
                      <p className="text-[15px] leading-6 text-neutral-600">
                        Shown below the image and read aloud by screen readers.
                      </p>
                    </div>

                    {isEditorNoteDirtyOrSaving && (
                      <p className="text-[15px] font-medium text-warning-900">
                        Save or discard your text edits first before uploading or removing screenshots.
                      </p>
                    )}

                    <Button
                      type="button"
                      variant="outline"
                      disabled={
                        isUploadingCurrentSession ||
                        !screenshotFile ||
                        !screenshotCaption.trim() ||
                        isEditingPublishedClientAsOrgAdmin ||
                        isEditorNoteDirtyOrSaving
                      }
                      title={isEditorNoteDirtyOrSaving ? UNSAVED_CHANGES_MESSAGE : undefined}
                      onClick={() => void handleUploadScreenshot()}
                      className="min-h-11 gap-2 px-4 text-[15px] sm:min-h-11"
                    >
                      <ImagePlus className="h-4 w-4" aria-hidden="true" />
                      {isUploadingCurrentSession ? 'Uploading…' : 'Upload screenshot'}
                    </Button>
                  </div>
                </div>
              )}
            </form>

            <div
              id="release-note-live-preview"
              className="scroll-mt-24 space-y-4 lg:sticky lg:top-40 lg:max-h-[calc(100dvh-11rem)] lg:self-start lg:overflow-y-auto"
            >
              <div>
                <h2 className="font-display text-xl font-bold text-neutral-950">Live preview</h2>
                <p className="mt-1 text-[15px] text-neutral-700">
                  {form.category === 'summary'
                    ? "Renders with the exact same Earlier changes summary shown on the What's new page."
                    : "Renders with the exact same card shown on the What's new page."}
                </p>
              </div>

              {previewNote.major && (
                <div className="space-y-2">
                  <p className="text-[15px] font-semibold text-neutral-700">Top banner preview</p>
                  <div className="overflow-hidden rounded-xl border border-warning-200">
                    <MajorReleaseBannerContent
                      note={previewNote}
                      previewOnly
                      className="border-b-0"
                    />
                  </div>
                </div>
              )}

              {form.category === 'summary' ? (
                <Card className="overflow-hidden">
                  <EarlierChangeSummaryItem
                    note={previewNote}
                    activeCompanyId={activeCompanyId}
                    highlighted
                    previewOnly
                    screenshotCompanyScope={null}
                  />
                </Card>
              ) : (
                <ReleaseNoteCard
                  note={previewNote}
                  activeCompanyId={activeCompanyId}
                  previewOnly
                  screenshotCompanyScope={null}
                />
              )}
            </div>
          </section>
        )}

        <section aria-label="Release notes list" className="space-y-4">
          <div className="flex flex-col gap-3 sm:flex-row sm:flex-wrap sm:items-center sm:justify-between">
            <div className="relative w-fit max-w-full rounded-xl border border-neutral-200 bg-neutral-100">
              <div
                ref={statusFilterRef}
                role="group"
                aria-label="Filter by status"
                data-scroll-row
                onScroll={updateStatusFilterFade}
                className="flex flex-nowrap overflow-x-auto rounded-xl p-1"
              >
                {(['all', 'draft', 'approved', 'published'] as StatusFilter[]).map((status) => (
                  <button
                    key={status}
                    type="button"
                    aria-pressed={statusFilter === status}
                    onClick={() => setStatusFilter(status)}
                    className={`min-h-11 shrink-0 whitespace-nowrap rounded-lg px-2.5 py-2 text-[15px] font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:px-3.5 ${
                      statusFilter === status
                        ? 'bg-white text-neutral-950 shadow-xs'
                        : 'text-neutral-700 hover:text-neutral-950'
                    }`}
                  >
                    {status === 'all' ? 'All' : STATUS_BADGE_STYLES[status].label} ({statusCounts[status]})
                  </button>
                ))}
              </div>
              {showStatusFilterFade && (
                <div
                  aria-hidden="true"
                  data-testid="status-filter-scroll-fade"
                  className="pointer-events-none absolute inset-y-1 right-1 w-10 rounded-r-lg bg-gradient-to-l from-neutral-100 via-neutral-100/85 to-transparent"
                />
              )}
            </div>

            <div className="flex items-center gap-2">
              <label htmlFor="rn-audience-filter" className="text-[15px] font-medium text-neutral-700">
                Audience
              </label>
              <Select
                id="rn-audience-filter"
                value={audienceFilter}
                onChange={(e) => setAudienceFilter(e.target.value as AudienceFilter)}
                className="h-11 w-auto pr-9 text-[15px] sm:text-[15px]"
              >
                <option value="all">All audiences</option>
                <option value="firm_staff">Firm staff</option>
                <option value="client_portal">Client portal</option>
              </Select>
            </div>
          </div>

          {loading ? (
            <div className="rounded-xl border border-neutral-200 bg-white p-8 text-center">
              <p className="text-base text-neutral-700">Loading release notes…</p>
            </div>
          ) : filteredNotes.length === 0 ? (
            !loadError && hasLoadedSuccessfully ? (
              <div className="rounded-xl border border-neutral-200 bg-white p-8 text-center">
                <p className="text-base text-neutral-700">No release notes match the current filter.</p>
              </div>
            ) : null
          ) : (
            <div className="space-y-4">
              {filteredNotes.map((note) => {
                const statusBadge = STATUS_BADGE_STYLES[note.status];
                const isBusy = busyNoteIds.has(note.id);
                const needsClientApproval = note.audience === 'client_portal' && !note.approved_at;
                const blockedByUnsavedEdits = isNoteBlockedByUnsavedEdits(note.id);
                const isBeingEdited = editingNoteId === note.id;
                const isConfirmingDelete = confirmDeleteNoteId === note.id;

                return (
                  <article
                    key={note.id}
                    data-testid={`admin-release-note-${note.id}`}
                    className={`rounded-xl border p-5 transition-colors ${
                      isBeingEdited
                        ? 'border-primary-300 bg-primary-50/30 ring-1 ring-primary-200/70'
                        : 'border-neutral-200 bg-white'
                    }`}
                  >
                    <div className="flex flex-col gap-4 lg:flex-row lg:items-start lg:justify-between">
                      <div className="min-w-0 flex-1 space-y-2">
                        <div className="flex flex-wrap items-center gap-2">
                          <span
                            className={`inline-flex items-center rounded-full px-3 py-0.5 text-[15px] font-semibold ${statusBadge.className}`}
                          >
                            {statusBadge.label}
                          </span>
                          <span className="inline-flex items-center rounded-full bg-neutral-100 px-3 py-0.5 text-[15px] font-medium text-neutral-800">
                            {AUDIENCE_LABELS[note.audience]}
                          </span>
                          {note.major && (
                            <span className="inline-flex items-center rounded-full bg-primary-50 px-3 py-0.5 text-[15px] font-semibold text-primary-800 ring-1 ring-inset ring-primary-200/80">
                              Major
                            </span>
                          )}
                          <time dateTime={note.released_on} className="text-[15px] text-neutral-600">
                            {formatReleaseDate(note.released_on)}
                          </time>
                        </div>

                        <h3 className="font-display text-lg font-bold text-neutral-950">
                          {note.title}
                        </h3>

                        <p className="max-w-[68ch] text-[15px] leading-6 text-neutral-700">
                          {note.what_changed}
                        </p>

                        <p className="text-[15px] text-neutral-600">
                          Affects: {formatReleaseNoteWhoItAffects(note.resolved_who_it_affects)}
                          {note.screenshots.length > 0 && ` · ${note.screenshots.length} screenshot${note.screenshots.length === 1 ? '' : 's'}`}
                          {note.approved_by_name && ` · Approved by ${note.approved_by_name}`}
                          {note.external_key && (
                            <span className="text-neutral-500"> · Key: {note.external_key}</span>
                          )}
                        </p>

                        {needsClientApproval && !blockedByUnsavedEdits && (
                          <p className="text-[15px] font-medium text-warning-900">
                            {canApprove
                              ? 'Approve this client note before publishing.'
                              : 'Needs super admin approval before publishing.'}
                          </p>
                        )}

                        {blockedByUnsavedEdits && (
                          <p className="text-[15px] font-medium text-warning-900">
                            {UNSAVED_CHANGES_MESSAGE}
                          </p>
                        )}
                      </div>

                      <div className="flex shrink-0 flex-wrap items-center gap-2 lg:justify-end">
                        <Button
                          type="button"
                          variant="outline"
                          disabled={blockedByUnsavedEdits}
                          title={blockedByUnsavedEdits ? UNSAVED_CHANGES_MESSAGE : undefined}
                          onClick={() => startEditing(note)}
                          className="min-h-11 gap-1.5 bg-white px-3.5 text-[15px] sm:min-h-11"
                        >
                          <Pencil className="h-4 w-4" aria-hidden="true" />
                          Edit
                        </Button>

                        {needsClientApproval && canApprove && (
                          <Button
                            type="button"
                            variant="primary"
                            disabled={isBusy || blockedByUnsavedEdits}
                            title={blockedByUnsavedEdits ? UNSAVED_CHANGES_MESSAGE : undefined}
                            onClick={() => void handleApprove(note)}
                            className="min-h-11 gap-1.5 px-3.5 text-[15px] sm:min-h-11"
                          >
                            <CheckCircle2 className="h-4 w-4" aria-hidden="true" />
                            Approve
                          </Button>
                        )}

                        {note.status !== 'published' && (
                          <Button
                            type="button"
                            variant={needsClientApproval ? 'outline' : 'primary'}
                            disabled={isBusy || needsClientApproval || blockedByUnsavedEdits}
                            title={
                              blockedByUnsavedEdits
                                ? UNSAVED_CHANGES_MESSAGE
                                : needsClientApproval
                                  ? 'Super admin approval is required before publishing a client portal note.'
                                  : undefined
                            }
                            onClick={() => void handlePublish(note)}
                            className="min-h-11 gap-1.5 px-3.5 text-[15px] sm:min-h-11"
                          >
                            <Send className="h-4 w-4" aria-hidden="true" />
                            Publish
                          </Button>
                        )}

                        {note.status === 'published' && (
                          <Button
                            type="button"
                            variant="outline"
                            disabled={isBusy || blockedByUnsavedEdits}
                            title={blockedByUnsavedEdits ? UNSAVED_CHANGES_MESSAGE : undefined}
                            onClick={() => void handleUnpublish(note)}
                            className="min-h-11 gap-1.5 bg-white px-3.5 text-[15px] sm:min-h-11"
                          >
                            <EyeOff className="h-4 w-4" aria-hidden="true" />
                            Unpublish
                          </Button>
                        )}

                        {note.status === 'draft' && !isConfirmingDelete && (
                          <Button
                            ref={(el) => {
                              if (el) {
                                deleteButtonRefs.current.set(note.id, el);
                              } else {
                                deleteButtonRefs.current.delete(note.id);
                              }
                            }}
                            type="button"
                            variant="outline"
                            disabled={isBusy || blockedByUnsavedEdits}
                            title={blockedByUnsavedEdits ? UNSAVED_CHANGES_MESSAGE : undefined}
                            onClick={() => setConfirmDeleteNoteId(note.id)}
                            className="min-h-11 gap-1.5 bg-white px-3.5 text-[15px] sm:min-h-11"
                          >
                            <Trash2 className="h-4 w-4" aria-hidden="true" />
                            Delete
                          </Button>
                        )}
                      </div>
                    </div>

                    {note.status === 'draft' && isConfirmingDelete && (
                      <div
                        role="group"
                        aria-label={`Confirm deleting ${note.title}`}
                        className="mt-4 flex flex-wrap items-center justify-between gap-3 rounded-xl border border-danger-200 bg-danger-50 px-4 py-3"
                      >
                        <p role="status" aria-live="polite" className="text-[15px] font-medium text-danger-950">
                          Delete this draft permanently?
                        </p>
                        <div className="flex flex-wrap items-center gap-2">
                          <Button
                            ref={cancelDeleteButtonRef}
                            type="button"
                            variant="outline"
                            disabled={isBusy}
                            onClick={() => cancelDeleteConfirmation(note.id)}
                            className="min-h-11 bg-white px-4 text-[15px] sm:min-h-11"
                          >
                            Cancel
                          </Button>
                          <Button
                            type="button"
                            variant="danger"
                            disabled={isBusy || blockedByUnsavedEdits}
                            onClick={() => void handleDeleteDraft(note)}
                            className="min-h-11 px-4 text-[15px] sm:min-h-11"
                          >
                            Confirm delete
                          </Button>
                        </div>
                      </div>
                    )}
                  </article>
                );
              })}
            </div>
          )}
        </section>
      </div>

      <Dialog open={pendingTransition !== null} onOpenChange={(open) => { if (!open) setPendingTransition(null); }}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle className="font-display text-xl text-neutral-950">
              Discard unsaved changes?
            </DialogTitle>
            <DialogDescription className="pt-1 text-[15px] leading-6 text-neutral-700">
              You have unsaved edits in this release note. If you continue without saving, those changes will be lost.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter className="gap-2">
            <Button
              type="button"
              variant="outline"
              onClick={() => setPendingTransition(null)}
              className="min-h-11 px-4 text-[15px] sm:min-h-11"
            >
              Keep editing
            </Button>
            <Button
              type="button"
              variant="danger"
              onClick={() => { if (pendingTransition) applyEditorTransition(pendingTransition); }}
              className="min-h-11 px-4 text-[15px] sm:min-h-11"
            >
              Discard and continue
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
