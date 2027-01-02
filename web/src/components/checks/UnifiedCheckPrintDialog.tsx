import { forPurpose } from '@/lib/file-purpose';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { CheckCircle2, Clock3, Download, FileLock2, ListOrdered, Loader2, Maximize2, Plus, Printer, Settings2, ShieldCheck, TriangleAlert } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { controlClassName } from '@/components/ui/field-styles';
import { Button, ButtonLink } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { checksApi, printerProfilesApi, type PrinterProfile } from '@/services/api';
import type { CheckPrintGeneration, CheckPrintQueueItem, CheckPrintQueueResponse, CheckPrintRun } from '@/types';
import { formatCurrency, formatGuamDateTime } from '@/lib/utils';
import {
  OPEN_PAY_RUN_ACTION,
  REVIEW_TIME_ACTION,
  SOURCE_HOLD_BODY,
  SOURCE_HOLD_OTHER_CHECKS,
  SOURCE_HOLD_ROW_NOTE,
  SOURCE_HOLD_TITLE,
  UNCONFIRMED_NEXT_STEP_ADMIN,
  UNCONFIRMED_NEXT_STEP_OTHERS,
  paymentHoldCode,
  paymentHoldPath,
  payrollSourceHoldCode,
} from '@/lib/payrollSourceHold';
import { useCanConfirmTime } from '@/lib/useCanConfirmTime';
import { CheckPrintWorkspaceSkeleton } from './CheckPrintWorkspaceSkeleton';
import { InlineCheckNumberField } from './InlineCheckNumberField';
import { OperationStatusPanel } from './OperationStatusPanel';
import { PdfPreviewPlaceholder } from './PdfPreviewPlaceholder';
import { PdfDocumentView } from '@/components/documents/PdfPreview';
import { PrinterProfileManagerDialog } from './PrinterProfileManagerDialog';
import { saveQuickPrinter } from './saveQuickPrinter';
import { checkNumberIdentity, checkNumberNamedInError, checkNumberValidationError, checkNumberConflictHelp, nextFreeNumbersLabel, putBackCheckNumbersLabel, sequentialCheckNumbers } from './checkNumberDrafts';
import { CheckPrintingSetupLink } from './CheckPrintingSetupLink';
import { CheckNumberConflictLink } from './CheckNumberConflictLink';
import { changedChecksFromError, checkChangedMessage } from './checkChanged';
import { checkNumberConflictFromError, type CheckNumberConflict } from './paymentSaveQuestions';
import { NextCheckNumberAdvancePrompt } from './NextCheckNumberAdvancePrompt';
import { advanceConfirmation, nextCheckNumberAdvanceFromError, nextCheckNumberChangedFromError, proposedNextCheckNumber, type NextCheckNumberAdvance } from './nextCheckNumberAdvance';

interface UnifiedCheckPrintDialogProps {
  open: boolean;
  companyId?: number;
  payPeriodId: number;
  onOpenChange: (open: boolean) => void;
  onPackageGenerated: () => void;
  /** How long a printer switch (all its requests together) or a check-list reload may take before it counts as failed. */
  printerStepTimeoutMs?: number;
}

interface ApplyQueueOptions {
  preserveSelection?: boolean;
  /** Keep unsaved check numbers whose saved number didn't change (a printer switch reloads the list). */
  preserveDrafts?: boolean;
  /** Checks this window just renumbered, with the number it saved. Only that change keeps them selected. */
  renumbered?: ReadonlyMap<string, string>;
  /**
   * Numbers the person typed for a save that was refused, kept for review
   * even where someone else changed the saved number meanwhile.
   */
  keepDrafts?: ReadonlyMap<string, string>;
}

// Print checks only chooses existing printers; they are added on the Check printing setup page.
type PrinterRequest = { kind: 'select'; profile: PrinterProfile };
// A printer switch is one short, blocking step. The worksheet is read-only
// from the moment a printer is chosen or created until a fresh check list
// confirms it, or the switch fails (each request is time-limited). Every
// attempt ends in exactly one terminal state: confirmed (null), failed, or
// superseded by a newer switch or dialog session, which then owns this state.
type PrinterSwitch =
  | { status: 'switching'; label: string }
  | { status: 'checking'; label: string; text: string }
  | { status: 'failed'; label: string; message: string; request: PrinterRequest };


// A whole printer switch, and a check-list reload, each get this long.
const PRINTER_STEP_TIMEOUT_MS = 20_000;

function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = window.setTimeout(() => reject(new Error('The printer did not answer in time.')), Math.max(0, ms));
    promise.then(
      (value) => { window.clearTimeout(timer); resolve(value); },
      (reason: unknown) => { window.clearTimeout(timer); reject(reason); },
    );
  });
}

const STATUS_WORDS: Record<CheckPrintQueueItem['status'], string> = {
  pending: 'waiting for a number',
  unprinted: 'not saved yet',
  prepared: 'saved for printing',
  printed: 'printed',
  delivered: 'issued',
  paid: 'paid',
  voided: 'voided',
};

type SourceFilter = 'all' | 'employee' | 'non_employee';
type StatusFilter = 'all' | 'unprepared' | 'prepared';
type BusyAction = 'preview' | 'print' | null;

function statusBadge(item: CheckPrintQueueItem): ReactElement {
  if (item.status === 'delivered') return <Badge variant="success">Delivered</Badge>;
  if (item.status === 'paid') return <Badge variant="success">Paid</Badge>;
  if (item.status === 'voided') return <Badge variant="danger">Voided</Badge>;
  if (item.status === 'printed') return <Badge variant="success">Printed ×{item.print_count}</Badge>;
  if (item.status === 'prepared') return <Badge variant="success">Saved for printing</Badge>;
  if (item.status === 'pending') return <Badge variant="warning">Needs number</Badge>;
  return <Badge variant="warning">Not saved yet</Badge>;
}

function packageBadge(printRun: CheckPrintRun): ReactElement {
  if (printRun.confirmation_state === 'confirmed') return <Badge variant="success">Previously confirmed</Badge>;
  if (printRun.confirmation_state === 'prepared') return <Badge variant="success">Saved for printing</Badge>;
  if (printRun.confirmation_state === 'legacy') return <Badge variant="warning">Older saved checks</Badge>;
  if (printRun.confirmation_state === 'outdated') return <Badge variant="danger">Outdated</Badge>;
  return <Badge variant="success">Generated</Badge>;
}

// Reasons the check queue gives for one check on its own. Any other reason
// is a payment hold.
const SINGLE_CHECK_REASONS: ReadonlySet<string> = new Set([
  'Voided checks cannot be printed',
  'Checks with no net pay cannot be printed',
  'Assign a check number before printing',
]);

// The release holds PayrollSourceFreshness puts on a whole committed pay run,
// in plain words, with who can clear each and where. Package generation
// checks them for the whole pay run, so while one is on the queue no check on
// it can be packaged. Any other hold belongs to one paycheck and shows the
// server's own message.
//
// A stale hold is cleared on the pay run's page by someone allowed to approve
// a late-correction plan (StaffRolePolicy approve_late_time_correction:
// Organization Admin or Super Admin). An unsealed hold has no step in the app
// that clears it, so the words say so instead of sending an admin to an admin.
const UNSEALED_HOLD = 'This payroll was committed without a time record for its native hours. Review the native hours with an admin before releasing payment.';
const STALE_HOLD = 'Time changed after this payroll was committed. Record an approved late-correction plan that pays the change through one later payroll before releasing payment.';
const HOLD_RESUMES = 'Printing can resume once the hold is cleared.';
function periodHoldWords(reason: string, canClear: boolean, checks: 'paychecks' | 'checks'): string | undefined {
  if (reason === UNSEALED_HOLD) {
    return `This payroll was committed without a saved time record for its hours. To keep pay correct, these ${checks} can't be printed yet. `
      + 'No one can clear this hold in the app, administrators included: contact support and give them this pay run\'s pay date. '
      + HOLD_RESUMES;
  }
  if (reason === STALE_HOLD) {
    return `Someone changed time after this payroll was committed. To keep pay correct, these ${checks} can't be printed yet. `
      + (canClear
        ? 'You can clear it: open the pay run and record an approved late-correction plan there, which pays the change on one later payroll. '
        : 'An Organization Admin clears it by opening the pay run and recording an approved late-correction plan there, which pays the change on one later payroll. ')
      + HOLD_RESUMES;
  }
  return undefined;
}
const PERIOD_HOLD_REASONS: ReadonlySet<string> = new Set([UNSEALED_HOLD, STALE_HOLD]);
const PERIOD_HOLD_ROW_NOTE = 'Waiting for this pay run\'s payment hold. See the note at the top.';
// Row notes this dialog writes itself, never a server reason.
const ROW_NOTES: ReadonlySet<string> = new Set([PERIOD_HOLD_ROW_NOTE, SOURCE_HOLD_ROW_NOTE]);

// A pay-run hold makes every check on the queue unselectable, whatever the
// filters, so nothing the server would refuse can be chosen. The W-F holds
// (time an admin has to review, or a missing time record) only come with the
// hold rule on, and get their own row note.
// The W-F hold on one queue item: by its hold_code, or its sentence from an older API.
const itemHoldCode = (item: CheckPrintQueueItem) => payrollSourceHoldCode(item.disabled_reason, item.hold_code);

function withPeriodHold(data: CheckPrintQueueResponse): CheckPrintQueueResponse {
  const sourceHold = data.items.some((item) => itemHoldCode(item));
  if (!sourceHold && !data.items.some((item) => item.disabled_reason && PERIOD_HOLD_REASONS.has(item.disabled_reason))) return data;
  const note = sourceHold ? SOURCE_HOLD_ROW_NOTE : PERIOD_HOLD_ROW_NOTE;
  return {
    ...data,
    items: data.items.map((item) => item.eligible ? { ...item, eligible: false, disabled_reason: note } : item),
    meta: { ...data.meta, eligible: 0 },
  };
}

// A held paycheck's row shows the short W-F row note; the banner explains it.
const rowReason = (item: CheckPrintQueueItem): string | null => itemHoldCode(item) ? SOURCE_HOLD_ROW_NOTE : item.disabled_reason;

const heldReason = (item: CheckPrintQueueItem): string | null =>
  !item.eligible && item.disabled_reason && !SINGLE_CHECK_REASONS.has(item.disabled_reason) ? item.disabled_reason : null;

// The paper each stock type prints on, in plain words.
const STOCK_WORDS: Record<CheckPrintQueueResponse['meta']['check_stock_type'], string> = {
  top_check: 'Top-of-page check paper',
  bottom_check: 'Bottom-of-page check paper',
  first_hawaiian_4up: 'First Hawaiian 4-up check paper',
};

// Earlier packages stay in history and are checked independently against current check details.
const EARLIER_PACKAGES_WORDS = "Earlier files stay in Saved checks. Saving another file does not automatically mark an earlier one Outdated. The same check can appear in more than one file. Review the check numbers before printing so you don't print a check twice.";

const PREPARED_OR_LATER: ReadonlyArray<CheckPrintQueueItem['status']> = ['prepared', 'printed', 'delivered', 'paid'];
// A delivered or paid check is payment evidence; its number is not refilled.
const NUMBER_LOCKED: ReadonlyArray<CheckPrintQueueItem['status']> = ['voided', 'delivered', 'paid'];
// The server refuses to renumber a non-employee check once it is printed.
const printedNonEmployeeCheck = (item: CheckPrintQueueItem): boolean => item.source_type === 'non_employee_check' && item.status === 'printed';

function newIdempotencyKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  return `check-package-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

/** A reload after a failure keeps the ticked checks and typed numbers that still match. */
const KEEP_CHOICES: ApplyQueueOptions = { preserveDrafts: true, preserveSelection: true };

/** The server answered and said no, rather than failing or not being reached. */
function wasRefused(err: unknown): boolean {
  const status = (err as { status?: unknown } | null)?.status;
  return typeof status === 'number' && status >= 400 && status < 500;
}

export function UnifiedCheckPrintDialog({ open, companyId, payPeriodId, onOpenChange, onPackageGenerated, printerStepTimeoutMs = PRINTER_STEP_TIMEOUT_MS }: UnifiedCheckPrintDialogProps) {
  const auth = useOptionalAuth();
  const canClearStaleHold = auth?.hasCapability('approve_late_time_correction') === true;
  const canConfirmTime = useCanConfirmTime(companyId);
  const [mobileCheckList, setMobileCheckList] = useState(() => typeof window !== 'undefined'
    && typeof window.matchMedia === 'function'
    && window.matchMedia('(max-width: 767px)').matches);
  const [queue, setQueue] = useState<CheckPrintQueueResponse | null>(null);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [sourceFilter, setSourceFilterState] = useState<SourceFilter>('all');
  const [statusFilter, setStatusFilterState] = useState<StatusFilter>('all');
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
  const [quickSetupPending, setQuickSetupPending] = useState(false);
  const [quickSetupError, setQuickSetupError] = useState<string | null>(null);
  const quickSetupRef = useRef<Promise<PrinterProfile> | null>(null);
  const setupPayPeriodRef = useRef<number | null>(null);
  useEffect(() => {
    setupPayPeriodRef.current = payPeriodId;
    return () => { setupPayPeriodRef.current = null; };
  }, [payPeriodId]);
  const [profileLoadError, setProfileLoadError] = useState<string | null>(null);
  const [retryingProfiles, setRetryingProfiles] = useState(false);
  const [printerSwitch, setPrinterSwitch] = useState<PrinterSwitch | null>(null);
  // Spoken progress for screen readers; failures speak through their own alert.
  const [announcement, setAnnouncement] = useState('');
  // Waits until no printer manager holds the screen, so screen readers hear it.
  const [queuedAnnouncement, setQueuedAnnouncement] = useState<{ text: string } | null>(null);
  // The check list is reloading after "Get more checks ready"; the worksheet
  // waits for it, and stays paused if it fails.
  const [queueLoad, setQueueLoad] = useState<'loading' | 'failed' | null>(null);
  // A finished package is being opened and its checks reloaded.
  const [packageRefreshing, setPackageRefreshing] = useState(false);
  const [selectionNotice, setSelectionNotice] = useState<string | null>(null);
  const [previewUrl, setPreviewUrl] = useState<string | null>(null);
  const [previewBlob, setPreviewBlob] = useState<Blob | null>(null);
  const [previewExpanded, setPreviewExpanded] = useState(false);
  const [artifactVerified, setArtifactVerified] = useState(false);
  const [initialLoading, setInitialLoading] = useState(false);
  const [busyAction, setBusyAction] = useState<BusyAction>(null);
  // Download has its own busy state, so it never ends a preview load's.
  const [downloading, setDownloading] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [draftNumbers, setDraftNumbersState] = useState<Record<string, string>>({});
  const [savingNumbers, setSavingNumbers] = useState(false);
  const [numberSaveError, setNumberSaveError] = useState<string | null>(null);
  const [numberConflict, setNumberConflict] = useState<CheckNumberConflict | null>(null);
  // Says the save worked, until the next edit.
  const [numbersSaved, setNumbersSaved] = useState(false);
  // The next check number a confirmed save moved the counter to, for the saved message.
  const [savedNextCheckNumber, setSavedNextCheckNumber] = useState<number | null>(null);
  // A save waiting for the person to confirm moving the next check number forward.
  const [pendingAdvance, setPendingAdvance] = useState<NextCheckNumberAdvance | null>(null);
  // A confirmed save the server refused because someone else changed the next check number meanwhile.
  const [counterChanged, setCounterChanged] = useState<string | null>(null);
  const [fillStart, setFillStartState] = useState('');
  const [fillError, setFillError] = useState<string | null>(null);
  // Any edit answers a refused save, so its message goes away, and drops a
  // pending confirmation so numbers that changed are never confirmed.
  // Bumped by every edit, filter and starting-number change. A save's answer
  // that comes back after any of them may not open a question about a view
  // the person has left.
  const viewRevisionRef = useRef(0);
  const setDraftNumbers = useCallback((next: Record<string, string> | ((current: Record<string, string>) => Record<string, string>)) => {
    viewRevisionRef.current += 1;
    setNumberSaveError(null);
    setNumberConflict(null);
    setNumbersSaved(false);
    setSavedNextCheckNumber(null);
    setPendingAdvance(null);
    setCounterChanged(null);
    setDraftNumbersState(next);
  }, []);
  // Changing what the list shows, or the starting number, drops a pending
  // question, so nobody confirms changes to checks they can no longer see.
  const setSourceFilter = useCallback((value: SourceFilter) => { viewRevisionRef.current += 1; setPendingAdvance(null); setSourceFilterState(value); }, []);
  const setStatusFilter = useCallback((value: StatusFilter) => { viewRevisionRef.current += 1; setPendingAdvance(null); setStatusFilterState(value); }, []);
  const setFillStart = useCallback((value: string) => { viewRevisionRef.current += 1; setPendingAdvance(null); setFillStartState(value); }, []);
  const saveNumbersButtonRef = useRef<HTMLButtonElement>(null);
  // Set when Cancel answers the question, so focus goes back to Save check numbers.
  const restoreSaveFocusRef = useRef(false);
  const previewRequestRef = useRef(0);
  const pendingPrintWindow = useRef<Window | null>(null);
  const workspaceRequestRef = useRef(0);
  const queueRef = useRef<CheckPrintQueueResponse | null>(null);
  // Bumped by every list load and by applying a save's own list, so an older
  // response that lands late can't overwrite a newer one.
  const queueRequestRef = useRef(0);
  // Ties each printer switch's answers to the switch and dialog session that asked.
  const printerSwitchRef = useRef(0);
  const profileRequestRef = useRef(0);
  const selectedRef = useRef<Set<string>>(new Set());
  const printerRegionRef = useRef<HTMLElement>(null);
  const headerRef = useRef<HTMLDivElement>(null);
  const printerSelectRef = useRef<HTMLSelectElement>(null);
  const printerRetryRef = useRef<HTMLButtonElement>(null);
  const checksStatusRef = useRef<HTMLDivElement>(null);
  const checksReloadRef = useRef(0);
  const reloadOptionsRef = useRef<ApplyQueueOptions | undefined>(undefined);
  // The saved package on screen, for answers that arrive after another is opened.
  const openRunIdRef = useRef<number | null>(null);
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
  const editingLocked = Boolean(run) || generationInProgress || packageRefreshing;
  const queueLoading = queueLoad !== null;
  const printerBusy = printerSwitch !== null;
  const printerWorking = printerSwitch?.status === 'switching' || printerSwitch?.status === 'checking';
  // Read-only while a printer switch is open (working or failed) and while the check list reloads.
  const worksheetLocked = editingLocked || printerBusy || quickSetupPending || queueLoading;
  const compatibleProfiles = useMemo(
    () => printerProfiles.filter((profile) => profile.check_stock_type === queue?.meta.check_stock_type),
    [printerProfiles, queue?.meta.check_stock_type]
  );
  // No printer for this paper yet (and the list did load): set one up right here.
  const noPrinterYet = compatibleProfiles.length === 0 && !profileLoadError;

  const revokePreview = useCallback(() => {
    setPreviewBlob(null);
    setPreviewExpanded(false);
    setPreviewUrl((url) => {
      if (url) URL.revokeObjectURL(url);
      return null;
    });
  }, []);

  selectedRef.current = selected;
  openRunIdRef.current = run?.id ?? null;

  const applyQueue = useCallback((response: CheckPrintQueueResponse, options?: ApplyQueueOptions) => {
    const data = withPeriodHold(response);
    const previousQueue = queueRef.current;
    queueRef.current = data;
    setQueue(data);
    // With the hold rule on, a list that shows this payroll on hold also
    // closes the open copy: it can't be printed, nor one still loading.
    if (data.meta.hold_rule === 'on' && data.items.some((item) => paymentHoldCode(item.hold_code))) {
      previewRequestRef.current += 1;
      setBusyAction((action) => (action === 'preview' || action === 'print' ? null : action));
      revokePreview();
      setArtifactVerified(false);
    }
    const previousSaved = new Map((previousQueue?.items || []).map((item) => [item.key, item.check_number || '']));
    setDraftNumbersState((current) => Object.fromEntries(data.items.map((item) => {
      const saved = item.check_number || '';
      const typed = options?.keepDrafts?.get(item.key);
      if (typed !== undefined) return [item.key, typed];
      const keep = options?.preserveDrafts && current[item.key] !== undefined && previousSaved.get(item.key) === saved;
      return [item.key, keep ? current[item.key] : saved];
    })));
    if (!options?.preserveDrafts) setNumberSaveError(null);
    setPendingAdvance(null);
    if (!options?.preserveSelection) {
      setSelected(new Set(data.items.filter((item) => item.eligible && item.status === 'unprinted').map((item) => item.key)));
      return;
    }
    // A selected check stays selected only if nothing unexpected happened to
    // it: its status is unchanged, or this window renumbered it and it now
    // carries exactly that number, not prepared. Anything else (issued, paid,
    // voided, a different number) leaves the selection, and the window says why.
    const before = new Map((previousQueue?.items || []).map((item) => [item.key, item]));
    const after = new Map(data.items.map((item) => [item.key, item]));
    const kept = new Set<string>();
    const dropped: string[] = [];
    selectedRef.current.forEach((key) => {
      const previous = before.get(key);
      const next = after.get(key);
      const submitted = options.renumbered?.get(key);
      const expected = next?.eligible && previous?.payee === next.payee && previous.amount === next.amount && (submitted === undefined
        ? previous?.status === next.status && (previous?.check_number || '') === (next.check_number || '')
        : (next.check_number || '') === submitted && (next.status === previous?.status || next.status === 'unprinted'));
      if (expected) {
        kept.add(key);
        return;
      }
      const name = `#${next?.check_number || previous?.check_number || '—'} (${next?.payee || previous?.payee || 'a check'})`;
      if (!next || !next.eligible) dropped.push(`${name} can't be printed now`);
      else if (submitted !== undefined && (next.check_number || '') !== submitted) dropped.push(`${name} has a different number than the one you saved`);
      else if (submitted === undefined && (previous?.check_number || '') !== (next.check_number || '')) dropped.push(`#${previous?.check_number || '—'} (${next.payee}) was renumbered to #${next.check_number || '—'}`);
      else if (previous?.payee !== next.payee) dropped.push(`${name} has a different payee`);
      else if (previous?.amount !== next.amount) dropped.push(`${name} has a different amount`);
      else dropped.push(`${name} is now ${STATUS_WORDS[next.status]}`);
    });
    selectedRef.current = kept;
    setSelected(kept);
    if (dropped.length > 0) {
      setSelectionNotice(`${dropped.length === 1 ? 'A check was' : `${dropped.length} checks were`} taken out of the selection because ${dropped.length === 1 ? 'it' : 'they'} changed while you worked: ${dropped.join('; ')}. Look ${dropped.length === 1 ? 'it' : 'them'} over before you add ${dropped.length === 1 ? 'it' : 'them'} back.`);
    }
  }, [revokePreview]);

  // applied: whether this response became the list on screen. A newer load
  // or another dialog session makes it false, and the response is dropped.
  const loadQueue = useCallback(async (options?: ApplyQueueOptions) => {
    const workspaceToken = workspaceRequestRef.current;
    const queueToken = ++queueRequestRef.current;
    const data = await checksApi.printQueue(payPeriodId);
    const applied = workspaceToken === workspaceRequestRef.current && queueToken === queueRequestRef.current;
    if (applied) applyQueue(data, options);
    return { data, applied };
  }, [applyQueue, payPeriodId]);

  // Reloads the checks with the worksheet read-only, so a quick selection isn't
  // wiped by the fresh list. A failed or stalled reload (time-limited) keeps
  // it paused with Try again, never unlocking the older list.
  // The lock clears only when this reload's own list is the one on screen; a
  // superseded, failed or stalled reload leaves the checks paused with Try again.
  // Try again after a failed reload keeps the same choices (options) as the first try.
  const loadCurrentChecks = useCallback(async (options?: ApplyQueueOptions) => {
    reloadOptionsRef.current = options;
    const workspaceToken = workspaceRequestRef.current;
    const reloadToken = ++checksReloadRef.current;
    const current = (): boolean => workspaceToken === workspaceRequestRef.current && reloadToken === checksReloadRef.current;
    setQueueLoad('loading');
    try {
      const { applied } = await withTimeout(loadQueue(options), printerStepTimeoutMs);
      if (!current()) return;
      setQueueLoad(applied ? null : 'failed');
    } catch {
      if (!current()) return;
      queueRequestRef.current += 1; // a late answer must not land after the failure
      setQueueLoad('failed');
    }
  }, [loadQueue, printerStepTimeoutMs]);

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
      const pdf = await forPurpose('view', () => checksApi.printRunPdf(printRun.id));
      if (requestToken !== previewRequestRef.current) return;
      setPreviewUrl(URL.createObjectURL(pdf.blob));
      setPreviewBlob(pdf.blob);
      setArtifactVerified(true);
    } catch (err) {
      if (requestToken !== previewRequestRef.current) return;
      // A refusal can mean payment went on hold after the checks were loaded.
      if (wasRefused(err)) void loadQueue({ preserveDrafts: true }).catch(() => undefined);
      setError(err instanceof Error
        ? `The checks were saved, but the preview did not load: ${err.message}`
        : 'The checks were saved, but the preview did not load. Retry to view or print it.');
    } finally {
      if (requestToken === previewRequestRef.current) setBusyAction(null);
    }
  }, [loadQueue, revokePreview, setError]);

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
    setSourceFilterState('all');
    setStatusFilterState('all');
    setSavingNumbers(false);
    setPendingAdvance(null);
    setCounterChanged(null);
    setSavedNextCheckNumber(null);
    setRun(null);
    setRuns([]);
    setGeneration(null);
    setGenerationStartedAt(null);
    setStartingGeneration(false);
    setReplacementMode(false);
    setPrinterProfiles([]);
    setProfileLoadError(null);
    setRetryingProfiles(false);
    setPrinterSwitch(null);
    setAnnouncement('');
    setQueuedAnnouncement(null);
    setQueueLoad(null);
    setPackageRefreshing(false);
    setSelectionNotice(null);
    setNumbersSaved(false);
    setArtifactVerified(false);
    setBusyAction(null);
    setPreviewExpanded(false);
    revokePreview();

    setProfileManagerOpen(false);

    void (async () => {
      try {
        // Reopening Print checks while setup is finishing must load the
        // printer selection after that save, including after a lost reply.
        await quickSetupRef.current?.catch(() => undefined);
        if (requestToken !== workspaceRequestRef.current) return;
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
      printerSwitchRef.current += 1;
      pendingPrintWindow.current?.close();
      pendingPrintWindow.current = null;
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
          // Editing stays locked until the package is open and the checks reloaded.
          setPackageRefreshing(true);
          try {
            await refreshRuns(next.check_print_run_id, false, workspaceToken);
            if (workspaceToken !== workspaceRequestRef.current) return;
            await loadQueue();
            return;
          } finally {
            if (workspaceToken === workspaceRequestRef.current) setPackageRefreshing(false);
          }
        }
        if (next.status === 'failed') {
          // It may have failed because payment went on hold or a check changed,
          // so nothing can be retried until the current list is on screen.
          void loadCurrentChecks(KEEP_CHOICES);
          return;
        }
      } catch (err) {
        if (!cancelled) setError(err instanceof Error ? err.message : 'Could not check whether the PDF is ready.');
      }
      if (!cancelled) timer = window.setTimeout(() => void poll(), document.hidden ? 5000 : 1200);
    };

    timer = window.setTimeout(() => void poll(), 600);
    return () => {
      cancelled = true;
      if (timer) window.clearTimeout(timer);
    };
  }, [activeGenerationId, loadCurrentChecks, loadQueue, onPackageGenerated, open, payPeriodId, refreshRuns, setError]);

  const visibleItems = useMemo(() => (queue?.items || []).filter((item) => {
    if (sourceFilter !== 'all' && item.kind !== sourceFilter) return false;
    if (statusFilter === 'unprepared' && item.status !== 'unprinted' && item.status !== 'pending') return false;
    if (statusFilter === 'prepared' && !PREPARED_OR_LATER.includes(item.status)) return false;
    return true;
  }), [queue, sourceFilter, statusFilter]);
  const filtersApplied = sourceFilter !== 'all' || statusFilter !== 'all';
  const allSelectableItems = visibleItems.filter((item) => item.eligible);
  const releaseHolds = useMemo(() => {
    const held = (queue?.items || []).filter((item) => heldReason(item) !== null);
    // A W-F hold has its own words, chosen by code (section 4 of the design).
    const sourceHold = held.map(itemHoldCode).find((code) => code !== undefined);
    const reasons = [...new Set(held.filter((item) => !itemHoldCode(item)).map(heldReason)
      .filter((reason): reason is string => reason !== null && !ROW_NOTES.has(reason)))];
    return {
      paychecks: held.filter((item) => item.source_type === 'payroll_item').length,
      waiting: held.filter((item) => item.disabled_reason && (
        ROW_NOTES.has(item.disabled_reason) || (item.source_type === 'non_employee_check'
          && (itemHoldCode(item) || PERIOD_HOLD_REASONS.has(item.disabled_reason)))
      )).length,
      reasons,
      sourceHold,
    };
  }, [queue]);
  const { sourceHold } = releaseHolds;
  const releaseHoldWords = releaseHolds.reasons.map((reason) =>
    periodHoldWords(reason, canClearStaleHold, releaseHolds.paychecks ? 'paychecks' : 'checks') ?? reason).join(' ');
  // Hover text on the disabled buttons: the same words as the hold note.
  const holdTitleWords = sourceHold ? SOURCE_HOLD_BODY[sourceHold] : releaseHoldWords;
  // The stale hold is cleared on the pay run's page, so the banner links there.
  const holdPath = companyId ? paymentHoldPath(companyId, payPeriodId) : `/pay-periods/${payPeriodId}`;
  const staleHoldOnQueue = releaseHolds.reasons.includes(STALE_HOLD);
  const visibleHeldCount = visibleItems.filter((item) => heldReason(item) !== null).length;
  // The hold explains a disabled button only when nothing else could be chosen.
  const selectAllHeld = visibleHeldCount > 0 && allSelectableItems.length === 0;
  const unpreparedSelectableItems = allSelectableItems.filter((item) => ['unprinted', 'pending'].includes(item.status));
  const allSelectableSelected = allSelectableItems.length > 0 && allSelectableItems.every((item) => selected.has(item.key));
  const addToSelection = (items: CheckPrintQueueItem[]): void => setSelected((current) => {
    const next = new Set(current);
    items.forEach((item) => next.add(item.key));
    return next;
  });

  const selectedItems = useMemo(() => (queue?.items || []).filter((item) => selected.has(item.key)), [queue, selected]);
  const generateHeld = (releaseHolds.reasons.length > 0 || !!sourceHold) && selectedItems.length === 0 && !(queue?.items || []).some((item) => item.eligible);
  // While a hold pauses every check, the printer, numbering and slot controls
  // can't be used, so they aren't shown: one line says why instead.
  const printingPaused = !run && generateHeld;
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
  const everythingPreparedNotice = everythingPrepared && selected.size === 0;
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
    const numberOwners = new Map<string, { item: CheckPrintQueueItem; value: string }[]>();
    (queue?.items || []).forEach((item) => {
      const value = (draftNumbers[item.key] ?? item.check_number ?? '').trim();
      const validationError = checkNumberValidationError(value, item.source_type === 'non_employee_check');
      if (validationError) errors[item.key] = validationError;
      if (value && !validationError) {
        const identity = checkNumberIdentity(value);
        numberOwners.set(identity, [...(numberOwners.get(identity) || []), { item, value }]);
      }
    });
    numberOwners.forEach((owners, number) => {
      if (owners.length < 2) return;
      // Two saved spellings of one number (03128 and 3128) that nobody has touched don't lock the list.
      const touched = owners.some(({ item, value }) => value !== (item.check_number || '').trim());
      if (!touched && new Set(owners.map(({ value }) => value)).size === owners.length) return;
      // Names the other check, which a search may be hiding.
      owners.forEach(({ item }) => {
        const [other, ...more] = owners.filter((owner) => owner.item.key !== item.key);
        errors[item.key] = `Check #${number} is also on ${other.item.payee}'s check${more.length > 0 ? ` and ${more.length} more` : ''}.`;
      });
    });
    return errors;
  }, [draftNumbers, queue]);
  const hasUnsavedNumbers = numberChanges.length > 0;
  const hasNumberErrors = Object.keys(numberErrors).length > 0;
  // Why a package can't be generated right now, named plainly for Retry.
  // Generate and a failed package's Retry share it.
  const generateBlockedReason = printerWorking || quickSetupPending ? 'Wait for the printer switch to finish, then try again.'
    : printerSwitch?.status === 'failed' ? 'The printer switch did not finish. Try the switch again or keep the saved printer first.'
    : queueLoad === 'failed' ? "The current checks didn't load. Choose Try again above the checks first."
    : queueLoading ? 'Wait for the check list to finish loading.'
    : packageRefreshing ? 'Wait for the saved checks to open.'
    : !queue?.meta.printer_profile ? 'Choose a printer first.'
    : selectedItems.length === 0 ? 'Select at least one check first.'
    : savingNumbers ? 'Wait for the check numbers to finish saving.'
    : hasNumberErrors ? 'Fix the check numbers marked in red first.'
    : hasUnsavedNumbers ? 'Save or discard the check-number changes first.'
    : null;
  // A refused save that names a number marks the changed field holding it.
  const savedNumberFieldErrors = useMemo(() => {
    const named = numberSaveError ? (numberConflict?.number ?? checkNumberNamedInError(numberSaveError)) : null;
    if (!named) return {} as Record<string, string>;
    return Object.fromEntries(numberChanges
      .filter((item) => checkNumberIdentity(draftNumbers[item.key] ?? '') === checkNumberIdentity(named))
      .map((item) => [item.key, `#${named} is already used. Pick another number.`]));
  }, [draftNumbers, numberChanges, numberConflict, numberSaveError]);
  const fieldError = (key: string): string | undefined => numberErrors[key] ?? savedNumberFieldErrors[key];
  const numberedChanges = numberChanges.filter((item) => draftNumbers[item.key]?.trim());
  const suggestedNumbers = numberConflict?.suggestedNumbers ?? [];
  const offerNextNumbers = numberedChanges.length > 0 && suggestedNumbers.length === numberedChanges.length;
  const fillCandidates = visibleItems.filter((item) => !NUMBER_LOCKED.includes(item.status) && (selected.size === 0 || selected.has(item.key)));
  const fillTargets = fillCandidates.filter((item) => !printedNonEmployeeCheck(item));
  const fillSkippedPrinted = fillCandidates.length - fillTargets.length;
  const printerName = queue?.meta.printer_profile?.name ?? null;
  const offerPrinterSetup = !run && !generationActive && !generateHeld && !printerName && noPrinterYet && Boolean(queue) && !initialLoading;
  const sheetCount = queue?.meta.check_stock_type === 'first_hawaiian_4up'
    ? Math.ceil((Math.max(1, startingSlot) - 1 + selectedItems.length) / 4)
    : selectedItems.length;

  const toggle = (item: CheckPrintQueueItem): void => {
    if (!item.eligible || worksheetLocked) return;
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

  const applySuggestedNumbers = (numbers: string[]): void => {
    setDraftNumbers((current) => ({
      ...current,
      ...Object.fromEntries(numberedChanges.map((item, index) => [item.key, numbers[index]])),
    }));
    saveNumbersButtonRef.current?.focus();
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
    if (hasUnsavedNumbers && !window.confirm('Discard unsaved check numbers and open these saved checks?')) return;
    if (hasUnsavedNumbers) discardNumberChanges();
    void openSavedRun(printRun);
  };

  // confirmed: the counter change the person agreed to. Without it, a save
  // that would move the next check number forward stops and asks first.
  const saveNumberChanges = async (confirmed?: NextCheckNumberAdvance): Promise<void> => {
    // One at a time with a printer change: each reloads the list.
    if (!hasUnsavedNumbers || hasNumberErrors || worksheetLocked) return;
    const renumbered = new Map(numberChanges.map((item) => [item.key, (draftNumbers[item.key] || '').trim()]));
    if (!confirmed) {
      const current = queue?.meta.next_check_number;
      const proposed = proposedNextCheckNumber([...renumbered.values()], current);
      if (current != null && proposed != null) {
        setNumberSaveError(null);
        setPendingAdvance({ current, proposed });
        return;
      }
    }
    // A save answered after the window closed or moved to another pay period
    // belongs to that old session and is ignored.
    const workspaceToken = workspaceRequestRef.current;
    const viewRevision = viewRevisionRef.current;
    setSelectionNotice(null);
    setSavingNumbers(true);
    setError(null);
    setNumberSaveError(null);
    setNumbersSaved(false);
    setSavedNextCheckNumber(null);
    setCounterChanged(null);
    let saved: Awaited<ReturnType<typeof checksApi.updateCheckNumbers>>;
    try {
      // A standalone check's row also says the number and saved version
      // this list showed, so one renumbered or saved since isn't overwritten.
      const changes = numberChanges.map((item) => ({
        source_type: item.source_type,
        source_id: item.source_id,
        check_number: (draftNumbers[item.key] || '').trim() || null,
        ...(item.source_type === 'non_employee_check'
          ? { expected_check_number: item.check_number ?? '', expected_version: item.version ?? '' }
          : {}),
      }));
      const reason = 'Saved from the unified check-print worksheet';
      saved = confirmed
        ? await checksApi.updateCheckNumbers(payPeriodId, changes, reason, advanceConfirmation(confirmed))
        : await checksApi.updateCheckNumbers(payPeriodId, changes, reason);
    } catch (err) {
      if (workspaceToken !== workspaceRequestRef.current) return;
      // Nothing was saved. The counter moved since this list loaded (or
      // wasn't known): ask again with the server's numbers, unless the person
      // has since changed the view. Or someone moved it past this save after
      // the person confirmed: say so and reload the list, keeping the typed
      // numbers for review. Either way the server's next check number is
      // taken at once, so a failed reload can't propose the old one again.
      const advance = nextCheckNumberAdvanceFromError(err);
      const changed = advance ? null : nextCheckNumberChangedFromError(err);
      const changedChecks = advance || changed ? null : changedChecksFromError(err);
      const serverNext = advance?.current ?? changed?.current;
      if (serverNext !== undefined) takeNextCheckNumber(serverNext);
      if (advance) {
        if (viewRevision === viewRevisionRef.current) setPendingAdvance(advance);
      } else if (changedChecks) {
        // A check changed after this list showed it: nothing was saved.
        // Reload the saved numbers, keeping the typed ones, and name it.
        setPendingAdvance(null);
        // Shown like a moved counter: one sentence, no "fix the numbers".
        setCounterChanged(checkChangedMessage(changedChecks, 'saved'));
        try {
          await loadQueue({ preserveSelection: true, preserveDrafts: true, keepDrafts: renumbered });
        } catch {
          // The message stands; the server checks the numbers again on the next save.
        }
      } else if (changed) {
        setPendingAdvance(null);
        setCounterChanged(changed.message);
        try {
          await loadQueue({ preserveSelection: true, preserveDrafts: true, keepDrafts: renumbered });
        } catch {
          // The message stands; the server checks the number again on the next save.
        }
      } else {
        const conflict = checkNumberConflictFromError(err);
        // The question was about numbers that can't be used: Save comes back, ready for the next ones.
        if (conflict) setPendingAdvance(null);
        setNumberSaveError(conflict?.message ?? (err instanceof Error && err.message.trim() ? err.message : 'Could not save the check numbers.'));
        setNumberConflict(conflict);
      }
      if (workspaceToken === workspaceRequestRef.current) setSavingNumbers(false);
      return;
    }
    if (workspaceToken !== workspaceRequestRef.current) return;
    // Saved from here on; a failed refresh must not read as a failed save.
    setPendingAdvance(null);
    setNumbersSaved(true);
    // The number the server now holds, which is the one the person confirmed.
    setSavedNextCheckNumber(confirmed ? saved?.check_print_queue?.meta?.next_check_number ?? confirmed.proposed : null);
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
        applyQueue(saved.check_print_queue, { preserveSelection: true, renumbered });
      }
      else await loadQueue({ preserveSelection: true, renumbered });
    } catch {
      if (workspaceToken === workspaceRequestRef.current) setError("The check numbers were saved, but the list didn't refresh. Close and reopen Print checks to see them.");
    } finally {
      if (workspaceToken === workspaceRequestRef.current) setSavingNumbers(false);
    }
  };

  // The client's next check number as the server just reported it.
  function takeNextCheckNumber(nextCheckNumber: number): void {
    const current = queueRef.current;
    if (!current || current.meta.next_check_number === nextCheckNumber) return;
    const next = { ...current, meta: { ...current.meta, next_check_number: nextCheckNumber } };
    queueRef.current = next;
    setQueue(next);
  }

  const cancelAdvance = (): void => {
    restoreSaveFocusRef.current = true;
    setPendingAdvance(null);
  };

  useEffect(() => {
    if (pendingAdvance || !restoreSaveFocusRef.current) return;
    restoreSaveFocusRef.current = false;
    saveNumbersButtonRef.current?.focus();
  }, [pendingAdvance]);

  const confirmLeaveWithNumbers = (): boolean =>
    !hasUnsavedNumbers || window.confirm('Leave without saving the check-number changes?');

  const requestClose = (): void => {
    if (savingNumbers) return;
    if (hasUnsavedNumbers && !window.confirm('Discard the unsaved check-number changes?')) return;
    discardNumberChanges();
    onOpenChange(false);
  };

  // Not while a package is opening or its preview is loading: their own list
  // loads would race this one.
  const packageBusy = packageRefreshing || busyAction !== null || queueLoading;
  const prepareNewPackage = useCallback(async (replacement: boolean) => {
    previewRequestRef.current += 1;
    setSelected(new Set());
    setRun(null);
    setGeneration(null);
    setGenerationStartedAt(null);
    setReplacementMode(replacement);
    setArtifactVerified(false);
    setPreviewExpanded(false);
    revokePreview();
    setSourceFilterState('all');
    setStatusFilterState('all');
    setPendingAdvance(null);
    setSelectionNotice(null);
    setNumbersSaved(false);
    setError(null);
    await loadCurrentChecks();
  }, [loadCurrentChecks, revokePreview, setError]);

  const generate = async (): Promise<void> => {
    const printerProfile = queue?.meta.printer_profile;
    // A pending printer change would leave the package with the previous printer's calibration.
    if (generationRequestRef.current || !printerProfile || generateBlockedReason) return;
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
        setPackageRefreshing(true);
        try {
          await refreshRuns(response.check_print_generation.check_print_run_id, false, workspaceToken);
          if (workspaceToken !== workspaceRequestRef.current) return;
          await loadQueue();
          if (workspaceToken !== workspaceRequestRef.current) return;
        } catch (runError) {
          if (workspaceToken === workspaceRequestRef.current) {
            setError(runError instanceof Error
              ? `The PDF is ready, but its saved details did not load: ${runError.message}`
              : 'The PDF is ready, but its saved details did not load.');
          }
        } finally {
          if (workspaceToken === workspaceRequestRef.current) setPackageRefreshing(false);
        }
      } else if (response.check_print_generation.status === 'failed') {
        void loadCurrentChecks(KEEP_CHOICES);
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
        setError(err instanceof Error ? err.message : 'Could not get the checks ready. Your selection is unchanged.');
        // A check may have changed meanwhile, so the next try starts from the current list.
        void loadCurrentChecks(KEEP_CHOICES);
      }
    } finally {
      if (workspaceToken === workspaceRequestRef.current) {
        generationRequestRef.current = false;
        setStartingGeneration(false);
      }
    }
  };

  // Chooses (or creates, then chooses) a printer as one short, blocking
  // step. It ends only when a fresh check list confirms the printer, or when a
  // step fails or runs past its time limit. Answers that arrive after this
  // switch or this dialog session ended do nothing.
  const announce = (text: string): void => setQueuedAnnouncement({ text });
  // A printer manager makes the rest of the screen inert, hiding live
  // regions from screen readers, so announcements wait until it has closed.
  useEffect(() => {
    if (!queuedAnnouncement || profileManagerOpen) return;
    setAnnouncement(queuedAnnouncement.text);
    setQueuedAnnouncement(null);
  }, [profileManagerOpen, queuedAnnouncement]);

  // Recovery buttons and the dropdown are about to go away or turn off; keep
  // keyboard focus in the printer area until the step ends.
  const holdPrinterFocus = (): void => {
    const active = document.activeElement;
    if (active instanceof HTMLElement && printerRegionRef.current?.contains(active) && active !== printerRegionRef.current) {
      printerRegionRef.current.focus();
    }
  };

  const runPrinterSwitch = async (request: PrinterRequest): Promise<void> => {
    const stockType = request.profile.check_stock_type;
    if (!stockType || editingLocked || savingNumbers || queueLoading || printerWorking) return;
    const switchToken = ++printerSwitchRef.current;
    const workspaceToken = workspaceRequestRef.current;
    // False once a newer switch or dialog session owns the printer state.
    const stillCurrent = (): boolean => switchToken === printerSwitchRef.current && workspaceToken === workspaceRequestRef.current;
    // One time limit for the whole switch, however its requests split it.
    const deadline = Date.now() + printerStepTimeoutMs;
    const remaining = (): number => deadline - Date.now();
    const { profile } = request;
    const label = profile.name;
    holdPrinterFocus();
    setPrinterSwitch({ status: 'switching', label });
    announce(`Switching printer to ${label}…`);
    setError(null);
    try {
      await withTimeout(printerProfilesApi.selectForMe(stockType, profile.id), remaining());
      if (!stillCurrent()) return;
      const queueToken = ++queueRequestRef.current;
      const data = await withTimeout(checksApi.printQueue(payPeriodId), remaining());
      if (!stillCurrent()) return;
      // The list was fetched after the printer was saved, so it settles the
      // switch even if a newer list load is on its way.
      if (queueToken === queueRequestRef.current) applyQueue(data, { preserveSelection: true, preserveDrafts: true });
      if (data.meta.printer_profile?.id !== profile.id) {
        throw new Error(`The saved printer is still ${data.meta.printer_profile?.name ?? 'not set'}.`);
      }
      setPrinterSwitch(null);
      announce(`Printer switched. Checks will be lined up for ${profile.name}.`);
      // The printer list is a convenience; it refreshes outside the switch.
      void loadPrinterProfiles().catch(() => undefined);
    } catch (err) {
      if (!stillCurrent()) return;
      setQueuedAnnouncement(null);
      setAnnouncement('');
      setPrinterSwitch({ status: 'failed', label, request,
        message: err instanceof Error && err.message ? err.message : 'The printer could not be saved.' });
    }
  };

  const runQuickSetup: typeof saveQuickPrinter = (stockType, name) => {
    if (quickSetupRef.current) return quickSetupRef.current;
    setQuickSetupPending(true);
    setQuickSetupError(null);
    const request = saveQuickPrinter(stockType, name).then(async (profile) => {
      if (setupPayPeriodRef.current !== payPeriodId) return profile;
      setProfileManagerOpen(false);
      // Keep the saved profile available even if selecting it needs a retry.
      setPrinterProfiles((current) => current.some((entry) => entry.id === profile.id) ? current : [...current, profile]);
      await runPrinterSwitch({ kind: 'select', profile });
      return profile;
    }).catch((err: unknown) => {
      setQuickSetupError(err instanceof Error ? err.message : 'The printer was not saved.');
      throw err;
    }).finally(() => {
      quickSetupRef.current = null;
      setQuickSetupPending(false);
    });
    quickSetupRef.current = request;
    return request;
  };

  // After a failed switch: reload the check list and use whatever printer is
  // actually saved for this user, without changing it.
  const keepSavedPrinter = async (): Promise<void> => {
    if (printerSwitch?.status !== 'failed') return;
    const failed = printerSwitch;
    const switchToken = ++printerSwitchRef.current;
    const workspaceToken = workspaceRequestRef.current;
    const stillCurrent = (): boolean => switchToken === printerSwitchRef.current && workspaceToken === workspaceRequestRef.current;
    holdPrinterFocus();
    setPrinterSwitch({ status: 'checking', label: failed.label, text: 'Checking which printer is saved…' });
    announce('Checking which printer is saved…');
    try {
      const queueToken = ++queueRequestRef.current;
      const data = await withTimeout(checksApi.printQueue(payPeriodId), printerStepTimeoutMs);
      if (!stillCurrent()) return;
      if (queueToken === queueRequestRef.current) applyQueue(data, { preserveSelection: true, preserveDrafts: true });
      setPrinterSwitch(null);
      announce(`Checks will be lined up for ${data.meta.printer_profile?.name ?? 'no printer yet. Choose one'}.`);
      void loadPrinterProfiles().catch(() => undefined);
    } catch (err) {
      if (!stillCurrent()) return;
      setQueuedAnnouncement(null);
      setAnnouncement('');
      setPrinterSwitch({ ...failed, message: `Couldn't check which printer is saved. ${err instanceof Error ? err.message : ''}`.trim() });
    }
  };

  // Keyboard focus starts inside the dialog. The shared Dialog moves it one
  // animation frame after opening, but the workspace swaps its first render
  // for a loading skeleton and back, which can take the focused control
  // away and leave focus on the page behind (BODY). So the dialog takes
  // focus as it opens, and again when loading ends with focus lost.
  const focusDialog = useCallback((onlyIfLost: boolean): void => {
    const dialog = headerRef.current?.closest<HTMLElement>('[role="dialog"]');
    if (!dialog) return;
    const active = document.activeElement;
    const lost = !active || active === document.body;
    if (onlyIfLost ? lost : !dialog.contains(active)) dialog.focus();
  }, []);
  useLayoutEffect(() => {
    if (open) focusDialog(false);
  }, [focusDialog, open]);
  useEffect(() => {
    if (open && !initialLoading) focusDialog(true);
  }, [focusDialog, initialLoading, open]);

  // Keyboard focus follows the switch: to Try again when it fails, back to the
  // printer dropdown when it ends, if the printer area was holding it.
  useEffect(() => {
    const active = document.activeElement;
    const focusLost = !active || active === document.body || active === printerRegionRef.current;
    if (printerSwitch?.status === 'failed' && focusLost) printerRetryRef.current?.focus();
    else if (printerSwitch === null && focusLost && open) printerSelectRef.current?.focus();
  }, [open, printerSwitch]);

  const download = async (): Promise<void> => {
    if (!run || downloading) return;
    setDownloading(true);
    setError(null);
    try {
      const result = await forPurpose('save', () => checksApi.printRunPdf(run.id, 'attachment'));
      const url = URL.createObjectURL(result.blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = result.filename || run.filename;
      link.click();
      if (openRunIdRef.current === run.id) setArtifactVerified(true);
      window.setTimeout(() => URL.revokeObjectURL(url), 100);
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Could not download the saved checks.';
      // Another package may be open by the time this one answers.
      if (openRunIdRef.current !== run.id) {
        // A payment hold covers that one too: with the hold rule on, the list
        // reloads to say so.
        if (wasRefused(err) && queue?.meta.hold_rule === 'on') void loadQueue({ preserveDrafts: true }).catch(() => undefined);
        setError(`Saved checks #${run.id} wasn't downloaded: ${message}`);
        return;
      }
      if (wasRefused(err)) {
        // Refused, not just unreachable: the open copy can't be printed either,
        // nor one that is still loading.
        previewRequestRef.current += 1;
        setBusyAction((action) => (action === 'preview' ? null : action));
        revokePreview();
        setArtifactVerified(false);
        void loadQueue({ preserveDrafts: true }).catch(() => undefined);
      }
      setError(message);
    } finally {
      setDownloading(false);
    }
  };

  const printerVersion = run?.printer_profile_lock_version == null ? null : run.printer_profile_lock_version + 1;
  const printerSnapshot = run && `${run.printer_profile_name || 'Older printer settings'}${printerVersion ? ` · version ${printerVersion}` : ''}`;
  const printableState = run?.confirmation_state === 'prepared' || run?.confirmation_state === 'confirmed';
  const canPrint = Boolean(printableState && previewUrl && artifactVerified);

  const print = async (): Promise<void> => {
    if (!run || !canPrint || pendingPrintWindow.current) return;
    // Reserve a blank window on the click so browsers allow it. Only a fresh
    // release from the server can put a PDF in that window.
    const popup = window.open('about:blank', '_blank');
    if (!popup) {
      setError('Allow pop-ups for this site to open the saved PDF, or choose Download.');
      return;
    }
    popup.opener = null;
    pendingPrintWindow.current = popup;
    const request = previewRequestRef.current;
    setBusyAction('print');
    setError(null);
    try {
      const { blob } = await forPurpose('print', () => checksApi.printRunPdf(run.id));
      if (request !== previewRequestRef.current) { popup.close(); return; }
      if (popup.closed) return;
      const url = URL.createObjectURL(blob);
      window.setTimeout(() => URL.revokeObjectURL(url), 60_000);
      popup.location.replace(url);
    } catch (err) {
      popup.close();
      if (request !== previewRequestRef.current) return;
      revokePreview();
      setArtifactVerified(false);
      void loadQueue().catch(() => undefined);
      setError(err instanceof Error ? err.message : 'Could not open the saved checks.');
    } finally {
      if (pendingPrintWindow.current === popup) pendingPrintWindow.current = null;
      if (request === previewRequestRef.current) setBusyAction(null);
    }
  };

  // The printer switch's progress, and its recovery when it fails: shown
  // with the printer choice, and also while a hold pauses printing.
  const printerSwitchStatus = (
    <>
      {printerWorking && (
        <p className="mt-3 flex items-center gap-2 rounded-xl border border-blue-200 bg-blue-50 px-3 py-2 text-sm font-semibold text-blue-950">
          <Loader2 aria-hidden="true" className="h-4 w-4 shrink-0 animate-spin" />
          {printerSwitch?.status === 'checking' ? printerSwitch.text : `Switching printer to ${printerSwitch?.label}…`}
        </p>
      )}
      {printerSwitch?.status === 'failed' && (
        <div role="alert" className="mt-3 rounded-xl border border-red-200 bg-red-50 px-3 py-3 text-sm text-red-950">
          <p className="font-semibold">Couldn't switch the printer. Try again.</p>
          <p className="mt-1 text-xs leading-5">{printerSwitch.message} The checks will be lined up for {printerName ?? 'no printer'} until the switch works.</p>
          <div className="mt-3 flex flex-wrap gap-2">
            <Button ref={printerRetryRef} size="sm" onClick={() => void runPrinterSwitch(printerSwitch.request)}>Try again</Button>
            <Button size="sm" variant="outline" onClick={() => void keepSavedPrinter()}>Keep the saved printer</Button>
          </div>
        </div>
      )}
    </>
  );

  return (
    <>
      <Dialog open={open} onOpenChange={(nextOpen) => nextOpen ? onOpenChange(true) : requestClose()} dismissOnEscape={!savingNumbers}>
        <DialogContent className="dialog-wide flex h-[calc(100dvh-2rem)] max-h-none! min-w-0 flex-col overflow-clip! p-0! sm:h-[calc(100dvh-5rem)]">
          <DialogHeader className="shrink-0 border-b border-neutral-800 bg-neutral-950 px-4 py-4 text-white sm:px-6 sm:py-5">
            <div ref={headerRef} className="flex items-start justify-center gap-5 sm:justify-between">
              <div className="min-w-0">
                <DialogTitle className="text-xl text-white">Print checks</DialogTitle>
                <DialogDescription className="mt-1 max-w-3xl text-neutral-300">
                  {canPrint && run ? (
                    <span role="status" className="block wrap-anywhere">
                      <strong className="text-emerald-300">Saved checks verified</strong> · #{run.id} · {printerSnapshot}
                    </span>
                  ) : 'Get the selected checks ready and save them as a PDF. Print the saved PDF when you’re ready.'}
                </DialogDescription>
              </div>
              {queue && <div className="hidden shrink-0 text-xs font-medium text-neutral-300 sm:block">{STOCK_WORDS[queue.meta.check_stock_type] ?? 'Check paper'}</div>}
            </div>
          </DialogHeader>

          <p aria-live="polite" className="sr-only">{announcement}</p>
          {initialLoading ? <CheckPrintWorkspaceSkeleton /> : (
            <div className="min-h-0 flex-1 overflow-y-auto lg:overflow-clip">
              <div className="grid min-w-0 lg:h-full lg:grid-rows-1 lg:grid-cols-[minmax(0,1fr)_390px]">
                <section className="min-w-0 border-neutral-200 p-4 sm:p-5 lg:overflow-y-auto lg:border-r lg:p-6">
                  {(releaseHolds.reasons.length > 0 || sourceHold) && (
                    <div role="alert" aria-labelledby="check-print-hold-title" className="mb-5 rounded-2xl border border-amber-300 bg-amber-50 px-4 py-3 text-amber-950">
                      <div className="flex items-start gap-3">
                        <TriangleAlert aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" />
                        <div className="min-w-0">
                          {sourceHold ? <>
                            <p id="check-print-hold-title" className="text-base font-semibold">{SOURCE_HOLD_TITLE}</p>
                            <p id="check-print-hold-reason" className="mt-1 text-sm leading-6">{SOURCE_HOLD_BODY[sourceHold]}</p>
                            {releaseHoldWords && <p className="mt-2 text-sm leading-6">{releaseHoldWords}</p>}
                            {sourceHold === 'payroll_source_unconfirmed' && <p className="mt-2 text-sm leading-6">{canConfirmTime ? UNCONFIRMED_NEXT_STEP_ADMIN : UNCONFIRMED_NEXT_STEP_OTHERS}</p>}
                            {releaseHolds.paychecks > 0 && releaseHolds.waiting > 0 && <p className="mt-2 text-sm leading-6">{SOURCE_HOLD_OTHER_CHECKS}</p>}
                            <ButtonLink to={holdPath} onClick={() => onOpenChange(false)} className="mt-3 min-h-11"
                              variant={sourceHold === 'payroll_source_unconfirmed' && canConfirmTime ? 'primary' : 'outline'}>
                              {sourceHold === 'payroll_source_unconfirmed' && canConfirmTime ? REVIEW_TIME_ACTION : OPEN_PAY_RUN_ACTION}
                            </ButtonLink>
                          </> : <>
                          <p id="check-print-hold-title" className="text-base font-semibold">{releaseHolds.paychecks === 0 ? SOURCE_HOLD_TITLE
                            : `Printing is paused: payment is on hold for ${releaseHolds.paychecks === 1 ? '1 paycheck' : `${releaseHolds.paychecks} paychecks`}`}</p>
                          <p id="check-print-hold-reason" className="mt-1 text-sm leading-6">{releaseHoldWords}</p>
                          {releaseHolds.paychecks > 0 && releaseHolds.waiting > 0 && <p className="mt-2 text-sm leading-6">{releaseHolds.waiting === 1 ? 'The other check on this pay run waits too' : `The other ${releaseHolds.waiting} checks on this pay run wait too`}: all checks for this payday wait until the hold is cleared.</p>}
                          {staleHoldOnQueue && (
                            <p className="mt-2 text-sm">
                              <Link to={queue?.meta.hold_rule === 'on' ? holdPath : `/pay-periods/${payPeriodId}`} onClick={() => onOpenChange(false)} className="font-semibold text-amber-950 underline underline-offset-2 hover:text-amber-800">
                                {canClearStaleHold ? 'Go to the pay run to clear the hold' : 'Go to the pay run'}
                              </Link>
                            </p>
                          )}
                          {releaseHolds.reasons.some((reason) => PERIOD_HOLD_REASONS.has(reason)) && <p className="mt-2 text-xs leading-5 text-amber-900">Payroll's note: {releaseHolds.reasons.filter((reason) => PERIOD_HOLD_REASONS.has(reason)).join(' ')}</p>}
                          </>}
                        </div>
                      </div>
                    </div>
                  )}
                  <div className="mb-5 rounded-2xl border border-blue-200 bg-blue-50 px-4 py-3">
                    <div className="flex items-start gap-3">
                      <FileLock2 aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-blue-700" />
                      <div><p className="text-sm font-semibold text-blue-950">What gets saved</p><p className="mt-1 text-xs leading-5 text-blue-800">The PDF keeps the checks, amounts, payees and printer settings you chose. If anything changes, get the checks ready again before you mark them issued or paid.</p></div>
                    </div>
                  </div>

                  <div className="mb-4 flex flex-wrap items-center justify-between gap-3">
                    <div className="flex flex-wrap gap-2">
                      {(['all', 'employee', 'non_employee'] as SourceFilter[]).map((value) => (
                        <Button key={value} size="sm" variant={sourceFilter === value ? 'default' : 'outline'} onClick={() => setSourceFilter(value)}>{value === 'all' ? 'All checks' : value === 'employee' ? 'Employees' : 'Non-employees'}</Button>
                      ))}
                      <select aria-label="Check status" className="min-h-9 rounded-full border border-neutral-300 bg-white px-3 text-sm" value={statusFilter} onChange={(event) => setStatusFilter(event.target.value as StatusFilter)}><option value="unprepared">Not saved yet</option><option value="prepared">Saved or printed</option><option value="all">All statuses</option></select>
                    </div>
                  </div>
                  <div role="group" aria-label="Choose checks" className="mb-4 flex flex-wrap gap-2">
                    {/* Disabled buttons take no pointer events, so the hover reason sits on a wrapper. */}
                    {/* While every check is already packaged, the note below offers the one Select all. */}
                    {!everythingPreparedNotice && <span className="inline-flex" title={selectAllHeld ? holdTitleWords : undefined}><Button variant="outline" disabled={worksheetLocked || allSelectableItems.length === 0 || allSelectableSelected} aria-describedby={selectAllHeld ? 'check-print-hold-reason' : undefined} onClick={() => addToSelection(allSelectableItems)}>{filtersApplied ? 'Select all shown' : 'Select all checks'} ({visibleHeldCount > 0 ? `${allSelectableItems.length} of ${allSelectableItems.length + visibleHeldCount} can print` : allSelectableItems.length})</Button></span>}
                    {unpreparedSelectableItems.length > 0 && unpreparedSelectableItems.length < allSelectableItems.length && <Button variant="outline" disabled={worksheetLocked} onClick={() => addToSelection(unpreparedSelectableItems)}>Select checks not saved yet ({unpreparedSelectableItems.length})</Button>}
                    <Button variant="ghost" disabled={worksheetLocked || selected.size === 0} onClick={() => setSelected(new Set())}>Clear selection</Button>
                  </div>
                  <div ref={checksStatusRef} tabIndex={-1} className="focus:outline-none">
                    {(printerWorking || queueLoad === 'loading' || packageRefreshing) && (
                      <p role={printerWorking ? undefined : 'status'} className="mb-4 flex items-center gap-2 rounded-xl border border-blue-200 bg-blue-50 px-4 py-3 text-sm font-medium text-blue-950">
                        <Loader2 aria-hidden="true" className="h-4 w-4 shrink-0 animate-spin" />
                        {queueLoad === 'loading' ? 'Loading the current checks…' : packageRefreshing ? 'Opening the saved checks…' : 'Switching printer… You can change the checks again when it finishes.'}
                      </p>
                    )}
                    {queueLoad === 'failed' && (
                      <div role="alert" className="mb-4 rounded-xl border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-950">
                        <p className="font-semibold">Couldn't load the current checks. Try again.</p>
                        <p className="mt-1 text-xs leading-5">The checks stay paused until they load, so nothing is chosen from an old list.</p>
                        <Button className="mt-3" size="sm" onClick={() => { checksStatusRef.current?.focus(); void loadCurrentChecks(reloadOptionsRef.current); }}>Try again</Button>
                      </div>
                    )}
                  </div>
                  {printerSwitch?.status === 'failed' && (
                    <p className="mb-4 rounded-xl border border-amber-300 bg-amber-50 px-4 py-3 text-sm leading-5 text-amber-950">The printer switch didn't finish, so the checks are paused. Under <strong>Printing on</strong>, choose <strong>Try again</strong> or <strong>Keep the saved printer</strong>.</p>
                  )}
                  {selectionNotice && (
                    <div role="status" className="mb-4 flex flex-col gap-2 rounded-xl border border-amber-300 bg-amber-50 px-4 py-3 text-sm leading-5 text-amber-950 sm:flex-row sm:items-start sm:justify-between">
                      <p>{selectionNotice}</p>
                      <Button size="sm" variant="ghost" className="shrink-0" onClick={() => setSelectionNotice(null)}>OK</Button>
                    </div>
                  )}

                  <p className="mb-3 text-sm text-neutral-600">Make sure each check number matches the paper in your printer. The PDF uses the exact numbers shown here.</p>
                  {everythingPreparedNotice && (
                    <div className="mb-4 flex flex-col gap-3 rounded-xl border border-blue-200 bg-blue-50 px-4 py-3 text-sm leading-5 text-blue-950 sm:flex-row sm:items-center sm:justify-between">
                      <div><p><span className="font-semibold">All these checks are already saved.</span> To print them again, select them and get them ready again.{filtersApplied ? ' This also shows every check again, so you can see what you are printing.' : ''}</p><p className="mt-1" data-testid="earlier-packages-note">{EARLIER_PACKAGES_WORDS}</p></div>
                      {/* Selecting everything clears the filters, so no selected check is hidden from the list or the number fill. */}
                      <Button className="shrink-0" disabled={worksheetLocked} onClick={() => { setSourceFilter('all'); setStatusFilter('all'); addToSelection((queue?.items || []).filter((item) => item.eligible)); }}>{previouslyPreparedCount === 1 ? (filtersApplied ? 'Show and select this check' : 'Select this check') : `${filtersApplied ? 'Show and select' : 'Select'} all ${previouslyPreparedCount} checks`}</Button>
                    </div>
                  )}
                  {!editingLocked && !printingPaused && fillCandidates.length > 0 && (
                    <div className="mb-4 rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-3">
                      <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
                        <label className="block min-w-0 sm:w-56">
                          <span className="mb-1 flex items-center gap-1.5 text-sm font-semibold text-neutral-800"><ListOrdered aria-hidden="true" className="h-4 w-4" />Number checks starting from</span>
                          <input type="text" inputMode="numeric" value={fillStart} onChange={(event) => { setFillStart(event.target.value); setFillError(null); }} onKeyDown={(event) => { if (event.key === 'Enter') { event.preventDefault(); fillNumbers(); } }} placeholder="e.g. 1041" aria-describedby="check-number-fill-help" aria-invalid={Boolean(fillError)} className={controlClassName('font-mono font-semibold')} disabled={savingNumbers || worksheetLocked} />
                        </label>
                        <Button variant="outline" onClick={fillNumbers} disabled={savingNumbers || worksheetLocked || !fillStart.trim() || fillTargets.length === 0}>Fill {fillTargets.length} number{fillTargets.length === 1 ? '' : 's'}</Button>
                      </div>
                      <p id="check-number-fill-help" className="mt-2 text-xs leading-5 text-neutral-600">Numbers the {selected.size > 0 ? 'selected' : 'listed'} checks in the order shown, top to bottom{selected.size > 0 ? '' : filtersApplied ? ' (only the checks these filters show)' : ''}. Nothing is saved until you review the numbers and choose Save check numbers.</p>
                      {fillSkippedPrinted > 0 && <p className="mt-1 text-xs leading-5 text-neutral-700">Leaves out {fillSkippedPrinted} non-employee check{fillSkippedPrinted === 1 ? ' that was' : 's that were'} already printed. A printed non-employee check keeps its number.</p>}
                      {fillError && <p role="alert" className="mt-1 text-sm font-medium text-red-700">{fillError}</p>}
                    </div>
                  )}
                  {!run && previouslyPreparedCount > 0 && !everythingPreparedNotice && (
                    <div className={`mb-4 rounded-xl border px-4 py-3 text-sm leading-5 ${selectedPreviouslyPreparedCount > 0 ? 'border-amber-300 bg-amber-50 text-amber-950' : 'border-neutral-200 bg-neutral-50 text-neutral-700'}`}>
                      {selectedPreviouslyPreparedCount > 0
                        ? `${selectedPreviouslyPreparedCount} selected check${selectedPreviouslyPreparedCount === 1 ? ' was' : 's were'} saved before. Review your selection before saving the checks again.`
                        : `${previouslyPreparedCount} check${previouslyPreparedCount === 1 ? ' was' : 's were'} saved before. You can save them again after you select them. Use Select all checks to include them, or tick them one by one.`}
                    </div>
                  )}
                  {hasUnsavedNumbers && (
                    <div className={`mb-4 rounded-xl border px-4 py-3 ${numberSaveError || counterChanged ? 'border-red-300 bg-red-50' : 'border-amber-300 bg-amber-50'}`}>
                      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                        <div><p className="text-sm font-semibold text-amber-950">{numberChanges.length} unsaved check-number change{numberChanges.length === 1 ? '' : 's'}</p><p className="mt-0.5 text-xs text-amber-800">{hasNumberErrors ? 'Fix the numbers marked in red, then save.' : 'Save these numbers before you save the checks.'}</p></div>
                        {!pendingAdvance && <div className="flex flex-wrap gap-2"><Button variant="outline" onClick={discardNumberChanges} disabled={savingNumbers || worksheetLocked}>Discard</Button><Button ref={saveNumbersButtonRef} loading={savingNumbers} loadingLabel="Saving…" onClick={() => void saveNumberChanges()} disabled={hasNumberErrors || worksheetLocked}>Save check numbers</Button></div>}
                      </div>
                      {pendingAdvance && (
                        <div className="mt-3">
                          <NextCheckNumberAdvancePrompt
                            advance={pendingAdvance}
                            saving={savingNumbers}
                            onConfirm={() => void saveNumberChanges(pendingAdvance)}
                            onCancel={cancelAdvance}
                          />
                        </div>
                      )}
                    </div>
                  )}
                  {/* A refusal stays until the next edit or save, even if a reload leaves nothing unsaved. */}
                  {(counterChanged || numberSaveError) && (
                    <div className="mb-4 space-y-2 rounded-xl border border-red-300 bg-red-50 px-4 py-3">
                      {counterChanged && <p role="alert" className="text-sm leading-5 text-red-900"><span className="font-semibold">Not saved.</span> {counterChanged}</p>}
                      {numberSaveError && <p role="alert" className="text-sm leading-5 text-red-900"><span className="font-semibold">Not saved.</span> {numberConflict
                        ? checkNumberConflictHelp(numberConflict, { canPutBack: numberChanges.some((item) => item.check_number), canUseNext: offerNextNumbers })
                        : `${numberSaveError.replace(/\.\s*$/, '')}. ${Object.keys(savedNumberFieldErrors).length > 0 ? 'Change the number marked in red, then save again.' : 'Nothing was changed. Fix the numbers, then save again.'}`}</p>}
                      {numberSaveError && numberConflict && numberChanges.length > 0 && (
                        <div className="flex flex-wrap gap-2">
                          <Button variant="outline" onClick={() => { discardNumberChanges(); checksStatusRef.current?.focus(); }} disabled={savingNumbers || worksheetLocked}>{putBackCheckNumbersLabel(numberChanges.map((item) => item.check_number ?? ''))}</Button>
                          {offerNextNumbers && (
                            <Button variant="outline" onClick={() => applySuggestedNumbers(suggestedNumbers)} disabled={savingNumbers || worksheetLocked}>{nextFreeNumbersLabel(suggestedNumbers)}</Button>
                          )}
                        </div>
                      )}
                      {numberConflict && offerNextNumbers && (
                        <p className="text-sm leading-5 text-red-900">{numberedChanges.length > 1 ? `The next free numbers replace the ${numberedChanges.length} numbers you changed. ` : ''}Look at your check paper first: the numbers must match it.</p>
                      )}
                      {numberSaveError && <CheckNumberConflictLink link={numberConflict?.link ?? null} onOpen={() => onOpenChange(false)} />}
                    </div>
                  )}
                  {numbersSaved && !hasUnsavedNumbers && (
                    <p role="status" className="mb-4 flex items-start gap-2 rounded-xl border border-emerald-300 bg-emerald-50 px-4 py-3 text-sm leading-5 text-emerald-950">
                      <CheckCircle2 aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-emerald-700" />
                      <span><span className="font-semibold">Saved check numbers.</span> The checks now use the numbers shown, and new PDFs will use them.{savedNextCheckNumber != null ? ` The next check number is now ${savedNextCheckNumber}.` : ''}</span>
                    </p>
                  )}

                  <div className="min-w-0 overflow-hidden rounded-2xl border border-neutral-200">
                    {mobileCheckList && <div className="divide-y divide-neutral-100" aria-label="Checks available to print">
                      {visibleItems.map((item) => (
                        <div key={item.key} className={`min-w-0 space-y-3 p-4 ${selected.has(item.key) ? 'bg-blue-50/70' : 'bg-white'}`}>
                          <div className="flex min-w-0 items-start gap-3">
                            <input type="checkbox" className="mt-1 h-5 w-5 shrink-0" checked={selected.has(item.key)} disabled={!item.eligible || worksheetLocked} onChange={() => toggle(item)} aria-label={`Select check ${item.check_number}`} />
                            <div className="min-w-0 flex-1">
                              <div className="flex flex-wrap items-start justify-between gap-x-2 gap-y-1">
                                <p className="min-w-0 break-words text-sm font-semibold text-neutral-900">{item.payee}</p>
                                <p className="shrink-0 font-mono text-sm font-semibold text-neutral-950">{formatCurrency(item.amount)}</p>
                              </div>
                              <p className="mt-1 text-xs text-neutral-600">{item.kind_label}</p>
                            </div>
                          </div>
                          <div className="flex min-w-0 flex-wrap items-end justify-between gap-3 pl-8">
                            <div><p className="mb-1 text-xs font-medium text-neutral-600">Check number</p><InlineCheckNumberField value={draftNumbers[item.key] ?? item.check_number ?? ''} ariaLabel={`Check number for ${item.payee}`} disabled={worksheetLocked || item.status === 'voided' || savingNumbers} allowBlank={item.source_type === 'non_employee_check'} dirty={numberChanges.some((changed) => changed.key === item.key)} error={fieldError(item.key)} onChange={(value) => setDraftNumbers((current) => ({ ...current, [item.key]: value }))} onReset={() => setDraftNumbers((current) => ({ ...current, [item.key]: item.check_number || '' }))} /></div>
                            {statusBadge(item)}
                          </div>
                          {item.disabled_reason && <p className="pl-8 text-xs text-red-600">{rowReason(item)}</p>}
                        </div>
                      ))}
                    </div>}
                    {!mobileCheckList && <div className="min-w-0 overflow-x-auto">
                    <table className="w-full min-w-[680px] text-left text-sm">
                      <thead className="bg-neutral-50 text-xs text-neutral-500"><tr><th className="w-10 p-3"/><th className="p-3">Check</th><th className="p-3">Payee</th><th className="p-3">Type</th><th className="p-3">Status</th><th className="p-3 text-right">Amount</th></tr></thead>
                      <tbody className="divide-y divide-neutral-100">
                        {visibleItems.map((item) => (
                          <tr key={item.key} className={selected.has(item.key) ? 'bg-blue-50/70' : 'bg-white'}>
                            <td className="p-3"><input type="checkbox" checked={selected.has(item.key)} disabled={!item.eligible || worksheetLocked} onChange={() => toggle(item)} aria-label={`Select check ${item.check_number}`} /></td>
                            <td className="p-3 text-neutral-900"><InlineCheckNumberField value={draftNumbers[item.key] ?? item.check_number ?? ''} ariaLabel={`Check number for ${item.payee}`} disabled={worksheetLocked || item.status === 'voided' || savingNumbers} allowBlank={item.source_type === 'non_employee_check'} dirty={numberChanges.some((changed) => changed.key === item.key)} error={fieldError(item.key)} onChange={(value) => setDraftNumbers((current) => ({ ...current, [item.key]: value }))} onReset={() => setDraftNumbers((current) => ({ ...current, [item.key]: item.check_number || '' }))} /></td>
                            <td className="p-3"><div className="font-medium text-neutral-900">{item.payee}</div>{item.disabled_reason && <div className="text-xs text-danger-700">{rowReason(item)}</div>}</td>
                            <td className="p-3 text-neutral-600">{item.kind_label}</td><td className="p-3">{statusBadge(item)}</td><td className="p-3 text-right font-mono font-semibold">{formatCurrency(item.amount)}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                    </div>}
                    {visibleItems.length === 0 && <div className="p-10 text-center text-sm text-neutral-500">{queue?.items.length ? 'No checks match these filters.' : 'No checks are available for this pay period.'}{queue?.items.length && (statusFilter !== 'all' || sourceFilter !== 'all') ? <button type="button" className="mt-2 block w-full font-semibold text-blue-700" onClick={() => { setStatusFilter('all'); setSourceFilter('all'); }}>Show all checks</button> : null}</div>}
                  </div>
                </section>

                <aside className="min-w-0 space-y-4 bg-neutral-50 p-4 sm:p-5 lg:overflow-y-auto">
                  {generation && <OperationStatusPanel generation={generation} showLongRunningHint={showLongRunningHint} onRetry={() => void generate()} retryBlockedReason={generateBlockedReason} />}

                  <section ref={printerRegionRef} tabIndex={-1} aria-label="Printer" aria-busy={printerWorking} className={`focus:outline-none ${`rounded-2xl border bg-white p-4 ${printingPaused ? 'border-neutral-200' : !run && !printerName ? 'border-amber-300' : run ? 'border-neutral-200' : 'border-blue-300 ring-1 ring-blue-100'}`}`}>
                    <div className="flex items-center gap-2 text-sm font-semibold text-neutral-900"><Printer aria-hidden="true" className="h-4 w-4" />{run ? 'Printer used for these checks' : printingPaused && !printerSwitch ? 'Printer' : 'Printing on'}</div>
                    {printingPaused ? (
                      <>
                        <p className="mt-2 text-sm leading-6 text-neutral-700" data-testid="printer-paused">Printing is paused, so there is no printer to choose yet. Choose one after the hold is cleared.</p>
                        {/* A printer switch that was under way when the hold arrived keeps its
                            progress and its way out (the note above the checks points here). */}
                        {printerSwitchStatus}
                      </>
                    ) : run ? (
                      <div className="mt-2"><p className="font-semibold text-neutral-950">{run.printer_profile_name || 'Older company printer settings'}</p><p className="mt-1 text-xs leading-5 text-neutral-500">Printer settings saved with this PDF{printerVersion ? ` · version ${printerVersion}` : ''}. Later printer changes leave this PDF as saved.</p></div>
                    ) : (
                      <>
                        <p className="mt-2 text-lg font-bold text-neutral-950" data-testid="selected-printer">{printerName ?? 'No printer chosen yet'}</p>
                        {!offerPrinterSetup && <>
                        <p className="mt-1 text-xs leading-5 text-neutral-600">The checks will line up on this printer. Change it here if you’re using another one.</p>
                        <select ref={printerSelectRef} aria-label="Printer profile" className={controlClassName('mt-3 font-medium')} value={queue?.meta.printer_profile?.id ?? ''} onChange={(event) => { const profile = compatibleProfiles.find((candidate) => candidate.id === Number(event.target.value)); if (profile) void runPrinterSwitch({ kind: 'select', profile }); }} disabled={!queue || editingLocked || printerWorking || quickSetupPending || savingNumbers || queueLoading}>
                          <option value="" disabled>Choose a printer…</option>{compatibleProfiles.map((profile) => <option key={profile.id} value={profile.id}>{profile.name}</option>)}
                        </select>
                        <p className="mt-2 text-xs leading-5 text-neutral-500">Printers are shared by your organization. Your choice applies only to you.</p>
                        <Button variant="outline" className="mt-3 w-full gap-1.5" onClick={() => setProfileManagerOpen(true)} disabled={!queue || generationInProgress || savingNumbers}><Settings2 className="h-4 w-4" />{printerName ? 'Change printer' : noPrinterYet ? 'Set up a printer' : 'Choose a printer'}</Button>
                        {profileLoadError && <div className="mt-3 rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-xs text-red-900"><p>{profileLoadError}</p><Button className="mt-2" size="sm" variant="outline" loading={retryingProfiles} loadingLabel="Retrying…" onClick={() => { const workspaceToken = workspaceRequestRef.current; setRetryingProfiles(true); void loadPrinterProfiles().catch(() => undefined).finally(() => { if (workspaceToken === workspaceRequestRef.current) setRetryingProfiles(false); }); }}>Retry printer profiles</Button></div>}
                        {!queue?.meta.printer_profile && <p className="mt-3 rounded-xl border border-amber-200 bg-amber-50 px-3 py-2 text-sm font-medium text-amber-900">Choose a printer before you save the checks. To add one, use Check printing setup below.</p>}
                        </>}
                        {printerSwitchStatus}
                      </>
                    )}
                    {!offerPrinterSetup && <CheckPrintingSetupLink className="mt-3 w-full" onBeforeNavigate={confirmLeaveWithNumbers} returnHere />}
                  </section>

                  <section className="rounded-2xl border border-neutral-200 bg-white p-4">
                    <div className="text-xs font-semibold tracking-[0.16em] text-neutral-500">Check summary</div>
                    <div className="mt-4 grid grid-cols-2 gap-3"><div><div className="text-xs text-neutral-500">{run ? 'Checks saved' : 'Selected'}</div><div className="text-2xl font-bold text-neutral-950">{run?.selected_count ?? selectedItems.length}</div></div><div><div className="text-xs text-neutral-500">Total value</div><div className="text-xl font-bold text-neutral-950">{formatCurrency(packageTotal)}</div></div></div>
                    {replacementMode && !run && <p className="mt-3 rounded-lg bg-amber-50 px-3 py-2 text-xs leading-5 text-amber-900">Review the current checks and printer. The outdated file stays in Saved checks.</p>}
                    {queue?.meta.check_stock_type === 'first_hawaiian_4up' && !run && !printingPaused && <div className="mt-5 border-t border-neutral-100 pt-4"><div className="mb-2 text-sm font-semibold text-neutral-800">First sheet starts at slot</div><div className="grid grid-cols-4 gap-2">{[1, 2, 3, 4].map((slot) => <button type="button" key={slot} disabled={worksheetLocked} onClick={() => setStartingSlot(slot)} className={`rounded-lg border py-3 font-mono font-bold ${startingSlot === slot ? 'border-blue-700 bg-blue-700 text-white' : 'border-neutral-200 bg-white text-neutral-700'}`}>{slot}</button>)}</div><p className="mt-2 text-xs text-neutral-500">Estimated stock: {sheetCount} sheet{sheetCount === 1 ? '' : 's'}.</p></div>}
                  </section>

                  {run && (
                    <section className="overflow-hidden rounded-2xl border border-neutral-200 bg-white">
                      <div className="border-b border-neutral-100 p-4">
                        <div className="flex items-start justify-between gap-3"><div><div className="font-semibold text-neutral-950">Saved checks #{run.id}</div><div className="mt-1 text-xs text-neutral-500">Generated {formatGuamDateTime(run.generated_at)} {run.created_by_name ? `by ${run.created_by_name}` : ''}</div></div>{packageBadge(run)}</div>
                        <dl className="mt-4 grid grid-cols-2 gap-x-4 gap-y-3 text-xs"><div><dt className="text-neutral-500">Checks</dt><dd className="mt-0.5 font-semibold text-neutral-900">{run.selected_count} · {packageRange}</dd></div><div><dt className="text-neutral-500">Total</dt><dd className="mt-0.5 font-semibold text-neutral-900">{formatCurrency(packageTotal)}</dd></div><div className="col-span-2"><dt className="text-neutral-500">Saved printer settings</dt><dd className="mt-0.5 font-semibold text-neutral-900">{printerSnapshot}</dd></div></dl>
                      </div>
                      {open && previewBlob ? <div><div className="flex justify-end border-b border-neutral-100 p-2"><Button size="sm" variant="secondary" onClick={() => setPreviewExpanded(true)} className="gap-1.5 max-sm:min-h-[44px]"><Maximize2 className="h-3.5 w-3.5" /> Enlarge</Button></div><PdfDocumentView blob={previewBlob} className="h-96 flex-none" /></div> : <div><PdfPreviewPlaceholder loading={busyAction === 'preview'} />{busyAction !== 'preview' && <div className="border-b border-neutral-100 p-3 text-center"><Button size="sm" variant="outline" onClick={() => void loadPreview(run)}>Retry preview</Button></div>}</div>}
                      <div className="border-t border-blue-100 bg-blue-50 px-4 py-3 text-xs leading-5 text-blue-950"><span className="font-semibold">Printer setup:</span> Open the original saved PDF to print. Letter paper, Actual Size / 100% scale, headers and footers off. Never use Fit or Shrink. Download it if your browser cannot open the PDF.</div>
                      <div className="flex justify-end p-4"><Button variant="outline" loading={downloading} loadingLabel="Preparing…" onClick={() => void download()}>Download</Button></div>
                      {['prepared', 'confirmed'].includes(run.confirmation_state) && (
                        <div className="border-t border-neutral-100 px-4 py-4 text-sm">
                          <p className="font-semibold text-neutral-950">What to do next</p>
                          <ol className="mt-2 list-decimal space-y-1 pl-5 leading-6 text-neutral-700">
                            <li>Choose <strong>Open saved PDF to print</strong> and print it on your check paper.</li>
                            <li>Look over the printed checks.</li>
                            <li>After you hand each check over, close this window and choose <strong>Record issued</strong> for it on Paychecks.</li>
                          </ol>
                          <p className="mt-2 text-xs leading-5 text-neutral-600">Non-employee checks, such as the Treasurer of Guam tax check, are recorded as paid from Payments &amp; check register.</p>
                        </div>
                      )}
                      {run.confirmation_state === 'outdated' && <div className="border-t border-amber-200 bg-amber-50 px-4 py-3 text-xs leading-5 text-amber-950"><div className="flex items-start gap-2"><TriangleAlert className="mt-0.5 h-4 w-4 shrink-0" /><span><strong>These saved checks are outdated.</strong> {run.confirmation_issue} Get a fresh copy ready with the latest details.</span></div></div>}
                      {run.confirmation_state === 'legacy' && <div className="border-t border-amber-200 bg-amber-50 px-4 py-3 text-xs leading-5 text-amber-950">These are older saved checks. Get them ready again before you mark them issued or paid.</div>}
                      <details className="border-t border-neutral-100 px-4 py-3 text-xs text-neutral-600"><summary className="cursor-pointer font-semibold text-neutral-700">Audit details</summary><div className="mt-2 space-y-1 break-all font-mono"><p>File: {run.filename}</p><p>SHA-256: {run.sha256}</p><p>Bytes: {run.byte_size.toLocaleString()}</p></div></details>
                    </section>
                  )}

                  {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}

                  {runs.length > 0 && (
                    <section className="overflow-hidden rounded-2xl border border-neutral-200 bg-white">
                      <div className="border-b border-neutral-100 px-4 py-3"><div className="flex items-center gap-2 text-sm font-semibold text-neutral-900"><Clock3 className="h-4 w-4" />Saved checks</div><p className="mt-1 text-xs leading-5 text-neutral-600">Each saved PDF stays in the payroll record. {EARLIER_PACKAGES_WORDS}</p></div>
                      <div className="divide-y divide-neutral-100">{runs.map((savedRun) => <button key={savedRun.id} type="button" onClick={() => requestOpenSavedRun(savedRun)} disabled={packageBusy || savingNumbers || printerBusy} className={`flex w-full items-center justify-between gap-2 px-4 py-4 text-left transition-colors hover:bg-neutral-50 ${run?.id === savedRun.id ? 'bg-blue-50' : ''}`}><span><span className="block text-sm font-semibold text-neutral-900">Saved checks #{savedRun.id} · {savedRun.selected_count} checks</span><span className="mt-1 block text-xs text-neutral-600">{formatGuamDateTime(savedRun.generated_at)}</span></span>{packageBadge(savedRun)}</button>)}</div>
                    </section>
                  )}
                </aside>
              </div>
            </div>
          )}

          <DialogFooter className="shrink-0 flex-wrap gap-2 border-t border-neutral-200 bg-white px-4 py-3 sm:space-x-0! sm:px-6 sm:py-4">
            {generationActive && <p className="sm:self-center sm:grow text-xs text-neutral-500">You can close this window while we get the checks ready.</p>}
            {!run && !generationActive && generateHeld && <p id="check-print-hold-footer" className="sm:self-center sm:grow text-sm font-medium text-amber-900">Payment is on hold, so no checks can print yet. See the note at the top.</p>}
            {!run && !generationActive && !generateHeld && (printerName || printerWorking) && <p className="sm:self-center sm:grow text-sm text-neutral-700">{printerWorking ? <span className="font-medium text-blue-900">Switching printer…</span> : <>Printer: <strong>{printerName}</strong></>}</p>}
            {offerPrinterSetup && <p id="check-print-setup-help" className="sm:self-center sm:grow text-sm text-neutral-700 max-sm:order-last">
              Set up your printer once so the check lines up. <span>Checks you picked stay picked if their details are still the same.</span>
            </p>}
            <Button variant="outline" onClick={requestClose}>Close</Button>
            {offerPrinterSetup && <Button className="min-h-11 gap-2" aria-describedby="check-print-setup-help" onClick={() => setProfileManagerOpen(true)}
              disabled={savingNumbers}><Settings2 className="h-4 w-4" />Set up a printer</Button>}
            {!offerPrinterSetup && !run && !generationActive && <span className="flex flex-col sm:inline-flex" title={generateHeld ? holdTitleWords : undefined}>
              {!printerName && !printerWorking && !generateHeld && <span id="check-print-printer-needed" className="mb-1 text-sm font-medium text-amber-800">{noPrinterYet ? 'Set up a printer first' : 'Choose a printer first'}</span>}
              <Button loading={startingGeneration} loadingLabel="Getting started…" onClick={() => void generate()} disabled={selectedItems.length === 0 || !queue?.meta.printer_profile || Boolean(generateBlockedReason)} aria-describedby={generateHeld ? 'check-print-hold-footer check-print-hold-reason' : !printerName && !printerWorking ? 'check-print-printer-needed' : undefined}>{replacementMode ? 'Get replacement checks ready' : 'Get checks ready'}</Button></span>}
            {generationActive && <Button loading loadingLabel="Getting checks ready…">Getting checks ready…</Button>}
            {run && run.confirmation_state !== 'outdated' && <Button variant={run.confirmation_state === 'legacy' ? 'primary' : 'outline'} onClick={() => void prepareNewPackage(false)} disabled={packageBusy} className="gap-2"><Plus className="h-4 w-4" />Get more checks ready</Button>}
            {run?.confirmation_state === 'outdated' && <Button onClick={() => void prepareNewPackage(true)} disabled={packageBusy}>Get replacement checks ready</Button>}
            {run && <Button variant={printableState ? 'primary' : 'outline'} onClick={() => void print()} disabled={!canPrint || busyAction === 'print'}>Open saved PDF to print</Button>}
          </DialogFooter>
        </DialogContent>
      </Dialog>

      {/* Mounted only while open: closing releases Escape and focus at once, and each opening is a new form. */}
      {queue && profileManagerOpen && <PrinterProfileManagerDialog open stockType={queue.meta.check_stock_type} profiles={compatibleProfiles} selectedProfileId={queue.meta.printer_profile?.id ?? null} busy={editingLocked || printerWorking || savingNumbers || queueLoading} setupPending={quickSetupPending} onSetup={runQuickSetup} setupError={quickSetupError} onOpenChange={setProfileManagerOpen} onSelected={(profile) => void runPrinterSwitch({ kind: 'select', profile })} onBeforeNavigate={confirmLeaveWithNumbers} />}

      <Dialog open={previewExpanded && Boolean(previewUrl)} onOpenChange={setPreviewExpanded} dismissOnEscape={!downloading}>
        <DialogContent className="dialog-wide flex h-[94dvh] max-h-[94dvh] flex-col overflow-hidden p-0">
          <DialogHeader className="border-b border-neutral-800 bg-neutral-950 px-6 py-4 text-white"><div className="flex items-center justify-between gap-6 pr-8"><div className="min-w-0"><DialogTitle className="text-lg text-white">Review saved checks #{run?.id}</DialogTitle><DialogDescription className="mt-1 flex items-center gap-1.5 text-neutral-300"><ShieldCheck className="h-3.5 w-3.5 text-emerald-400" />Saved checks verified · Print this PDF when ready.</DialogDescription></div><div className="hidden shrink-0 items-center gap-2 text-xs text-neutral-400 sm:flex"><CheckCircle2 className="h-4 w-4 text-emerald-400" />{run?.selected_count} CHECK{run?.selected_count === 1 ? '' : 'S'}</div></div></DialogHeader>
          {open && previewBlob && <PdfDocumentView blob={previewBlob} />}
          <DialogFooter className="border-t border-neutral-200 bg-white px-6 py-4"><Button variant="outline" onClick={() => setPreviewExpanded(false)}>Back to saved checks</Button><Button variant="outline" onClick={() => void print()} disabled={!canPrint || busyAction === 'print'} className="gap-2"><Printer className="h-4 w-4" />Open saved PDF to print</Button><Button variant="outline" loading={downloading} loadingLabel="Preparing…" onClick={() => void download()} className="gap-2"><Download className="h-4 w-4" />Download</Button></DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
