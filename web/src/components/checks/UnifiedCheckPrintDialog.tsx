import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type { ReactElement } from 'react';
import { CheckCircle2, Clock3, Download, FileLock2, ListOrdered, Maximize2, Plus, Printer, Settings2, ShieldCheck, TriangleAlert } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { controlClassName } from '@/components/ui/field-styles';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { checksApi, printerProfilesApi, type PrinterProfile } from '@/services/api';
import type { CheckPrintGeneration, CheckPrintQueueItem, CheckPrintQueueResponse, CheckPrintRun } from '@/types';
import { formatCurrency, formatGuamDateTime } from '@/lib/utils';
import { CheckPrintWorkspaceSkeleton } from './CheckPrintWorkspaceSkeleton';
import { InlineCheckNumberField } from './InlineCheckNumberField';
import { OperationStatusPanel } from './OperationStatusPanel';
import { PdfPreviewPlaceholder } from './PdfPreviewPlaceholder';
import { PdfDocumentView } from '@/components/documents/PdfPreview';
import { PrinterProfileManagerDialog } from './PrinterProfileManagerDialog';
import { PrinterCreatedButNotSelectedError } from './printerChangeErrors';
import { checkNumberNamedInError, checkNumberValidationError, sequentialCheckNumbers } from './checkNumberDrafts';
import { CheckPrintingSetupLink } from './CheckPrintingSetupLink';

interface UnifiedCheckPrintDialogProps {
  open: boolean;
  payPeriodId: number;
  onOpenChange: (open: boolean) => void;
  onPackageGenerated: () => void;
}

interface ApplyQueueOptions {
  preserveSelection?: boolean;
  /** Keep unsaved check numbers whose saved number didn't change (a printer switch reloads the list). */
  preserveDrafts?: boolean;
  /** Checks this window just renumbered. Their status change is expected, so they stay selected. */
  renumberedKeys?: ReadonlySet<string>;
}

type SourceFilter = 'all' | 'employee' | 'non_employee';
type StatusFilter = 'all' | 'unprepared' | 'prepared';
type BusyAction = 'preview' | 'download' | null;

function statusBadge(item: CheckPrintQueueItem): ReactElement {
  if (item.status === 'delivered') return <Badge variant="success">Delivered</Badge>;
  if (item.status === 'paid') return <Badge variant="success">Paid</Badge>;
  if (item.status === 'voided') return <Badge variant="danger">Voided</Badge>;
  if (item.status === 'printed') return <Badge variant="success">Printed ×{item.print_count}</Badge>;
  if (item.status === 'prepared') return <Badge variant="success">Prepared</Badge>;
  if (item.status === 'pending') return <Badge variant="warning">Needs number</Badge>;
  return <Badge variant="warning">Not prepared</Badge>;
}

function packageBadge(printRun: CheckPrintRun): ReactElement {
  if (printRun.confirmation_state === 'confirmed') return <Badge variant="success">Previously confirmed</Badge>;
  if (printRun.confirmation_state === 'prepared') return <Badge variant="success">Prepared</Badge>;
  if (printRun.confirmation_state === 'legacy') return <Badge variant="warning">Older package</Badge>;
  if (printRun.confirmation_state === 'outdated') return <Badge variant="danger">Outdated</Badge>;
  return <Badge variant="success">Generated</Badge>;
}

const PREPARED_OR_LATER: ReadonlyArray<CheckPrintQueueItem['status']> = ['prepared', 'printed', 'delivered', 'paid'];
// A delivered or paid check is payment evidence; its number is not refilled.
const NUMBER_LOCKED: ReadonlyArray<CheckPrintQueueItem['status']> = ['voided', 'delivered', 'paid'];
// The server refuses to renumber a non-employee check once it is printed.
const printedNonEmployeeCheck = (item: CheckPrintQueueItem): boolean => item.source_type === 'non_employee_check' && item.status === 'printed';

function newIdempotencyKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  return `check-package-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

export function UnifiedCheckPrintDialog({ open, payPeriodId, onOpenChange, onPackageGenerated }: UnifiedCheckPrintDialogProps) {
  const [mobileCheckList, setMobileCheckList] = useState(() => typeof window !== 'undefined'
    && typeof window.matchMedia === 'function'
    && window.matchMedia('(max-width: 767px)').matches);
  const [queue, setQueue] = useState<CheckPrintQueueResponse | null>(null);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [sourceFilter, setSourceFilter] = useState<SourceFilter>('all');
  const [statusFilter, setStatusFilter] = useState<StatusFilter>('all');
  const [startingSlot, setStartingSlot] = useState(1);
  const [run, setRun] = useState<CheckPrintRun | null>(null);
  const [runs, setRuns] = useState<CheckPrintRun[]>([]);
  const [generation, setGeneration] = useState<CheckPrintGeneration | null>(null);
  const [startingGeneration, setStartingGeneration] = useState(false);
  const [generationStartedAt, setGenerationStartedAt] = useState<number | null>(null);
  const [showLongRunningHint, setShowLongRunningHint] = useState(false);
  const [replacementMode, setReplacementMode] = useState(false);
  const [printerProfiles, setPrinterProfiles] = useState<PrinterProfile[]>([]);
  const [profileManagerOpen, setProfileManagerOpen] = useState(false);
  const [profileLoadError, setProfileLoadError] = useState<string | null>(null);
  const [retryingProfiles, setRetryingProfiles] = useState(false);
  // A printer change (choosing or creating one) is saving. Generate and number saves wait for it.
  const [printerChangePending, setPrinterChangePending] = useState(false);
  const [previewUrl, setPreviewUrl] = useState<string | null>(null);
  const [previewBlob, setPreviewBlob] = useState<Blob | null>(null);
  const [previewExpanded, setPreviewExpanded] = useState(false);
  const [artifactVerified, setArtifactVerified] = useState(false);
  const [initialLoading, setInitialLoading] = useState(false);
  const [busyAction, setBusyAction] = useState<BusyAction>(null);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [draftNumbers, setDraftNumbersState] = useState<Record<string, string>>({});
  const [savingNumbers, setSavingNumbers] = useState(false);
  const [numberSaveError, setNumberSaveError] = useState<string | null>(null);
  const [fillStart, setFillStart] = useState('');
  const [fillError, setFillError] = useState<string | null>(null);
  // Any edit answers a refused save, so its message goes away.
  const setDraftNumbers = useCallback((next: Record<string, string> | ((current: Record<string, string>) => Record<string, string>)) => {
    setNumberSaveError(null);
    setDraftNumbersState(next);
  }, []);
  const previewRequestRef = useRef(0);
  const workspaceRequestRef = useRef(0);
  const queueRef = useRef<CheckPrintQueueResponse | null>(null);
  // Bumped by every list load and by applying a save's own list, so an older
  // response that lands late can't overwrite a newer one.
  const queueRequestRef = useRef(0);
  // One printer change at a time, whether it starts in the dropdown or the printer manager.
  const printerChangePendingRef = useRef(false);
  const printerSelectionRef = useRef(0);
  const profileRequestRef = useRef(0);
  const generationRequestRef = useRef(false);
  const pendingGenerationKeyRef = useRef<{ signature: string; key: string } | null>(null);

  useEffect(() => {
    if (typeof window.matchMedia !== 'function') return undefined;
    const query = window.matchMedia('(max-width: 767px)');
    const update = () => setMobileCheckList(query.matches);
    update();
    query.addEventListener('change', update);
    return () => query.removeEventListener('change', update);
  }, []);

  const generationActive = generation?.status === 'queued' || generation?.status === 'processing';
  const activeGenerationId = generationActive ? generation?.id ?? null : null;
  const generationInProgress = generationActive || startingGeneration;
  const editingLocked = Boolean(run) || generationInProgress;
  const compatibleProfiles = useMemo(
    () => printerProfiles.filter((profile) => profile.check_stock_type === queue?.meta.check_stock_type),
    [printerProfiles, queue?.meta.check_stock_type]
  );

  const revokePreview = useCallback(() => {
    setPreviewBlob(null);
    setPreviewExpanded(false);
    setPreviewUrl((url) => {
      if (url) URL.revokeObjectURL(url);
      return null;
    });
  }, []);

  const applyQueue = useCallback((data: CheckPrintQueueResponse, options?: ApplyQueueOptions) => {
    const previousQueue = queueRef.current;
    queueRef.current = data;
    setQueue(data);
    const previousSaved = new Map((previousQueue?.items || []).map((item) => [item.key, item.check_number || '']));
    setDraftNumbersState((current) => Object.fromEntries(data.items.map((item) => {
      const saved = item.check_number || '';
      const keep = options?.preserveDrafts && current[item.key] !== undefined && previousSaved.get(item.key) === saved;
      return [item.key, keep ? current[item.key] : saved];
    })));
    if (!options?.preserveDrafts) setNumberSaveError(null);
    setSelected((current) => {
      const eligible = new Set(data.items.filter((item) => item.eligible).map((item) => item.key));
      if (!options?.preserveSelection) return new Set(data.items.filter((item) => item.eligible && item.status === 'unprinted').map((item) => item.key));
      return new Set(Array.from(current).filter((key) =>
        eligible.has(key) && (options.renumberedKeys?.has(key)
          || previousQueue?.items.find((item) => item.key === key)?.status === data.items.find((item) => item.key === key)?.status)
      ));
    });
  }, []);

  const loadQueue = useCallback(async (options?: ApplyQueueOptions) => {
    const workspaceToken = workspaceRequestRef.current;
    const queueToken = ++queueRequestRef.current;
    const data = await checksApi.printQueue(payPeriodId);
    if (workspaceToken === workspaceRequestRef.current && queueToken === queueRequestRef.current) applyQueue(data, options);
    return data;
  }, [applyQueue, payPeriodId]);

  // Only the newest printer-list request of this dialog session may update the list.
  const loadPrinterProfiles = useCallback(async () => {
    const workspaceToken = workspaceRequestRef.current;
    const requestToken = ++profileRequestRef.current;
    const current = (): boolean => workspaceToken === workspaceRequestRef.current && requestToken === profileRequestRef.current;
    setProfileLoadError(null);
    try {
      const response = await printerProfilesApi.list();
      if (current()) setPrinterProfiles(response.printer_profiles);
      return response.printer_profiles;
    } catch (err) {
      if (current()) setProfileLoadError(err instanceof Error ? err.message : 'Could not load printer profiles.');
      throw err;
    }
  }, []);

  const loadPreview = useCallback(async (printRun: CheckPrintRun) => {
    const requestToken = ++previewRequestRef.current;
    setBusyAction('preview');
    setError(null);
    setArtifactVerified(false);
    revokePreview();
    try {
      const pdf = await checksApi.printRunPdf(printRun.id);
      if (requestToken !== previewRequestRef.current) return;
      setPreviewUrl(URL.createObjectURL(pdf.blob));
      setPreviewBlob(pdf.blob);
      setArtifactVerified(true);
    } catch (err) {
      if (requestToken !== previewRequestRef.current) return;
      setError(err instanceof Error
        ? `The package was saved, but its preview could not be loaded: ${err.message}`
        : 'The package was saved, but its preview could not be loaded. Retry to view or print it.');
    } finally {
      if (requestToken === previewRequestRef.current) setBusyAction(null);
    }
  }, [revokePreview, setError]);

  const openSavedRun = useCallback(async (printRun: CheckPrintRun) => {
    setRun(printRun);
    setGeneration(null);
    pendingGenerationKeyRef.current = null;
    setReplacementMode(false);
    setStartingSlot(printRun.starting_slot);
    setSelected(new Set(printRun.manifest.map((entry) => entry.key)));
    setPreviewExpanded(false);
    await loadPreview(printRun);
  }, [loadPreview]);

  const refreshRuns = useCallback(async (
    preferredRunId?: number | null,
    openLatest = false,
    workspaceToken = workspaceRequestRef.current
  ) => {
    const response = await checksApi.printRuns(payPeriodId);
    if (workspaceToken !== workspaceRequestRef.current) return [];
    setRuns(response.check_print_runs);
    const target = preferredRunId
      ? response.check_print_runs.find((savedRun) => savedRun.id === preferredRunId)
      : openLatest ? response.check_print_runs[0] : undefined;
    if (target) await openSavedRun(target);
    return response.check_print_runs;
  }, [openSavedRun, payPeriodId]);

  useEffect(() => () => {
    previewRequestRef.current += 1;
    revokePreview();
  }, [revokePreview]);

  useEffect(() => {
    if (!generationActive || generationStartedAt === null) {
      setShowLongRunningHint(false);
      return undefined;
    }
    const remaining = Math.max(0, 10_000 - (Date.now() - generationStartedAt));
    const timer = window.setTimeout(() => setShowLongRunningHint(true), remaining);
    return () => window.clearTimeout(timer);
  }, [generationActive, generationStartedAt]);

  useEffect(() => {
    if (!open) return;
    const requestToken = ++workspaceRequestRef.current;
    generationRequestRef.current = false;
    pendingGenerationKeyRef.current = null;
    previewRequestRef.current += 1;
    setInitialLoading(true);
    setError(null);
    setQueue(null);
    queueRef.current = null;
    setSourceFilter('all');
    setStatusFilter('all');
    setRun(null);
    setRuns([]);
    setGeneration(null);
    setGenerationStartedAt(null);
    setStartingGeneration(false);
    setReplacementMode(false);
    setPrinterProfiles([]);
    setProfileLoadError(null);
    setRetryingProfiles(false);
    setArtifactVerified(false);
    setPreviewExpanded(false);
    revokePreview();

    setProfileManagerOpen(false);

    void (async () => {
      try {
        const profileToken = ++profileRequestRef.current;
        const profileRequest = printerProfilesApi.list().catch((profileError: unknown) => {
          if (requestToken === workspaceRequestRef.current && profileToken === profileRequestRef.current) {
            setProfileLoadError(profileError instanceof Error ? profileError.message : 'Could not load printer profiles.');
          }
          return null;
        });
        const [queueData, profileResponse, runResponse, generationResponse] = await Promise.all([
          checksApi.printQueue(payPeriodId),
          profileRequest,
          checksApi.printRuns(payPeriodId),
          checksApi.activePrintGeneration(payPeriodId),
        ]);
        if (requestToken !== workspaceRequestRef.current) return;
        applyQueue(queueData);
        if (profileResponse && profileToken === profileRequestRef.current) setPrinterProfiles(profileResponse.printer_profiles);
        setRuns(runResponse.check_print_runs);
        if (generationResponse.check_print_generation) {
          setGeneration(generationResponse.check_print_generation);
          setGenerationStartedAt(new Date(generationResponse.check_print_generation.created_at).getTime());
        } else if (runResponse.check_print_runs[0]) {
          await openSavedRun(runResponse.check_print_runs[0]);
        }
      } catch (err) {
        if (requestToken === workspaceRequestRef.current) {
          setError(err instanceof Error ? err.message : 'Could not load the check print workspace.');
        }
      } finally {
        if (requestToken === workspaceRequestRef.current) setInitialLoading(false);
      }
    })();

    return () => {
      workspaceRequestRef.current += 1;
      previewRequestRef.current += 1;
    };
  }, [applyQueue, open, openSavedRun, payPeriodId, revokePreview, setError]);

  useEffect(() => {
    if (!open || activeGenerationId === null) return undefined;
    let cancelled = false;
    let timer: number | undefined;
    const workspaceToken = workspaceRequestRef.current;

    const poll = async (): Promise<void> => {
      try {
        const response = await checksApi.printGeneration(payPeriodId, activeGenerationId);
        if (cancelled) return;
        const next = response.check_print_generation;
        setGeneration(next);
        if (next.status === 'ready' && next.check_print_run_id) {
          // Preparation is persisted already. Notify the parent before preview
          // loading so closing this dialog cannot leave issuance controls stale.
          onPackageGenerated();
          await refreshRuns(next.check_print_run_id, false, workspaceToken);
          if (workspaceToken !== workspaceRequestRef.current) return;
          await loadQueue();
          if (workspaceToken !== workspaceRequestRef.current) return;
          return;
        }
        if (next.status === 'failed') return;
      } catch (err) {
        if (!cancelled) setError(err instanceof Error ? err.message : 'Could not refresh package progress.');
      }
      if (!cancelled) timer = window.setTimeout(() => void poll(), document.hidden ? 5000 : 1200);
    };

    timer = window.setTimeout(() => void poll(), 600);
    return () => {
      cancelled = true;
      if (timer) window.clearTimeout(timer);
    };
  }, [activeGenerationId, loadQueue, onPackageGenerated, open, payPeriodId, refreshRuns, setError]);

  const visibleItems = useMemo(() => (queue?.items || []).filter((item) => {
    if (sourceFilter !== 'all' && item.kind !== sourceFilter) return false;
    if (statusFilter === 'unprepared' && item.status !== 'unprinted' && item.status !== 'pending') return false;
    if (statusFilter === 'prepared' && !PREPARED_OR_LATER.includes(item.status)) return false;
    return true;
  }), [queue, sourceFilter, statusFilter]);
  const filtersApplied = sourceFilter !== 'all' || statusFilter !== 'all';
  const allSelectableItems = visibleItems.filter((item) => item.eligible);
  const unpreparedSelectableItems = allSelectableItems.filter((item) => ['unprinted', 'pending'].includes(item.status));
  const allSelectableSelected = allSelectableItems.length > 0 && allSelectableItems.every((item) => selected.has(item.key));
  const addToSelection = (items: CheckPrintQueueItem[]): void => setSelected((current) => {
    const next = new Set(current);
    items.forEach((item) => next.add(item.key));
    return next;
  });

  const selectedItems = useMemo(() => (queue?.items || []).filter((item) => selected.has(item.key)), [queue, selected]);
  const generationInputSignature = useMemo(() => JSON.stringify({
    payrollItemIds: selectedItems.filter((item) => item.source_type === 'payroll_item').map((item) => item.source_id),
    nonEmployeeCheckIds: selectedItems.filter((item) => item.source_type === 'non_employee_check').map((item) => item.source_id),
    startingSlot,
    printerProfileId: queue?.meta.printer_profile?.id ?? null,
    printerProfileLockVersion: queue?.meta.printer_profile?.lock_version ?? null,
  }), [queue?.meta.printer_profile?.id, queue?.meta.printer_profile?.lock_version, selectedItems, startingSlot]);

  useEffect(() => {
    pendingGenerationKeyRef.current = null;
  }, [generationInputSignature]);

  const selectedTotal = selectedItems.reduce((sum, item) => sum + Number(item.amount), 0);
  const previouslyPreparedCount = (queue?.items || []).filter((item) => item.eligible && !['unprinted', 'pending'].includes(item.status)).length;
  const unpreparedEligibleCount = (queue?.items || []).filter((item) => item.eligible && ['unprinted', 'pending'].includes(item.status)).length;
  const everythingPrepared = !run && !generationInProgress && unpreparedEligibleCount === 0 && previouslyPreparedCount > 0;
  const selectedPreviouslyPreparedCount = selectedItems.filter((item) => !['unprinted', 'pending'].includes(item.status)).length;
  const packageTotal = run ? run.manifest.reduce((sum, item) => sum + Number(item.amount), 0) : selectedTotal;
  const packageRange = run && run.manifest.length > 0
    ? run.manifest.length === 1 ? `#${run.manifest[0].check_number}` : `#${run.manifest[0].check_number}–#${run.manifest.at(-1)?.check_number}`
    : null;
  const numberChanges = useMemo(() => (queue?.items || []).filter((item) =>
    (draftNumbers[item.key] ?? item.check_number ?? '').trim() !== (item.check_number || '').trim()
  ), [draftNumbers, queue]);
  const numberErrors = useMemo(() => {
    const errors: Record<string, string> = {};
    const numberOwners = new Map<string, string[]>();
    (queue?.items || []).forEach((item) => {
      const value = (draftNumbers[item.key] ?? item.check_number ?? '').trim();
      const validationError = checkNumberValidationError(value, item.source_type === 'non_employee_check');
      if (validationError) errors[item.key] = validationError;
      if (value) numberOwners.set(value, [...(numberOwners.get(value) || []), item.key]);
    });
    numberOwners.forEach((keys, number) => {
      if (keys.length > 1) keys.forEach((key) => { errors[key] = `Check #${number} is entered more than once.`; });
    });
    return errors;
  }, [draftNumbers, queue]);
  const hasUnsavedNumbers = numberChanges.length > 0;
  const hasNumberErrors = Object.keys(numberErrors).length > 0;
  // A refused save that names a number marks the changed field holding it.
  const savedNumberFieldErrors = useMemo(() => {
    const named = numberSaveError ? checkNumberNamedInError(numberSaveError) : null;
    if (!named) return {} as Record<string, string>;
    return Object.fromEntries(numberChanges
      .filter((item) => (draftNumbers[item.key] ?? '').trim() === named)
      .map((item) => [item.key, `#${named} is already used. Pick another number.`]));
  }, [draftNumbers, numberChanges, numberSaveError]);
  const fieldError = (key: string): string | undefined => numberErrors[key] ?? savedNumberFieldErrors[key];
  const fillCandidates = visibleItems.filter((item) => !NUMBER_LOCKED.includes(item.status) && (selected.size === 0 || selected.has(item.key)));
  const fillTargets = fillCandidates.filter((item) => !printedNonEmployeeCheck(item));
  const fillSkippedPrinted = fillCandidates.length - fillTargets.length;
  const printerName = queue?.meta.printer_profile?.name ?? null;
  const sheetCount = queue?.meta.check_stock_type === 'first_hawaiian_4up'
    ? Math.ceil((Math.max(1, startingSlot) - 1 + selectedItems.length) / 4)
    : selectedItems.length;

  const toggle = (item: CheckPrintQueueItem): void => {
    if (!item.eligible || editingLocked) return;
    setSelected((current) => {
      const next = new Set(current);
      if (next.has(item.key)) next.delete(item.key); else next.add(item.key);
      return next;
    });
  };

  const discardNumberChanges = (): void => {
    setDraftNumbers(Object.fromEntries((queue?.items || []).map((item) => [item.key, item.check_number || ''])));
    setError(null);
  };

  const fillNumbers = (): void => {
    const result = sequentialCheckNumbers(fillStart, fillTargets.length);
    if ('error' in result) {
      setFillError(result.error);
      return;
    }
    setFillError(null);
    setDraftNumbers((current) => {
      const next = { ...current };
      fillTargets.forEach((item, index) => { next[item.key] = result.numbers[index]; });
      return next;
    });
  };

  const requestOpenSavedRun = (printRun: CheckPrintRun): void => {
    if (savingNumbers) return;
    if (hasUnsavedNumbers && !window.confirm('Discard the unsaved check-number changes and open this saved package?')) return;
    if (hasUnsavedNumbers) discardNumberChanges();
    void openSavedRun(printRun);
  };

  const saveNumberChanges = async (): Promise<void> => {
    // One at a time with a printer change: each reloads the list.
    if (!hasUnsavedNumbers || hasNumberErrors || printerChangePendingRef.current) return;
    const renumberedKeys = new Set(numberChanges.map((item) => item.key));
    setSavingNumbers(true);
    setError(null);
    setNumberSaveError(null);
    let saved: Awaited<ReturnType<typeof checksApi.updateCheckNumbers>>;
    try {
      saved = await checksApi.updateCheckNumbers(payPeriodId, numberChanges.map((item) => ({
        source_type: item.source_type,
        source_id: item.source_id,
        check_number: (draftNumbers[item.key] || '').trim() || null,
      })), 'Saved from the unified check-print worksheet');
    } catch (err) {
      setNumberSaveError(err instanceof Error && err.message.trim() ? err.message : 'Could not save the check numbers.');
      setSavingNumbers(false);
      return;
    }
    // Saved from here on; a failed refresh must not read as a failed save.
    previewRequestRef.current += 1;
    setRun(null);
    setGeneration(null);
    setArtifactVerified(false);
    setPreviewExpanded(false);
    revokePreview();
    onPackageGenerated();
    try {
      if (saved?.check_print_queue?.items) {
        queueRequestRef.current += 1;
        applyQueue(saved.check_print_queue, { preserveSelection: true, renumberedKeys });
      }
      else await loadQueue({ preserveSelection: true, renumberedKeys });
    } catch {
      setError("The check numbers were saved, but the list didn't refresh. Close and reopen Print checks to see them.");
    } finally {
      setSavingNumbers(false);
    }
  };

  const confirmLeaveWithNumbers = (): boolean =>
    !hasUnsavedNumbers || window.confirm('Leave without saving the check-number changes?');

  const requestClose = (): void => {
    if (savingNumbers) return;
    if (hasUnsavedNumbers && !window.confirm('Discard the unsaved check-number changes?')) return;
    discardNumberChanges();
    onOpenChange(false);
  };

  const prepareNewPackage = useCallback(async (replacement: boolean) => {
    const workspaceToken = workspaceRequestRef.current;
    previewRequestRef.current += 1;
    setSelected(new Set());
    setRun(null);
    setGeneration(null);
    setGenerationStartedAt(null);
    setReplacementMode(replacement);
    setArtifactVerified(false);
    setPreviewExpanded(false);
    revokePreview();
    setSourceFilter('all');
    setStatusFilter('all');
    setError(null);
    try {
      await loadQueue();
    } catch (err) {
      if (workspaceToken === workspaceRequestRef.current) setError(err instanceof Error ? err.message : 'Could not refresh the current checks.');
    }
  }, [loadQueue, revokePreview, setError]);

  const generate = async (): Promise<void> => {
    const printerProfile = queue?.meta.printer_profile;
    // A pending printer change would leave the package with the previous printer's calibration.
    if (generationRequestRef.current || selectedItems.length === 0 || !printerProfile || hasUnsavedNumbers || hasNumberErrors || savingNumbers || printerChangePendingRef.current) return;
    const workspaceToken = workspaceRequestRef.current;
    generationRequestRef.current = true;
    setStartingGeneration(true);
    setError(null);
    setGenerationStartedAt(Date.now());
    try {
      const pendingRequest = pendingGenerationKeyRef.current?.signature === generationInputSignature
        ? pendingGenerationKeyRef.current
        : { signature: generationInputSignature, key: newIdempotencyKey() };
      pendingGenerationKeyRef.current = pendingRequest;
      const response = await checksApi.createPrintGeneration(payPeriodId, {
        idempotencyKey: pendingRequest.key,
        payrollItemIds: selectedItems.filter((item) => item.source_type === 'payroll_item').map((item) => item.source_id),
        nonEmployeeCheckIds: selectedItems.filter((item) => item.source_type === 'non_employee_check').map((item) => item.source_id),
        startingSlot,
        printerProfileId: printerProfile.id,
        printerProfileLockVersion: printerProfile.lock_version,
      });
      if (workspaceToken !== workspaceRequestRef.current) return;
      setGeneration(response.check_print_generation);
      pendingGenerationKeyRef.current = null;
      if (response.check_print_generation.status === 'ready' && response.check_print_generation.check_print_run_id) {
        onPackageGenerated();
        try {
          await refreshRuns(response.check_print_generation.check_print_run_id, false, workspaceToken);
          if (workspaceToken !== workspaceRequestRef.current) return;
          await loadQueue();
          if (workspaceToken !== workspaceRequestRef.current) return;
        } catch (runError) {
          if (workspaceToken === workspaceRequestRef.current) {
            setError(runError instanceof Error
              ? `The package is ready, but its saved record could not be loaded: ${runError.message}`
              : 'The package is ready, but its saved record could not be loaded.');
          }
        }
      }
    } catch (err) {
      if (workspaceToken !== workspaceRequestRef.current) return;
      const active = await checksApi.activePrintGeneration(payPeriodId).catch(() => null);
      if (workspaceToken !== workspaceRequestRef.current) return;
      if (active?.check_print_generation) {
        setGeneration(active.check_print_generation);
        setGenerationStartedAt(new Date(active.check_print_generation.created_at).getTime());
        pendingGenerationKeyRef.current = null;
      } else {
        setGeneration(null);
        setError(err instanceof Error ? err.message : 'Could not start package generation. Your selection is unchanged.');
      }
    } finally {
      if (workspaceToken === workspaceRequestRef.current) {
        generationRequestRef.current = false;
        setStartingGeneration(false);
      }
    }
  };

  // One printer change at a time, whether it chooses a printer from the
  // dropdown or the printer manager, or creates one there. The guard is taken
  // before anything is sent, and stays on across closing and reopening this
  // window until the request settles, so Generate can't use the previous
  // printer. A change that outlived its dialog session selects nothing in the new one.
  const changePrinter = async (resolveProfile: () => Promise<PrinterProfile>): Promise<void> => {
    if (!queue || editingLocked) return;
    if (savingNumbers) throw new Error('Wait for the check numbers to finish saving, then choose the printer again.');
    if (printerChangePendingRef.current) throw new Error('Another printer change is still saving. Try again in a moment.');
    printerChangePendingRef.current = true;
    setPrinterChangePending(true);
    const selectionToken = ++printerSelectionRef.current;
    const workspaceToken = workspaceRequestRef.current;
    const stillCurrent = (): boolean => selectionToken === printerSelectionRef.current && workspaceToken === workspaceRequestRef.current;
    const stockType = queue.meta.check_stock_type;
    setError(null);
    try {
      const profile = await resolveProfile();
      if (!stillCurrent()) return;
      await printerProfilesApi.selectForMe(stockType, profile.id);
      if (!stillCurrent()) return;
      await loadQueue({ preserveSelection: true, preserveDrafts: true });
      if (!stillCurrent()) return;
      await loadPrinterProfiles().catch(() => undefined);
    } catch (err) {
      if (stillCurrent() && !(err instanceof PrinterCreatedButNotSelectedError)) setError(err instanceof Error ? err.message : 'Could not select the printer profile.');
      throw err;
    } finally {
      if (selectionToken === printerSelectionRef.current) {
        printerChangePendingRef.current = false;
        setPrinterChangePending(false);
      }
    }
  };

  const selectPrinterProfile = (profile: PrinterProfile): Promise<void> => changePrinter(async () => profile);

  const createPrinterProfile = (input: Partial<PrinterProfile>): Promise<void> => {
    let created = false;
    const workspaceToken = workspaceRequestRef.current;
    return changePrinter(async () => {
      const response = await printerProfilesApi.create(input);
      created = true;
      if (workspaceToken === workspaceRequestRef.current) {
        setPrinterProfiles((current) => [...current, response.printer_profile].sort((a, b) => a.name.localeCompare(b.name)));
      }
      return response.printer_profile;
    }).catch((err: unknown) => {
      if (!created || err instanceof PrinterCreatedButNotSelectedError) throw err;
      throw new PrinterCreatedButNotSelectedError(err instanceof Error ? err.message : '');
    });
  };

  const download = async (): Promise<void> => {
    if (!run) return;
    setBusyAction('download');
    setError(null);
    try {
      const result = await checksApi.printRunPdf(run.id, 'attachment');
      const url = URL.createObjectURL(result.blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = result.filename || run.filename;
      link.click();
      setArtifactVerified(true);
      window.setTimeout(() => URL.revokeObjectURL(url), 100);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not download the check package.');
    } finally {
      setBusyAction(null);
    }
  };

  const print = (): void => {
    if (!run || !previewUrl || !artifactVerified || !['prepared', 'confirmed'].includes(run.confirmation_state)) return;
    // Open the original verified file; the canvas is for inspection, not stock printing.
    window.open(previewUrl, '_blank', 'noopener,noreferrer');
  };

  return (
    <>
      <Dialog open={open} onOpenChange={(nextOpen) => nextOpen ? onOpenChange(true) : requestClose()} dismissOnEscape={!savingNumbers}>
        <DialogContent className="dialog-wide flex h-[calc(100dvh-2rem)] max-h-[calc(100dvh-2rem)] min-w-0 flex-col overflow-hidden p-0 sm:h-[94dvh] sm:max-h-[94dvh]">
          <DialogHeader className="border-b border-neutral-800 bg-neutral-950 px-4 py-4 text-white sm:px-6 sm:py-5">
            <div className="flex items-start justify-between gap-5 pr-8">
              <div>
                <DialogTitle className="text-xl text-white">Print checks</DialogTitle>
                <DialogDescription className="mt-1 max-w-3xl text-neutral-300">Generate and save an exact package. That prepares the selected checks; print the saved PDF when ready.</DialogDescription>
              </div>
              {queue && <div className="hidden shrink-0 font-mono text-xs text-neutral-400 sm:block">{queue.meta.check_stock_type.replaceAll('_', ' ').toUpperCase()}</div>}
            </div>
          </DialogHeader>

          {initialLoading ? <CheckPrintWorkspaceSkeleton /> : (
            <div className="min-h-0 flex-1 overflow-y-auto">
              <div className="grid min-w-0 lg:grid-cols-[minmax(0,1fr)_390px]">
                <section className="min-w-0 border-r border-neutral-200 p-4 sm:p-5 lg:p-6">
                  <div className="mb-5 rounded-2xl border border-blue-200 bg-blue-50 px-4 py-3">
                    <div className="flex items-start gap-3">
                      <FileLock2 aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-blue-700" />
                      <div><p className="text-sm font-semibold text-blue-950">A generated package is a saved snapshot</p><p className="mt-1 text-xs leading-5 text-blue-800">It keeps the selected checks, amounts, payee details, and printer calibration from the moment it was generated. If check details change, generate a new package before recording issuance or payment.</p></div>
                    </div>
                  </div>

                  <div className="mb-4 flex flex-wrap items-center justify-between gap-3">
                    <div className="flex flex-wrap gap-2">
                      {(['all', 'employee', 'non_employee'] as SourceFilter[]).map((value) => (
                        <Button key={value} size="sm" variant={sourceFilter === value ? 'default' : 'outline'} onClick={() => setSourceFilter(value)}>{value === 'all' ? 'All checks' : value === 'employee' ? 'Employees' : 'Non-employees'}</Button>
                      ))}
                      <select aria-label="Check status" className="min-h-9 rounded-full border border-neutral-300 bg-white px-3 text-sm" value={statusFilter} onChange={(event) => setStatusFilter(event.target.value as StatusFilter)}><option value="unprepared">Not prepared</option><option value="prepared">Prepared or later</option><option value="all">All statuses</option></select>
                    </div>
                  </div>
                  <div role="group" aria-label="Choose checks" className="mb-4 flex flex-wrap gap-2">
                    <Button variant="outline" disabled={editingLocked || allSelectableItems.length === 0 || allSelectableSelected} onClick={() => addToSelection(allSelectableItems)}>{filtersApplied ? 'Select all shown' : 'Select all checks'} ({allSelectableItems.length})</Button>
                    {unpreparedSelectableItems.length > 0 && unpreparedSelectableItems.length < allSelectableItems.length && <Button variant="outline" disabled={editingLocked} onClick={() => addToSelection(unpreparedSelectableItems)}>Select not prepared ({unpreparedSelectableItems.length})</Button>}
                    <Button variant="ghost" disabled={editingLocked || selected.size === 0} onClick={() => setSelected(new Set())}>Clear selection</Button>
                  </div>

                  <p className="mb-3 text-sm text-neutral-600">Make sure each check number matches the paper in your printer. The saved package uses exactly the numbers shown here.</p>
                  {everythingPrepared && selected.size === 0 && (
                    <div className="mb-4 flex flex-col gap-3 rounded-xl border border-blue-200 bg-blue-50 px-4 py-3 text-sm leading-5 text-blue-950 sm:flex-row sm:items-center sm:justify-between">
                      <p><span className="font-semibold">Every check here is already in a saved package.</span> To print them again, select all of them and save a new package.{filtersApplied ? ' This also shows every check again, so you can see what you are printing.' : ''}</p>
                      {/* Selecting everything clears the filters, so no selected check is hidden from the list or the number fill. */}
                      <Button className="shrink-0" onClick={() => { setSourceFilter('all'); setStatusFilter('all'); addToSelection((queue?.items || []).filter((item) => item.eligible)); }}>{previouslyPreparedCount === 1 ? (filtersApplied ? 'Show and select this check' : 'Select this check') : `${filtersApplied ? 'Show and select' : 'Select'} all ${previouslyPreparedCount} checks`}</Button>
                    </div>
                  )}
                  {!editingLocked && fillCandidates.length > 0 && (
                    <div className="mb-4 rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-3">
                      <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
                        <label className="block min-w-0 sm:w-56">
                          <span className="mb-1 flex items-center gap-1.5 text-sm font-semibold text-neutral-800"><ListOrdered aria-hidden="true" className="h-4 w-4" />Number checks starting from</span>
                          <input type="text" inputMode="numeric" value={fillStart} onChange={(event) => { setFillStart(event.target.value); setFillError(null); }} onKeyDown={(event) => { if (event.key === 'Enter') { event.preventDefault(); fillNumbers(); } }} placeholder="e.g. 03127" aria-describedby="check-number-fill-help" aria-invalid={Boolean(fillError)} className={controlClassName('font-mono font-semibold')} disabled={savingNumbers} />
                        </label>
                        <Button variant="outline" onClick={fillNumbers} disabled={savingNumbers || !fillStart.trim() || fillTargets.length === 0}>Fill {fillTargets.length} number{fillTargets.length === 1 ? '' : 's'}</Button>
                      </div>
                      <p id="check-number-fill-help" className="mt-2 text-xs leading-5 text-neutral-600">Numbers the {selected.size > 0 ? 'selected' : 'listed'} checks in the order shown, top to bottom{selected.size > 0 ? '' : filtersApplied ? ' (only the checks these filters show)' : ''}. Nothing is saved until you review the numbers and choose Save check numbers.</p>
                      {fillSkippedPrinted > 0 && <p className="mt-1 text-xs leading-5 text-neutral-700">Leaves out {fillSkippedPrinted} non-employee check{fillSkippedPrinted === 1 ? ' that was' : 's that were'} already printed. A printed non-employee check keeps its number.</p>}
                      {fillError && <p role="alert" className="mt-1 text-sm font-medium text-red-700">{fillError}</p>}
                    </div>
                  )}
                  {!run && previouslyPreparedCount > 0 && !(everythingPrepared && selected.size === 0) && (
                    <div className={`mb-4 rounded-xl border px-4 py-3 text-sm leading-5 ${selectedPreviouslyPreparedCount > 0 ? 'border-amber-300 bg-amber-50 text-amber-950' : 'border-neutral-200 bg-neutral-50 text-neutral-700'}`}>
                      {selectedPreviouslyPreparedCount > 0
                        ? `${selectedPreviouslyPreparedCount} selected check${selectedPreviouslyPreparedCount === 1 ? ' was' : 's were'} prepared before. Review the selection before generating another package.`
                        : `${previouslyPreparedCount} check${previouslyPreparedCount === 1 ? ' was' : 's were'} prepared before. They remain available for another package but are not selected automatically. Use Select all checks to include them, or tick them one by one.`}
                    </div>
                  )}
                  {hasUnsavedNumbers && (
                    <div className={`mb-4 rounded-xl border px-4 py-3 ${numberSaveError ? 'border-red-300 bg-red-50' : 'border-amber-300 bg-amber-50'}`}>
                      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                        <div><p className="text-sm font-semibold text-amber-950">{numberChanges.length} unsaved check-number change{numberChanges.length === 1 ? '' : 's'}</p><p className="mt-0.5 text-xs text-amber-800">{hasNumberErrors ? 'Fix the numbers marked in red, then save.' : 'Save these numbers before you save the package.'}</p></div>
                        <div className="flex flex-wrap gap-2"><Button variant="outline" onClick={discardNumberChanges} disabled={savingNumbers}>Discard</Button><Button loading={savingNumbers} loadingLabel="Saving…" onClick={() => void saveNumberChanges()} disabled={hasNumberErrors || printerChangePending}>Save check numbers</Button></div>
                      </div>
                      {numberSaveError && <p role="alert" className="mt-3 border-t border-red-200 pt-3 text-sm leading-5 text-red-900"><span className="font-semibold">Not saved.</span> {numberSaveError}. {Object.keys(savedNumberFieldErrors).length > 0 ? 'Change the number marked in red, then save again.' : 'Nothing was changed. Fix the numbers, then save again.'}</p>}
                    </div>
                  )}

                  <div className="min-w-0 overflow-hidden rounded-2xl border border-neutral-200">
                    {mobileCheckList && <div className="divide-y divide-neutral-100" aria-label="Checks available for this package">
                      {visibleItems.map((item) => (
                        <div key={item.key} className={`min-w-0 space-y-3 p-4 ${selected.has(item.key) ? 'bg-blue-50/70' : 'bg-white'}`}>
                          <div className="flex min-w-0 items-start gap-3">
                            <input type="checkbox" className="mt-1 h-5 w-5 shrink-0" checked={selected.has(item.key)} disabled={!item.eligible || editingLocked} onChange={() => toggle(item)} aria-label={`Select check ${item.check_number}`} />
                            <div className="min-w-0 flex-1">
                              <div className="flex flex-wrap items-start justify-between gap-x-2 gap-y-1">
                                <p className="min-w-0 break-words text-sm font-semibold text-neutral-900">{item.payee}</p>
                                <p className="shrink-0 font-mono text-sm font-semibold text-neutral-950">{formatCurrency(item.amount)}</p>
                              </div>
                              <p className="mt-1 text-xs text-neutral-600">{item.kind_label}</p>
                            </div>
                          </div>
                          <div className="flex min-w-0 flex-wrap items-end justify-between gap-3 pl-8">
                            <div><p className="mb-1 text-xs font-medium text-neutral-600">Check number</p><InlineCheckNumberField value={draftNumbers[item.key] ?? item.check_number ?? ''} ariaLabel={`Check number for ${item.payee}`} disabled={editingLocked || item.status === 'voided' || savingNumbers} allowBlank={item.source_type === 'non_employee_check'} dirty={numberChanges.some((changed) => changed.key === item.key)} error={fieldError(item.key)} onChange={(value) => setDraftNumbers((current) => ({ ...current, [item.key]: value }))} onReset={() => setDraftNumbers((current) => ({ ...current, [item.key]: item.check_number || '' }))} /></div>
                            {statusBadge(item)}
                          </div>
                          {item.disabled_reason && <p className="pl-8 text-xs text-red-600">{item.disabled_reason}</p>}
                        </div>
                      ))}
                    </div>}
                    {!mobileCheckList && <div className="min-w-0 overflow-x-auto">
                    <table className="w-full min-w-[680px] text-left text-sm">
                      <thead className="bg-neutral-50 text-xs text-neutral-500"><tr><th className="w-10 p-3"/><th className="p-3">Check</th><th className="p-3">Payee</th><th className="p-3">Type</th><th className="p-3">Status</th><th className="p-3 text-right">Amount</th></tr></thead>
                      <tbody className="divide-y divide-neutral-100">
                        {visibleItems.map((item) => (
                          <tr key={item.key} className={selected.has(item.key) ? 'bg-blue-50/70' : 'bg-white'}>
                            <td className="p-3"><input type="checkbox" checked={selected.has(item.key)} disabled={!item.eligible || editingLocked} onChange={() => toggle(item)} aria-label={`Select check ${item.check_number}`} /></td>
                            <td className="p-3 text-neutral-900"><InlineCheckNumberField value={draftNumbers[item.key] ?? item.check_number ?? ''} ariaLabel={`Check number for ${item.payee}`} disabled={editingLocked || item.status === 'voided' || savingNumbers} allowBlank={item.source_type === 'non_employee_check'} dirty={numberChanges.some((changed) => changed.key === item.key)} error={fieldError(item.key)} onChange={(value) => setDraftNumbers((current) => ({ ...current, [item.key]: value }))} onReset={() => setDraftNumbers((current) => ({ ...current, [item.key]: item.check_number || '' }))} /></td>
                            <td className="p-3"><div className="font-medium text-neutral-900">{item.payee}</div>{item.disabled_reason && <div className="text-xs text-danger-700">{item.disabled_reason}</div>}</td>
                            <td className="p-3 text-neutral-600">{item.kind_label}</td><td className="p-3">{statusBadge(item)}</td><td className="p-3 text-right font-mono font-semibold">{formatCurrency(item.amount)}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                    </div>}
                    {visibleItems.length === 0 && <div className="p-10 text-center text-sm text-neutral-500">{queue?.items.length ? 'No checks match these filters.' : 'No checks are available for this pay period.'}{queue?.items.length && (statusFilter !== 'all' || sourceFilter !== 'all') ? <button type="button" className="mt-2 block w-full font-semibold text-blue-700" onClick={() => { setStatusFilter('all'); setSourceFilter('all'); }}>Show all checks</button> : null}</div>}
                  </div>
                </section>

                <aside className="min-w-0 space-y-4 bg-neutral-50 p-4 sm:p-5 lg:sticky lg:top-0 lg:self-start">
                  {generation && <OperationStatusPanel generation={generation} showLongRunningHint={showLongRunningHint} onRetry={() => void generate()} retryDisabled={hasUnsavedNumbers || hasNumberErrors || savingNumbers || printerChangePending} />}

                  <section aria-label="Printer" className={`rounded-2xl border bg-white p-4 ${!run && !printerName ? 'border-amber-300' : run ? 'border-neutral-200' : 'border-blue-300 ring-1 ring-blue-100'}`}>
                    <div className="flex items-center gap-2 text-sm font-semibold text-neutral-900"><Printer aria-hidden="true" className="h-4 w-4" />{run ? 'Printer saved in this package' : 'Printing on'}</div>
                    {run ? (
                      <div className="mt-2"><p className="font-semibold text-neutral-950">{run.printer_profile_name || 'Legacy company calibration'}</p><p className="mt-1 text-xs leading-5 text-neutral-500">Package snapshot{run.printer_profile_lock_version !== null ? ` · profile version ${run.printer_profile_lock_version}` : ''}. Later profile edits do not change this PDF.</p></div>
                    ) : (
                      <>
                        <p className="mt-2 text-lg font-bold text-neutral-950" data-testid="selected-printer">{printerName ?? 'No printer chosen yet'}</p>
                        <p className="mt-1 text-xs leading-5 text-neutral-600">The package is lined up for this printer. Using a different printer? Change it before you save the package.</p>
                        <select aria-label="Printer profile" className={controlClassName('mt-3 font-medium')} value={queue?.meta.printer_profile?.id ?? ''} onChange={(event) => { const profile = compatibleProfiles.find((candidate) => candidate.id === Number(event.target.value)); if (profile) void selectPrinterProfile(profile); }} disabled={!queue || generationInProgress || printerChangePending || savingNumbers}>
                          <option value="" disabled>Select a calibrated printer…</option>{compatibleProfiles.map((profile) => <option key={profile.id} value={profile.id}>{profile.name}</option>)}
                        </select>
                        <p className="mt-2 text-xs leading-5 text-neutral-500">Printers are shared by your organization. Your choice applies only to you.</p>
                        <Button variant="outline" className="mt-3 w-full gap-1.5" onClick={() => setProfileManagerOpen(true)} disabled={!queue || generationInProgress || savingNumbers}><Settings2 className="h-4 w-4" />{printerName ? 'Change or add a printer' : 'Choose or add a printer'}</Button>
                        {profileLoadError && <div className="mt-3 rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-xs text-red-900"><p>{profileLoadError}</p><Button className="mt-2" size="sm" variant="outline" loading={retryingProfiles} loadingLabel="Retrying…" onClick={() => { const workspaceToken = workspaceRequestRef.current; setRetryingProfiles(true); void loadPrinterProfiles().catch(() => undefined).finally(() => { if (workspaceToken === workspaceRequestRef.current) setRetryingProfiles(false); }); }}>Retry printer profiles</Button></div>}
                        {!queue?.meta.printer_profile && <p className="mt-3 rounded-xl border border-amber-200 bg-amber-50 px-3 py-2 text-sm font-medium text-amber-900">Choose or add a printer before you save the package.</p>}
                      </>
                    )}
                    <CheckPrintingSetupLink className="mt-3 w-full" onBeforeNavigate={confirmLeaveWithNumbers} />
                  </section>

                  <section className="rounded-2xl border border-neutral-200 bg-white p-4">
                    <div className="text-xs font-semibold tracking-[0.16em] text-neutral-500">Package summary</div>
                    <div className="mt-4 grid grid-cols-2 gap-3"><div><div className="text-xs text-neutral-500">{run ? 'Checks in package' : 'Selected'}</div><div className="text-2xl font-bold text-neutral-950">{run?.selected_count ?? selectedItems.length}</div></div><div><div className="text-xs text-neutral-500">Total value</div><div className="text-xl font-bold text-neutral-950">{formatCurrency(packageTotal)}</div></div></div>
                    {replacementMode && !run && <p className="mt-3 rounded-lg bg-amber-50 px-3 py-2 text-xs leading-5 text-amber-900">Review the current checks and printer profile. Generating will save a new replacement; the outdated package stays in history.</p>}
                    {queue?.meta.check_stock_type === 'first_hawaiian_4up' && !run && <div className="mt-5 border-t border-neutral-100 pt-4"><div className="mb-2 text-sm font-semibold text-neutral-800">First sheet starts at slot</div><div className="grid grid-cols-4 gap-2">{[1, 2, 3, 4].map((slot) => <button type="button" key={slot} disabled={generationInProgress} onClick={() => setStartingSlot(slot)} className={`rounded-lg border py-3 font-mono font-bold ${startingSlot === slot ? 'border-blue-700 bg-blue-700 text-white' : 'border-neutral-200 bg-white text-neutral-700'}`}>{slot}</button>)}</div><p className="mt-2 text-xs text-neutral-500">Estimated stock: {sheetCount} sheet{sheetCount === 1 ? '' : 's'}.</p></div>}
                  </section>

                  {run && (
                    <section className="overflow-hidden rounded-2xl border border-neutral-200 bg-white">
                      <div className="border-b border-neutral-100 p-4">
                        <div className="flex items-start justify-between gap-3"><div><div className="font-semibold text-neutral-950">Package #{run.id}</div><div className="mt-1 text-xs text-neutral-500">Generated {formatGuamDateTime(run.generated_at)} {run.created_by_name ? `by ${run.created_by_name}` : ''}</div></div>{packageBadge(run)}</div>
                        <dl className="mt-4 grid grid-cols-2 gap-x-4 gap-y-3 text-xs"><div><dt className="text-neutral-500">Checks</dt><dd className="mt-0.5 font-semibold text-neutral-900">{run.selected_count} · {packageRange}</dd></div><div><dt className="text-neutral-500">Total</dt><dd className="mt-0.5 font-semibold text-neutral-900">{formatCurrency(packageTotal)}</dd></div><div className="col-span-2"><dt className="text-neutral-500">Printer snapshot</dt><dd className="mt-0.5 font-semibold text-neutral-900">{run.printer_profile_name || 'Legacy calibration'}{run.printer_profile_lock_version !== null ? ` · version ${run.printer_profile_lock_version}` : ''}</dd></div></dl>
                      </div>
                      {open && previewBlob ? <div><div className="flex justify-end border-b border-neutral-100 p-2"><Button size="sm" variant="secondary" onClick={() => setPreviewExpanded(true)} className="gap-1.5 max-sm:min-h-[44px]"><Maximize2 className="h-3.5 w-3.5" /> Enlarge</Button></div><PdfDocumentView blob={previewBlob} className="h-96 flex-none" /></div> : <div><PdfPreviewPlaceholder loading={busyAction === 'preview'} />{busyAction !== 'preview' && <div className="border-b border-neutral-100 p-3 text-center"><Button size="sm" variant="outline" onClick={() => void loadPreview(run)}>Retry preview</Button></div>}</div>}
                      <div className="border-t border-blue-100 bg-blue-50 px-4 py-3 text-xs leading-5 text-blue-950"><span className="font-semibold">Printer setup:</span> Open the original saved PDF to print. Letter paper, Actual Size / 100% scale, headers and footers off. Never use Fit or Shrink. Download it if your browser cannot open the PDF.</div>
                      <div className="grid grid-cols-1 gap-2 p-4 sm:grid-cols-2"><Button onClick={print} disabled={!previewUrl || !artifactVerified || !['prepared', 'confirmed'].includes(run.confirmation_state)}>Open saved PDF to print</Button><Button variant="outline" loading={busyAction === 'download'} loadingLabel="Preparing…" onClick={() => void download()}>Download</Button></div>
                      {['prepared', 'confirmed'].includes(run.confirmation_state) && (
                        <div className="border-t border-neutral-100 px-4 py-4 text-sm">
                          <p className="font-semibold text-neutral-950">What to do next</p>
                          <ol className="mt-2 list-decimal space-y-1 pl-5 leading-6 text-neutral-700">
                            <li>Choose <strong>Open saved PDF to print</strong> and print it on your check paper.</li>
                            <li>Look over the printed checks.</li>
                            <li>After you hand each check over, close this window and choose <strong>Record Issued</strong> for it on the Checks list.</li>
                          </ol>
                          <p className="mt-2 text-xs leading-5 text-neutral-600">Non-employee checks, such as the Treasurer of Guam tax check, are recorded as paid from Checks &amp; payments.</p>
                        </div>
                      )}
                      {run.confirmation_state === 'outdated' && <div className="border-t border-amber-200 bg-amber-50 px-4 py-3 text-xs leading-5 text-amber-950"><div className="flex items-start gap-2"><TriangleAlert className="mt-0.5 h-4 w-4 shrink-0" /><span><strong>This package is outdated.</strong> {run.confirmation_issue} Generate a replacement from current data.</span></div></div>}
                      {run.confirmation_state === 'legacy' && <div className="border-t border-amber-200 bg-amber-50 px-4 py-3 text-xs leading-5 text-amber-950">This older package did not prepare its checks. Generate a new package before recording issuance or payment.</div>}
                      <details className="border-t border-neutral-100 px-4 py-3 text-xs text-neutral-600"><summary className="cursor-pointer font-semibold text-neutral-700">Audit details</summary><div className="mt-2 space-y-1 break-all font-mono"><p>File: {run.filename}</p><p>SHA-256: {run.sha256}</p><p>Bytes: {run.byte_size.toLocaleString()}</p></div></details>
                    </section>
                  )}

                  {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}

                  {runs.length > 0 && (
                    <section className="overflow-hidden rounded-2xl border border-neutral-200 bg-white">
                      <div className="border-b border-neutral-100 px-4 py-3"><div className="flex items-center gap-2 text-sm font-semibold text-neutral-900"><Clock3 className="h-4 w-4" />Saved package history</div><p className="mt-1 text-xs text-neutral-500">Every package is retained as an immutable payroll record.</p></div>
                      <div className="divide-y divide-neutral-100">{runs.map((savedRun) => <button key={savedRun.id} type="button" onClick={() => requestOpenSavedRun(savedRun)} disabled={busyAction === 'preview' || savingNumbers} className={`flex w-full items-center justify-between gap-2 px-4 py-4 text-left transition-colors hover:bg-neutral-50 ${run?.id === savedRun.id ? 'bg-blue-50' : ''}`}><span><span className="block text-sm font-semibold text-neutral-900">Package #{savedRun.id} · {savedRun.selected_count} checks</span><span className="mt-1 block text-xs text-neutral-600">{formatGuamDateTime(savedRun.generated_at)}</span></span>{packageBadge(savedRun)}</button>)}</div>
                    </section>
                  )}
                </aside>
              </div>
            </div>
          )}

          <DialogFooter className="shrink-0 border-t border-neutral-200 bg-white px-4 py-3 sm:px-6 sm:py-4">
            {generationActive && <p className="mr-auto self-center text-xs text-neutral-500">Safe to close — generation will continue in the background.</p>}
            {!run && !generationActive && <p className="mr-auto self-center text-sm text-neutral-700">{printerName ? <>Printer: <strong>{printerName}</strong></> : <span className="font-medium text-amber-800">Choose a printer first</span>}</p>}
            <Button variant="outline" onClick={requestClose}>Close</Button>
            {!run && !generationActive && <Button loading={startingGeneration} loadingLabel="Starting generation…" onClick={() => void generate()} disabled={selectedItems.length === 0 || !queue?.meta.printer_profile || savingNumbers || hasUnsavedNumbers || printerChangePending}>{replacementMode ? 'Generate replacement package' : 'Generate and save package'}</Button>}
            {generationActive && <Button loading loadingLabel="Generating package…">Generating package…</Button>}
            {run && run.confirmation_state !== 'outdated' && <Button variant="outline" onClick={() => void prepareNewPackage(false)} className="gap-2"><Plus className="h-4 w-4" />Create another package</Button>}
            {run?.confirmation_state === 'outdated' && <Button onClick={() => void prepareNewPackage(true)}>Generate replacement package</Button>}
          </DialogFooter>
        </DialogContent>
      </Dialog>

      {queue && <PrinterProfileManagerDialog open={profileManagerOpen} stockType={queue.meta.check_stock_type} profiles={compatibleProfiles} selectedProfileId={queue.meta.printer_profile?.id ?? null} selectionPending={printerChangePending || savingNumbers} onOpenChange={setProfileManagerOpen} onSelected={selectPrinterProfile} onCreate={createPrinterProfile} onBeforeNavigate={confirmLeaveWithNumbers} />}

      <Dialog open={previewExpanded && Boolean(previewUrl)} onOpenChange={setPreviewExpanded} dismissOnEscape={busyAction !== 'download'}>
        <DialogContent className="dialog-wide flex h-[94dvh] max-h-[94dvh] flex-col overflow-hidden p-0">
          <DialogHeader className="border-b border-neutral-800 bg-neutral-950 px-6 py-4 text-white"><div className="flex items-center justify-between gap-6 pr-8"><div className="min-w-0"><DialogTitle className="text-lg text-white">Inspect package #{run?.id}</DialogTitle><DialogDescription className="mt-1 flex items-center gap-1.5 text-neutral-300"><ShieldCheck className="h-3.5 w-3.5 text-emerald-400" />Saved package verified · Print this PDF when ready.</DialogDescription></div><div className="hidden shrink-0 items-center gap-2 text-xs text-neutral-400 sm:flex"><CheckCircle2 className="h-4 w-4 text-emerald-400" />{run?.selected_count} CHECK{run?.selected_count === 1 ? '' : 'S'}</div></div></DialogHeader>
          {open && previewBlob && <PdfDocumentView blob={previewBlob} />}
          <DialogFooter className="border-t border-neutral-200 bg-white px-6 py-4"><Button variant="outline" onClick={() => setPreviewExpanded(false)}>Return to package</Button><Button variant="outline" onClick={print} disabled={!previewUrl || !artifactVerified || !run || !['prepared', 'confirmed'].includes(run.confirmation_state)} className="gap-2"><Printer className="h-4 w-4" />Open saved PDF to print</Button><Button variant="outline" loading={busyAction === 'download'} loadingLabel="Preparing…" onClick={() => void download()} className="gap-2"><Download className="h-4 w-4" />Download</Button></DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
