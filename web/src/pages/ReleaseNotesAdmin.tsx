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
import { Button } from '@/components/ui/button';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { ReleaseNoteCard } from '@/components/release-notes/ReleaseNoteCard';
import { useCompany } from '@/contexts/CompanyContext';
import { ApiError } from '@/services/api';
import {
  adminReleaseNotesApi,
  formatReleaseDate,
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
    className: 'border-neutral-300 bg-neutral-100 text-neutral-800',
  },
  approved: {
    label: 'Approved',
    className: 'border-amber-200 bg-amber-50 text-amber-900',
  },
  published: {
    label: 'Published',
    className: 'border-emerald-200 bg-emerald-50 text-emerald-900',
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

  const [screenshotFile, setScreenshotFile] = useState<File | null>(null);
  const [screenshotCaption, setScreenshotCaption] = useState('');
  const fileInputRef = useRef<HTMLInputElement | null>(null);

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

  const startNewNote = () => {
    advanceEditorSession();
    const blank = emptyForm();
    newFormBaselineRef.current = blank;
    setEditingNoteId('new');
    setEditorBaseNote(null);
    setForm(blank);
    setScreenshotFile(null);
    setScreenshotCaption('');
    if (fileInputRef.current) fileInputRef.current.value = '';
    setFeedback(null);
  };

  const startEditing = (note: AdminReleaseNoteItem) => {
    if (isNoteBlockedByUnsavedEdits(note.id)) {
      setFeedback({ tone: 'error', message: UNSAVED_CHANGES_MESSAGE });
      return;
    }
    advanceEditorSession();
    setEditingNoteId(note.id);
    setEditorBaseNote(note);
    setForm(formFromNote(note));
    setScreenshotFile(null);
    setScreenshotCaption('');
    if (fileInputRef.current) fileInputRef.current.value = '';
    setFeedback(null);
  };

  const closeEditor = () => {
    advanceEditorSession();
    setEditingNoteId(null);
    setEditorBaseNote(null);
    setScreenshotFile(null);
    setScreenshotCaption('');
    if (fileInputRef.current) fileInputRef.current.value = '';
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
    addBusyNote(note.id);
    setFeedback(null);
    try {
      await adminReleaseNotesApi.destroy(note.id, note.lock_version);
      if (!isCurrentOrgContext(requestOrg)) return;
      setNotes((prev) => prev.filter((item) => item.id !== note.id));
      if (editingNoteIdRef.current === note.id && editorSessionRef.current === sessionAtStart) {
        closeEditor();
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
      setFeedback({ tone: 'error', message: 'Enter alt text (caption) before uploading a screenshot.' });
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

  const previewNote: ReleaseNoteItem = useMemo(
    () => ({
      id: editingNote?.id ?? 0,
      title: form.title.trim(),
      what_changed: form.what_changed.trim(),
      why: form.why.trim(),
      where_label: form.where_label.trim() || null,
      where_path: resolveReleaseNotePath(form.where_path.trim() || null, activeCompanyId),
      who_it_affects: resolveReleaseNoteWhoItAffects(form, gateOptions),
      audience: form.audience,
      category: form.category,
      released_on: form.released_on || todayIsoDate(),
      published_at: editingNote?.published_at ?? null,
      major: form.category === 'summary' ? false : form.major,
      unread: false,
      screenshots: editingNote?.screenshots ?? [],
    }),
    [activeCompanyId, editingNote, form, gateOptions],
  );

  const isEditingPublishedClientAsOrgAdmin =
    Boolean(editingNote && editingNote.audience === 'client_portal' && editingNote.status === 'published' && !canApprove);

  return (
    <div>
      <Header
        organizationWide
        title="Release Notes"
        description="Write, preview, approve, and publish plain-language updates for firm staff and client portal users."
        mobileSticky={false}
        actions={
          <Button
            type="button"
            onClick={startNewNote}
            className="min-h-11 gap-2 px-4 text-[15px]"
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
          <div className="space-y-3">
            <ActionFeedback tone="error" message={loadError} />
            <Button
              type="button"
              variant="outline"
              onClick={() => void loadNotes()}
              className="min-h-11 px-4 text-[15px]"
            >
              Try again
            </Button>
          </div>
        )}

        {editingNoteId !== null && (
          <section
            aria-label="Release note editor and preview"
            className="grid gap-6 lg:grid-cols-2"
          >
            <form
              onSubmit={(event) => void handleSave(event)}
              className="space-y-5 rounded-2xl border border-neutral-200 bg-white p-6 shadow-xs"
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
                <Button
                  type="button"
                  variant="outline"
                  onClick={closeEditor}
                  className="min-h-10 px-4 text-[15px]"
                >
                  Close editor
                </Button>
              </div>

              {isEditingPublishedClientAsOrgAdmin && (
                <ActionFeedback
                  tone="info"
                  message="Only super admins can edit a published client-facing note. Unpublish it first to edit as a draft."
                />
              )}

              <div>
                <label htmlFor="rn-title" className="block text-[15px] font-semibold text-neutral-900">
                  Title
                </label>
                <input
                  id="rn-title"
                  type="text"
                  required
                  maxLength={200}
                  value={form.title}
                  onChange={(e) => setForm((prev) => ({ ...prev, title: e.target.value }))}
                  placeholder="Clear, plain-language headline"
                  className="mt-1.5 w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 text-base text-neutral-900 focus:border-primary-500 focus:outline-none focus:ring-2 focus:ring-primary-200"
                />
              </div>

              <div className="grid gap-4 sm:grid-cols-3">
                <div>
                  <label htmlFor="rn-audience" className="block text-[15px] font-semibold text-neutral-900">
                    Audience
                  </label>
                  <select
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
                    className="mt-1.5 w-full rounded-xl border border-neutral-300 bg-white px-3 py-2.5 text-[15px] text-neutral-900 disabled:bg-neutral-100"
                  >
                    <option value="firm_staff">Firm staff</option>
                    <option value="client_portal">Client portal</option>
                  </select>
                </div>

                <div>
                  <label htmlFor="rn-category" className="block text-[15px] font-semibold text-neutral-900">
                    Category
                  </label>
                  <select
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
                    className="mt-1.5 w-full rounded-xl border border-neutral-300 bg-white px-3 py-2.5 text-[15px] text-neutral-900"
                  >
                    <option value="new">New</option>
                    <option value="changed">Changed</option>
                    <option value="fixed">Fixed</option>
                    <option value="moved">Moved</option>
                    <option value="summary">Earlier changes summary</option>
                  </select>
                </div>

                <div>
                  <label htmlFor="rn-released-on" className="block text-[15px] font-semibold text-neutral-900">
                    Release date
                  </label>
                  <input
                    id="rn-released-on"
                    type="date"
                    required
                    value={form.released_on}
                    onChange={(e) => setForm((prev) => ({ ...prev, released_on: e.target.value }))}
                    className="mt-1.5 w-full rounded-xl border border-neutral-300 px-3 py-2.5 text-[15px] text-neutral-900"
                  />
                </div>
              </div>

              {form.audience === 'client_portal' && (
                <p className="rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-[15px] leading-6 text-amber-950">
                  Client portal updates stay in draft until a super admin approves them. Editing an approved draft resets it to draft for re-approval.
                </p>
              )}

              <div>
                <label htmlFor="rn-what-changed" className="block text-[15px] font-semibold text-neutral-900">
                  What changed
                </label>
                <textarea
                  id="rn-what-changed"
                  required
                  rows={4}
                  value={form.what_changed}
                  onChange={(e) => setForm((prev) => ({ ...prev, what_changed: e.target.value }))}
                  placeholder="Write in plain language what people will notice."
                  className="mt-1.5 w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 text-base leading-6 text-neutral-900 focus:border-primary-500 focus:outline-none focus:ring-2 focus:ring-primary-200"
                />
              </div>

              <div>
                <label htmlFor="rn-why" className="block text-[15px] font-semibold text-neutral-900">
                  Why
                </label>
                <textarea
                  id="rn-why"
                  required
                  rows={3}
                  value={form.why}
                  onChange={(e) => setForm((prev) => ({ ...prev, why: e.target.value }))}
                  placeholder="Explain why this helps or what problem it solves."
                  className="mt-1.5 w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 text-base leading-6 text-neutral-900 focus:border-primary-500 focus:outline-none focus:ring-2 focus:ring-primary-200"
                />
              </div>

              <div className="grid gap-4 sm:grid-cols-2">
                <div>
                  <label htmlFor="rn-where-label" className="block text-[15px] font-semibold text-neutral-900">
                    Where label (optional)
                  </label>
                  <input
                    id="rn-where-label"
                    type="text"
                    maxLength={120}
                    value={form.where_label}
                    onChange={(e) => setForm((prev) => ({ ...prev, where_label: e.target.value }))}
                    placeholder="e.g. Pay Periods"
                    className="mt-1.5 w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 text-[15px] text-neutral-900"
                  />
                </div>

                <div>
                  <label htmlFor="rn-where-path" className="block text-[15px] font-semibold text-neutral-900">
                    Where path (optional)
                  </label>
                  <input
                    id="rn-where-path"
                    type="text"
                    maxLength={300}
                    value={form.where_path}
                    onChange={(e) => setForm((prev) => ({ ...prev, where_path: e.target.value }))}
                    placeholder="e.g. /pay-periods or /companies/:companyId/policies"
                    className="mt-1.5 w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 text-[15px] text-neutral-900"
                  />
                </div>
              </div>

              <div>
                <label htmlFor="rn-who-it-affects" className="block text-[15px] font-semibold text-neutral-900">
                  Who it affects (optional custom label)
                </label>
                <input
                  id="rn-who-it-affects"
                  type="text"
                  maxLength={200}
                  value={form.who_it_affects}
                  onChange={(e) => setForm((prev) => ({ ...prev, who_it_affects: e.target.value }))}
                  placeholder="Leave blank to describe audience and selected gate automatically"
                  className="mt-1.5 w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 text-[15px] text-neutral-900"
                />
              </div>

              <fieldset className="space-y-4 rounded-xl border border-neutral-200 bg-neutral-50 p-4">
                <legend className="px-1 text-[15px] font-semibold text-neutral-900">
                  Optional visibility gates
                </legend>
                <p className="text-[15px] leading-6 text-neutral-700">
                  Only people whose workspace has these switches, modules, or permissions will see this update.
                </p>

                <div>
                  <label htmlFor="rn-module-switch" className="block text-[15px] font-medium text-neutral-900">
                    Feature switch
                  </label>
                  <select
                    id="rn-module-switch"
                    value={form.module_switch_key}
                    onChange={(e) => setForm((prev) => ({ ...prev, module_switch_key: e.target.value }))}
                    className="mt-1 w-full rounded-xl border border-neutral-300 bg-white px-3 py-2.5 text-[15px] text-neutral-900"
                  >
                    <option value="">No feature switch gate</option>
                    {gateOptions.module_switch_keys.map((option) => (
                      <option key={option.key} value={option.key}>
                        {option.label} ({option.key})
                      </option>
                    ))}
                  </select>
                </div>

                <div>
                  <label htmlFor="rn-platform-module" className="block text-[15px] font-medium text-neutral-900">
                    Platform module
                  </label>
                  <select
                    id="rn-platform-module"
                    value={form.platform_module_key}
                    onChange={(e) => setForm((prev) => ({ ...prev, platform_module_key: e.target.value }))}
                    className="mt-1 w-full rounded-xl border border-neutral-300 bg-white px-3 py-2.5 text-[15px] text-neutral-900"
                  >
                    <option value="">No platform module gate</option>
                    {gateOptions.platform_module_keys.map((option) => (
                      <option key={option.key} value={option.key}>
                        {option.label} ({option.key})
                      </option>
                    ))}
                  </select>
                </div>

                {form.audience === 'firm_staff' && (
                  <div>
                    <label htmlFor="rn-capability" className="block text-[15px] font-medium text-neutral-900">
                      Staff capability
                    </label>
                    <select
                      id="rn-capability"
                      value={form.required_capability}
                      onChange={(e) => setForm((prev) => ({ ...prev, required_capability: e.target.value }))}
                      className="mt-1 w-full rounded-xl border border-neutral-300 bg-white px-3 py-2.5 text-[15px] text-neutral-900"
                    >
                      <option value="">Any firm staff member</option>
                      {gateOptions.required_capabilities.map((option) => (
                        <option key={option.key} value={option.key}>
                          {option.label} ({option.key})
                        </option>
                      ))}
                    </select>
                  </div>
                )}
              </fieldset>

              <label className="flex items-start gap-3 rounded-xl border border-neutral-200 px-4 py-3">
                <input
                  type="checkbox"
                  checked={form.category === 'summary' ? false : form.major}
                  disabled={form.category === 'summary'}
                  onChange={(e) => setForm((prev) => ({ ...prev, major: e.target.checked }))}
                  className="mt-1 h-5 w-5 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
                />
                <span className="text-[15px] leading-6 text-neutral-800">
                  <span className="font-semibold text-neutral-900">Major update</span> — show a one-time top banner until each person opens or dismisses it.
                </span>
              </label>

              <div className="space-y-3 pt-2">
                {isEditorNoteDirtyOrSaving && (
                  <p role="status" className="text-[15px] font-medium text-amber-900">
                    {UNSAVED_CHANGES_MESSAGE}
                  </p>
                )}
                <div className="flex flex-wrap items-center gap-3">
                  <Button
                    type="submit"
                    disabled={isSavingCurrentSession || isEditingPublishedClientAsOrgAdmin}
                    className="min-h-11 px-5 text-[15px]"
                  >
                    {isSavingCurrentSession ? 'Saving…' : editingNoteId === 'new' ? 'Create draft' : 'Save changes'}
                  </Button>

                  {hasUnsavedChanges && (
                    <Button
                      type="button"
                      variant="outline"
                      disabled={isSavingCurrentSession}
                      onClick={discardChanges}
                      className="min-h-11 px-4 text-[15px]"
                    >
                      Discard changes
                    </Button>
                  )}

                  {editingNote && editingNote.audience === 'client_portal' && !editingNote.approved_at && canApprove && (
                    <Button
                      type="button"
                      variant="outline"
                      disabled={busyNoteIds.has(editingNote.id) || isEditorNoteDirtyOrSaving}
                      title={isEditorNoteDirtyOrSaving ? UNSAVED_CHANGES_MESSAGE : undefined}
                      onClick={() => void handleApprove(editingNote, true)}
                      className="min-h-11 gap-2 px-4 text-[15px]"
                    >
                      <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                      Approve for clients
                    </Button>
                  )}

                  {editingNote && editingNote.status !== 'published' && (
                    <Button
                      type="button"
                      variant="outline"
                      disabled={
                        busyNoteIds.has(editingNote.id) ||
                        isEditorNoteDirtyOrSaving ||
                        (editingNote.audience === 'client_portal' && !editingNote.approved_at)
                      }
                      title={
                        isEditorNoteDirtyOrSaving
                          ? UNSAVED_CHANGES_MESSAGE
                          : editingNote.audience === 'client_portal' && !editingNote.approved_at
                            ? 'Super admin approval is required before publishing a client portal note.'
                            : undefined
                      }
                      onClick={() => void handlePublish(editingNote, true)}
                      className="min-h-11 gap-2 px-4 text-[15px]"
                    >
                      <Send className="h-4 w-4" aria-hidden="true" />
                      Publish
                    </Button>
                  )}

                  {editingNote && editingNote.status === 'published' && (
                    <Button
                      type="button"
                      variant="outline"
                      disabled={busyNoteIds.has(editingNote.id) || isEditorNoteDirtyOrSaving}
                      title={isEditorNoteDirtyOrSaving ? UNSAVED_CHANGES_MESSAGE : undefined}
                      onClick={() => void handleUnpublish(editingNote, true)}
                      className="min-h-11 gap-2 px-4 text-[15px]"
                    >
                      <EyeOff className="h-4 w-4" aria-hidden="true" />
                      Unpublish
                    </Button>
                  )}
                </div>
              </div>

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
                            className="min-h-10 gap-1.5 px-3 text-[15px]"
                          >
                            <Trash2 className="h-4 w-4" aria-hidden="true" />
                            Remove
                          </Button>
                        </li>
                      ))}
                    </ul>
                  )}

                  <div className="space-y-3 rounded-xl border border-neutral-200 p-4">
                    <div>
                      <label htmlFor="rn-screenshot-file" className="block text-[15px] font-medium text-neutral-900">
                        Screenshot image (PNG, JPEG, or WebP, up to 5 MB)
                      </label>
                      <input
                        key={`screenshot-file-${editorSessionId}`}
                        ref={fileInputRef}
                        id="rn-screenshot-file"
                        type="file"
                        accept="image/png,image/jpeg,image/webp"
                        disabled={isUploadingCurrentSession || isEditingPublishedClientAsOrgAdmin}
                        onChange={(e) => setScreenshotFile(e.target.files?.[0] ?? null)}
                        className="mt-1.5 block w-full text-[15px] text-neutral-700 file:mr-3 file:rounded-lg file:border-0 file:bg-neutral-100 file:px-3 file:py-2 file:text-[15px] file:font-semibold file:text-neutral-900"
                      />
                    </div>

                    <div>
                      <label htmlFor="rn-screenshot-caption" className="block text-[15px] font-medium text-neutral-900">
                        Caption / alt text (required)
                      </label>
                      <input
                        id="rn-screenshot-caption"
                        type="text"
                        maxLength={300}
                        disabled={isUploadingCurrentSession || isEditingPublishedClientAsOrgAdmin}
                        value={screenshotCaption}
                        onChange={(e) => setScreenshotCaption(e.target.value)}
                        placeholder="Describe what the screenshot shows for screen readers"
                        className="mt-1.5 w-full rounded-xl border border-neutral-300 px-3.5 py-2.5 text-[15px] text-neutral-900"
                      />
                    </div>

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
                      className="min-h-11 gap-2 px-4 text-[15px]"
                    >
                      <ImagePlus className="h-4 w-4" aria-hidden="true" />
                      {isUploadingCurrentSession ? 'Uploading…' : 'Upload screenshot'}
                    </Button>
                  </div>
                </div>
              )}
            </form>

            <div className="space-y-3">
              <div>
                <h2 className="font-display text-xl font-bold text-neutral-950">Live preview</h2>
                <p className="mt-1 text-[15px] text-neutral-700">
                  Renders with the exact same card shown on the What&apos;s new page.
                </p>
              </div>
              <ReleaseNoteCard
                note={previewNote}
                activeCompanyId={activeCompanyId}
                isSummary={form.category === 'summary'}
                previewOnly
                screenshotCompanyScope={null}
              />
            </div>
          </section>
        )}

        <section aria-label="Release notes list" className="space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div className="flex flex-wrap gap-2" role="group" aria-label="Filter by status">
              {(['all', 'draft', 'approved', 'published'] as StatusFilter[]).map((status) => (
                <button
                  key={status}
                  type="button"
                  aria-pressed={statusFilter === status}
                  onClick={() => setStatusFilter(status)}
                  className={`min-h-11 rounded-xl border px-4 py-2 text-[15px] font-semibold transition ${
                    statusFilter === status
                      ? 'border-primary-600 bg-primary-50 text-primary-900'
                      : 'border-neutral-200 bg-white text-neutral-700 hover:bg-neutral-50'
                  }`}
                >
                  {status === 'all' ? 'All' : STATUS_BADGE_STYLES[status].label} ({statusCounts[status]})
                </button>
              ))}
            </div>

            <div className="flex items-center gap-2">
              <label htmlFor="rn-audience-filter" className="text-[15px] font-medium text-neutral-700">
                Audience
              </label>
              <select
                id="rn-audience-filter"
                value={audienceFilter}
                onChange={(e) => setAudienceFilter(e.target.value as AudienceFilter)}
                className="min-h-11 rounded-xl border border-neutral-300 bg-white px-3 py-2 text-[15px] text-neutral-900"
              >
                <option value="all">All audiences</option>
                <option value="firm_staff">Firm staff</option>
                <option value="client_portal">Client portal</option>
              </select>
            </div>
          </div>

          {loading ? (
            <div className="rounded-2xl border border-neutral-200 bg-white p-8 text-center">
              <p className="text-base text-neutral-700">Loading release notes…</p>
            </div>
          ) : filteredNotes.length === 0 ? (
            !loadError && hasLoadedSuccessfully ? (
              <div className="rounded-2xl border border-neutral-200 bg-white p-8 text-center">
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

                return (
                  <article
                    key={note.id}
                    data-testid={`admin-release-note-${note.id}`}
                    className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-xs"
                  >
                    <div className="flex flex-wrap items-start justify-between gap-4">
                      <div className="min-w-0 flex-1 space-y-2">
                        <div className="flex flex-wrap items-center gap-2">
                          <span
                            className={`inline-flex items-center rounded-full border px-3 py-0.5 text-[15px] font-semibold ${statusBadge.className}`}
                          >
                            {statusBadge.label}
                          </span>
                          <span className="inline-flex items-center rounded-full border border-neutral-200 bg-neutral-50 px-3 py-0.5 text-[15px] font-medium text-neutral-800">
                            {AUDIENCE_LABELS[note.audience]}
                          </span>
                          {note.major && (
                            <span className="inline-flex items-center rounded-full border border-primary-200 bg-primary-50 px-3 py-0.5 text-[15px] font-semibold text-primary-900">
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

                        <p className="text-[15px] leading-6 text-neutral-700">
                          {note.what_changed}
                        </p>

                        <p className="text-[15px] text-neutral-600">
                          Affects: {note.resolved_who_it_affects}
                          {note.screenshots.length > 0 && ` · ${note.screenshots.length} screenshot${note.screenshots.length === 1 ? '' : 's'}`}
                          {note.approved_by_name && ` · Approved by ${note.approved_by_name}`}
                          {note.external_key && ` · Key: ${note.external_key}`}
                        </p>

                        {blockedByUnsavedEdits && (
                          <p className="text-[15px] font-medium text-amber-900">
                            {UNSAVED_CHANGES_MESSAGE}
                          </p>
                        )}
                      </div>

                      <div className="flex flex-wrap items-center gap-2">
                        <Button
                          type="button"
                          variant="outline"
                          disabled={blockedByUnsavedEdits}
                          title={blockedByUnsavedEdits ? UNSAVED_CHANGES_MESSAGE : undefined}
                          onClick={() => startEditing(note)}
                          className="min-h-11 gap-1.5 px-3.5 text-[15px]"
                        >
                          <Pencil className="h-4 w-4" aria-hidden="true" />
                          Edit
                        </Button>

                        {needsClientApproval && canApprove && (
                          <Button
                            type="button"
                            variant="outline"
                            disabled={isBusy || blockedByUnsavedEdits}
                            title={blockedByUnsavedEdits ? UNSAVED_CHANGES_MESSAGE : undefined}
                            onClick={() => void handleApprove(note)}
                            className="min-h-11 gap-1.5 px-3.5 text-[15px]"
                          >
                            <CheckCircle2 className="h-4 w-4" aria-hidden="true" />
                            Approve
                          </Button>
                        )}

                        {note.status !== 'published' && (
                          <Button
                            type="button"
                            disabled={isBusy || needsClientApproval || blockedByUnsavedEdits}
                            title={
                              blockedByUnsavedEdits
                                ? UNSAVED_CHANGES_MESSAGE
                                : needsClientApproval
                                  ? 'Super admin approval is required before publishing a client portal note.'
                                  : undefined
                            }
                            onClick={() => void handlePublish(note)}
                            className="min-h-11 gap-1.5 px-3.5 text-[15px]"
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
                            className="min-h-11 gap-1.5 px-3.5 text-[15px]"
                          >
                            <EyeOff className="h-4 w-4" aria-hidden="true" />
                            Unpublish
                          </Button>
                        )}

                        {note.status === 'draft' && (
                          <Button
                            type="button"
                            variant="outline"
                            disabled={isBusy || blockedByUnsavedEdits}
                            title={blockedByUnsavedEdits ? UNSAVED_CHANGES_MESSAGE : undefined}
                            onClick={() => void handleDeleteDraft(note)}
                            className="min-h-11 gap-1.5 px-3.5 text-[15px]"
                          >
                            <Trash2 className="h-4 w-4" aria-hidden="true" />
                            Delete
                          </Button>
                        )}
                      </div>
                    </div>
                  </article>
                );
              })}
            </div>
          )}
        </section>
      </div>
    </div>
  );
}
