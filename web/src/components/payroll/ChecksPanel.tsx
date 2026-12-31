import { CheckNumberReleaseDialog } from './CheckNumberReleaseDialog';
import { ReleasedCheckNumber } from '@/components/checks/ReleasedCheckNumber';
import { forPurpose } from '@/lib/file-purpose';
import { openPrintWindow } from '@/lib/print-window';
import { formatGuamDateTimeShort } from '@/lib/utils';
import { formatDate } from '@/lib/display-date';
import { RecordDirectDepositPaymentDialog } from './RecordDirectDepositPaymentDialog';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
/**
 * CPR-66: ChecksPanel
 * Shows all checks for a committed pay period with print/void/reissue controls.
 */
import { useState, useEffect, useCallback, useMemo, useRef } from 'react';
import type { ReactElement } from 'react';
import type { CheckItem, CheckListMeta, DirectDepositItem, EarningsStatementItem, PayPeriod, PaymentCancellationSync } from '@/types';
import { checksApi, payStubsApi } from '@/services/api';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { PdfPreview, type PdfArtifact } from '@/components/documents/PdfPreview';
import { MobileCardActions, MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { VoidCheckModal } from './VoidCheckModal';
import { ReprintCheckModal } from './ReprintCheckModal';
import { InlineCheckNumberField } from '@/components/checks/InlineCheckNumberField';
import { checkNumberValidationError } from '@/components/checks/checkNumberDrafts';
import { CheckNumberConflictLink } from '@/components/checks/CheckNumberConflictLink';
import { checkNumberConflictFromError, type RecordLink } from '@/components/checks/paymentSaveQuestions';
import { NextCheckNumberAdvancePrompt } from '@/components/checks/NextCheckNumberAdvancePrompt';
import { advanceConfirmation, nextCheckNumberAdvanceFromError, nextCheckNumberChangedFromError, type NextCheckNumberAdvance } from '@/components/checks/nextCheckNumberAdvance';
import { canEditPayrollCheckNumber } from '@/components/checks/checkNumberEditability';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany, companyReadOnlyMessage, isTestWorkspaceCompany } from '@/lib/company-write-access';
import { RecordCheckDeliveryDialog } from './RecordCheckDeliveryDialog';
import { RecordChecksIssuedDialog } from './RecordChecksIssuedDialog';
import { CheckPrintingSetupLink } from '@/components/checks/CheckPrintingSetupLink';
import { payrollSourceHoldCode, SOURCE_HOLD_ROW_NOTE } from '@/lib/payrollSourceHold';
import { LostCheckDialog } from './LostCheckDialog';
import { InAppLink } from '@/components/checks/InAppLink';
import { LOST_CHECK_LABEL, offersLostCheck } from '@/components/checks/lostCheck';

interface ChecksPanelProps {
  payPeriod: PayPeriod;
  searchTerm?: string;
  refreshToken?: number;
  onChecksChanged?: () => Promise<void>;
  onChangePaymentMethod?: (payrollItemId: number) => void;
  timeTrackingReviewHref?: string;
  /** Opens Print checks, offered when Payroll has no record of printing or issue. */
  onPrintChecks?: () => void;
  /** A check a link points at (the register, the employee's page): shown and, with openLost, its Lost check opened. */
  linkedCheckId?: number | null;
  openLost?: boolean;
  /** Called once the linked check's Lost check has opened, so the link can drop its request. */
  onLinkedLostOpened?: () => void;
}

type CheckAction = 'preview' | 'stub';

// The server records at most this many checks in one request (CheckDeliveryBatch::MAX_CHECKS).
const MAX_CHECKS_PER_ISSUE = 100;

function checkStatusBadge(item: CheckItem): ReactElement {
  if (item.payroll_included === false) return <Badge variant="danger">Paycheck reversed</Badge>;
  if (item.voided) return <Badge variant="warning">Check voided — wages still owed, reissue or reverse</Badge>;
  if (item.check_status === 'delivered') return <Badge variant="success">Issued</Badge>;
  if (item.check_printed_at)
    return (
      <Badge variant="info">
        Printed / ready{item.check_print_count > 1 ? ` (×${item.check_print_count})` : ''}
      </Badge>
    );
  if (item.check_status === 'prepared') return <Badge variant="info">Saved for printing</Badge>;
  if (item.check_number) return <Badge variant="warning">Not saved yet</Badge>;
  return <Badge variant="default">No Check</Badge>;
}

function formatCurrency(amount: number) {
  return new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' }).format(amount);
}

function formatEventTime(value?: string | null) {
  if (!value) return null;
  return formatGuamDateTimeShort(value);
}

function eventLabel(eventType: string): string {
  switch (eventType) {
    case 'assigned': return 'Assigned';
    case 'prepared': return 'Saved for printing';
    case 'printed': return 'Printed';
    case 'delivered': return 'Issued';
    case 'voided': return 'Voided';
    case 'reprinted': return 'Reissued';
    case 'batch_downloaded': return 'Batch downloaded';
    case 'replaced': return 'Replaced';
    case 'renumbered': return 'Renumbered';
    case 'number_released': return 'Number given up for reuse';
    default: return eventType;
  }
}

function CancellationSyncNotice({ state, reviewHref }: { state?: PaymentCancellationSync | null; reviewHref?: string }): ReactElement | null {
  if (!state) return null;
  const waiting = state.status !== 'acknowledged';
  return <div className="mt-2 space-y-2 text-sm" role={state.status === 'error' ? 'alert' : 'status'}>
    <Badge variant={state.status === 'error' ? 'danger' : waiting ? 'warning' : 'success'}>
      {state.status === 'error' ? 'Check cancellation sync needs attention' : waiting ? 'Check cancellation pending time tracking confirmation' : 'Check cancellation confirmed by time tracking'}
    </Badge>
    {waiting && <p className="text-neutral-700">{state.pending_count} cancellation record{state.pending_count === 1 ? '' : 's'} awaiting confirmation.
      {state.hours_reserved ? ' The payroll hours remain reserved in time tracking.' : ''} This sync status is separate from any recorded bank payment.</p>}
    {waiting && state.oldest_pending_at && <p className="text-xs text-neutral-600">Waiting since {formatEventTime(state.oldest_pending_at)}</p>}
    {state.errors.map(message => <p key={message} className="break-words text-danger-800">{message}</p>)}
    {waiting && reviewHref && <a className="inline-flex min-h-11 items-center font-medium text-primary-700 underline" href={reviewHref}>Review time tracking sync</a>}
  </div>;
}

// A W-F hold (time an admin has to review, or a missing time record) reads
// as one short line; the pay run note above the list explains it. Any other
// blocker shows the server's words, as before.
function blockerWords(item: { source_payment_blocker?: string | null; source_payment_hold_code?: string | null }): string | undefined {
  const blocker = item.source_payment_blocker;
  if (!blocker) return undefined;
  return payrollSourceHoldCode(blocker, item.source_payment_hold_code) ? SOURCE_HOLD_ROW_NOTE : blocker;
}

function BankPaymentEvidence({ item, readOnly, onConfirm }: { item?: DirectDepositItem; readOnly: boolean; onConfirm: (item: DirectDepositItem) => void }): ReactElement | null {
  if (!item) return null;
  if (item.payment_confirmation) return <span className="col-span-2 min-w-0 break-words text-sm text-emerald-700">Bank paid {formatDate(item.payment_confirmation.settled_on)} · {item.payment_confirmation.bank_reference}</span>;
  if (readOnly) return <span className="text-sm text-neutral-500">Bank payment not recorded</span>;
  return <Button size="sm" variant="outline" className="max-sm:min-h-[44px]" disabled={Boolean(item.source_payment_blocker)} title={blockerWords(item)} onClick={() => onConfirm(item)}>Confirm bank payment</Button>;
}

// Phones show each check as a card and wider screens as a table row; only one is on screen.
function visibleCheckRow(id: number): HTMLElement | undefined {
  return Array.from(document.querySelectorAll<HTMLElement>(`[data-check-row="${id}"]`)).find((element) => element.getClientRects().length > 0);
}

export function ChecksPanel({ payPeriod, searchTerm = '', refreshToken = 0, onChecksChanged, onChangePaymentMethod, timeTrackingReviewHref, onPrintChecks, linkedCheckId = null, openLost = false, onLinkedLostOpened }: ChecksPanelProps) {
  const { notify } = useFeedback();
  const { activeCompany } = useCompany();
  const readOnly = !canWriteCompany(activeCompany);
  const loadRequest = useRef(0);
  const runScope = `${payPeriod.company_id || 0}:${payPeriod.id}`;
  const currentRunScope = useRef(runScope);
  currentRunScope.current = runScope;
  const [checks, setChecks] = useState<CheckItem[]>([]);
  const [directDepositItems, setDirectDepositItems] = useState<DirectDepositItem[]>([]);
  const [statementItems, setStatementItems] = useState<EarningsStatementItem[]>([]);
  const [statementSearch, setStatementSearch] = useState('');
  const [statementPreview, setStatementPreview] = useState<PdfArtifact | null>(null);
  const [meta, setMeta] = useState<CheckListMeta | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [actionLoading, setActionLoading] = useState<{ id: number; action: CheckAction } | null>(null);
  const [batchLoading, setBatchLoading] = useState(false);
  const [batchAction, setBatchAction] = useState<string | null>(null);
  const [startingSlot, setStartingSlot] = useState(1);
  const [selectedStubIds, setSelectedStubIds] = useState<number[]>([]);
  const [checkNumberDrafts, setCheckNumberDrafts] = useState<Record<number, string>>({});
  const [savingCheckNumbers, setSavingCheckNumbers] = useState(false);
  // The server asked to confirm moving the next check number forward, for
  // these exact drafts; any edit makes new drafts and drops the question.
  const [pendingAdvance, setPendingAdvance] = useState<{ advance: NextCheckNumberAdvance; drafts: Record<number, string> } | null>(null);
  const activeAdvance = pendingAdvance && pendingAdvance.drafts === checkNumberDrafts ? pendingAdvance.advance : null;
  const saveCheckNumbersButtonRef = useRef<HTMLButtonElement>(null);
  // Set when Cancel answers the question, so focus goes back to Save check numbers.
  const restoreSaveFocusRef = useRef(false);
  useEffect(() => {
    if (activeAdvance || !restoreSaveFocusRef.current) return;
    restoreSaveFocusRef.current = false;
    saveCheckNumbersButtonRef.current?.focus();
  }, [activeAdvance]);
  // Bumped by a new payroll search. A save's answer that comes back after one
  // may not open a question about checks the person has searched away from.
  const viewRevisionRef = useRef(0);
  // A new payroll search changes which checks show, so it drops the question.
  const [pendingAdvanceSearch, setPendingAdvanceSearch] = useState(searchTerm);
  if (pendingAdvanceSearch !== searchTerm) {
    viewRevisionRef.current += 1;
    setPendingAdvanceSearch(searchTerm);
    setPendingAdvance(null);
  }
  // Each visit to a pay run is its own generation, so going A → B → A never
  // lets the first visit's save or refresh land on the second. Each save has
  // its own token too; only the latest save of the current visit may finish.
  const runGenerationRef = useRef(0);
  const saveTokenRef = useRef(0);
  useEffect(() => () => { runGenerationRef.current += 1; }, [runScope]);
  const [checkNumberSaveError, setCheckNumberSaveError, checkNumberSaveErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  // The record a refused number belongs to, when the server named one.
  const [checkNumberConflictLink, setCheckNumberConflictLink] = useState<RecordLink | null>(null);

  // Modal state
  const [reverseTarget, setReverseTarget] = useState<CheckItem | null>(null);
  const [voidTarget, setVoidTarget] = useState<CheckItem | null>(null);
  const [reprintTarget, setReprintTarget] = useState<CheckItem | null>(null);
  const lostReturnFocus = useRef<HTMLElement | null>(null);
  // The check to go back to once the list has reloaded after a dialog closes.
  const refocusCheckId = useRef<number | null>(null);
  const [lostTarget, setLostTarget] = useState<CheckItem | null>(null);
  const [depositTarget, setDepositTarget] = useState<DirectDepositItem | null>(null);
  const [deliveryTarget, setDeliveryTarget] = useState<CheckItem | null>(null);
  const [batchIssueOpen, setBatchIssueOpen] = useState(false);
  // After a refused issue, the list is reloaded when the issue dialog closes:
  // reloading it while the dialog is open would replace the dialog and lose
  // what was typed.
  const listStaleAfterIssue = useRef(false);
  const [checkPreview, setCheckPreview] = useState<PdfArtifact | null>(null);
  const previewRequest = useRef(0);
  const invalidatePreview = useCallback(() => { previewRequest.current++; }, []);
  const [previewItem, setPreviewItem] = useState<CheckItem | null>(null);
  const [releaseTarget, setReleaseTarget] = useState<CheckItem | null>(null);
  const releaseAction = (item: CheckItem) => {
    const review = item.number_release_review;
    if (readOnly || !review) return null;
    if ('unavailable_reason' in review) return <span className="text-sm text-slate-600">{review.unavailable_reason}.</span>;
    return <Button size="sm" variant="outline" onClick={() => setReleaseTarget(item)}>Release check number</Button>;
  };

  const load = useCallback(async () => {
    const request = ++loadRequest.current;
    setStatementPreview(null);
    try {
      setLoading(true);
      setError(null);
      const data = await checksApi.list(payPeriod.id);
      if (request !== loadRequest.current) return;
      setChecks(data.checks);
      setDirectDepositItems(data.direct_deposit_items || []);
      const statements = data.earnings_statement_items || [];
      setStatementItems(statements);
      setMeta(data.meta);
      setCheckNumberDrafts(Object.fromEntries(data.checks.map((item) => [item.id, item.check_number || ''])));
      setSelectedStubIds((current) => current.filter((id) => statements.some((item) => item.id === id)));
    } catch (err) {
      if (request === loadRequest.current) setError(err instanceof Error ? err.message : 'Failed to load checks and earnings statements');
    } finally {
      if (request === loadRequest.current) setLoading(false);
    }
  }, [payPeriod.id]);

  const depositsById = useMemo(() => new Map(directDepositItems.map(item => [item.id, item])), [directDepositItems]);

  useEffect(() => {
    setDepositTarget(null); setDeliveryTarget(null); setVoidTarget(null); setReverseTarget(null); setReprintTarget(null); setLostTarget(null);
    setBatchIssueOpen(false);
    listStaleAfterIssue.current = false;
    refocusCheckId.current = null;
    previewRequest.current++;
    setCheckPreview(null);
    setPreviewItem(null);
    setReleaseTarget(null);
    setActionLoading(null);
    // A save still in flight for the previous run no longer holds this one.
    setSavingCheckNumbers(false);
    setPendingAdvance(null);
    setCheckNumberSaveError(null);
    return invalidatePreview;
  }, [runScope, invalidatePreview, setCheckNumberSaveError]);

  const invalidateLoad = useCallback(() => { loadRequest.current++; }, []);

  useEffect(() => {
    void load();
    return invalidateLoad;
  }, [load, refreshToken, invalidateLoad]);

  // A link to one check lands on it once the list has loaded, and opens its
  // Lost check when asked (never for view-only people).
  const landedLink = useRef<string | null>(null);
  useEffect(() => {
    if (loading || !linkedCheckId) return;
    const key = `${runScope}:${linkedCheckId}:${openLost ? 'lost' : 'show'}`;
    if (landedLink.current === key) return;
    const item = checks.find((check) => check.id === linkedCheckId);
    if (!item) return;
    landedLink.current = key;
    const visible = visibleCheckRow(item.id);
    if (visible && typeof visible.scrollIntoView === 'function') visible.scrollIntoView({ block: 'center' });
    if (openLost && !readOnly && offersLostCheck(item)) {
      lostReturnFocus.current = visible ?? null;
      setLostTarget(item);
      onLinkedLostOpened?.();
    }
  }, [checks, linkedCheckId, loading, onLinkedLostOpened, openLost, readOnly, runScope]);

  useEffect(() => {
    if (loading || refocusCheckId.current === null) return;
    const row = visibleCheckRow(refocusCheckId.current);
    refocusCheckId.current = null;
    // Someone who moved on to another field while the list loaded keeps their place.
    if (!document.activeElement || document.activeElement === document.body) row?.focus();
  }, [checks, loading]);

  const isActionLoading = (id: number, action: CheckAction) =>
    actionLoading?.id === id && actionLoading.action === action;

  // Previewing never prepares or issues a check.
  const handlePreviewPdf = async (item: CheckItem) => {
    const request = ++previewRequest.current;
    const scope = currentRunScope.current;
    setActionLoading({ id: item.id, action: 'preview' });
    try {
      const blob = await forPurpose('view', () => checksApi.checkPdf(item.id, isFirstHawaiian4Up ? { startingSlot } : undefined));
      if (request !== previewRequest.current || scope !== currentRunScope.current) return;
      setCheckPreview({
        blob,
        filename: `check_${item.check_number || item.id}.pdf`,
        title: `Check #${item.check_number} — ${item.employee_name}`,
        note: `Review this check here. Get the check ready in Print checks. After handing it over, record it as issued.${isFirstHawaiian4Up ? ' Print the matching stub separately on plain paper.' : ' A separate plain-paper stub is available when needed.'}`,
      });
      setPreviewItem(item);
    } catch (err) {
      if (request === previewRequest.current && scope === currentRunScope.current) {
        notify({ tone: 'error', message: err instanceof Error ? err.message : 'Failed to load check PDF' });
      }
    } finally {
      if (request === previewRequest.current && scope === currentRunScope.current) setActionLoading(null);
    }
  };

  const handleClosePreview = () => {
    previewRequest.current++;
    setCheckPreview(null);
    setPreviewItem(null);
    setActionLoading(null);
  };

  const handleDownloadStubForItem = async (item: Pick<CheckItem, 'id' | 'employee_name'>) => {
    setActionLoading({ id: item.id, action: 'stub' });
    try {
      const result = await forPurpose('save', () => payStubsApi.batchPdf(payPeriod.id, [item.id]));
      const url = URL.createObjectURL(result.blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = result.filename || `paystub_${item.employee_name.replace(/\s+/g, '_')}_${payPeriod.pay_date ?? 'undated'}.pdf`;
      a.click();
      setTimeout(() => URL.revokeObjectURL(url), 100);
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Failed to download pay stub' });
    } finally {
      setActionLoading(null);
    }
  };

  // Opened on the click, before the file is asked for, so a blocked pop-up is never recorded as a print.
  const openStubPrintWindow = () => {
    const printWindow = openPrintWindow();
    if (!printWindow) notify({ tone: 'error', message: 'Pop-up blocked. Please allow pop-ups for this site to print pay stubs.' });
    return printWindow;
  };

  const handlePrintStubForItem = async (item: Pick<CheckItem, 'id' | 'employee_name'>) => {
    const printWindow = openStubPrintWindow();
    if (!printWindow) return;
    setActionLoading({ id: item.id, action: 'stub' });
    try {
      const result = await forPurpose('print', () => payStubsApi.batchPdf(payPeriod.id, [item.id]));
      printWindow.print(result.blob);
    } catch (err) {
      printWindow.close();
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Failed to print pay stub' });
    } finally {
      setActionLoading(null);
    }
  };

  const selectedStubIdSet = new Set(selectedStubIds);

  const selectedStubRequestIds = () =>
    selectedStubIds.length > 0 ? selectedStubIds : undefined;

  const notifySkippedPayStubs = (skippedCount?: number) => {
    if (!skippedCount || selectedStubIds.length > 0) return;
    notify({ tone: 'info', message: `${skippedCount} employee${skippedCount === 1 ? '' : 's'} outside this statement selection were skipped.` });
  };

  const handleDownloadPayStubs = async (all = false) => {
    setBatchLoading(true);
    setBatchAction(selectedStubIds.length > 0 ? 'Generating selected pay stubs...' : 'Generating pay stubs...');
    try {
      const result = all || selectedStubIds.length > 0
        ? await forPurpose('save', () => payStubsApi.batchPdf(payPeriod.id, all ? undefined : selectedStubRequestIds()))
        : await forPurpose('save', () => payStubsApi.batchPdf(payPeriod.id, undefined, true));
      setBatchAction('Downloading pay stubs...');
      const url = URL.createObjectURL(result.blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = result.filename || `paystubs_${payPeriod.pay_date ?? 'undated'}.pdf`;
      a.click();
      notifySkippedPayStubs(result.skippedCount);
      setTimeout(() => URL.revokeObjectURL(url), 100);
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Failed to download pay stubs' });
    } finally {
      setBatchLoading(false);
      setBatchAction(null);
    }
  };

  const handlePrintPayStubs = async (all = false) => {
    const printWindow = openStubPrintWindow();
    if (!printWindow) return;
    setBatchLoading(true);
    setBatchAction(selectedStubIds.length > 0 ? 'Generating selected pay stubs...' : 'Generating pay stubs...');
    try {
      const result = all || selectedStubIds.length > 0
        ? await forPurpose('print', () => payStubsApi.batchPdf(payPeriod.id, all ? undefined : selectedStubRequestIds()))
        : await forPurpose('print', () => payStubsApi.batchPdf(payPeriod.id, undefined, true));
      setBatchAction('Opening pay stubs...');
      printWindow.print(result.blob);
      notifySkippedPayStubs(result.skippedCount);
    } catch (err) {
      printWindow.close();
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Failed to print pay stubs' });
    } finally {
      setBatchLoading(false);
      setBatchAction(null);
    }
  };

  // Prepared or printed paychecks that can be recorded as issued now, and those held back with a reason.
  const readyToIssue = useMemo(() => checks.filter((item) => !item.voided && item.payroll_included !== false
    && (item.check_status === 'prepared' || item.check_status === 'printed')), [checks]);
  const issuableChecks = readyToIssue.filter((item) => !item.source_payment_blocker);
  const heldChecks = readyToIssue.filter((item) => Boolean(item.source_payment_blocker));
  const batchToIssue = issuableChecks.slice(0, MAX_CHECKS_PER_ISSUE);
  // Only printed checks are called printed: a prepared check has a number and a saved PDF, nothing more.
  const printedToIssue = issuableChecks.filter((item) => item.check_status === 'printed').length;
  const preparedToIssue = issuableChecks.length - printedToIssue;
  const issueReadyText = preparedToIssue === 0
    ? `${printedToIssue} printed check${printedToIssue === 1 ? ' is' : 's are'} ready to record as issued.`
    : `${printedToIssue === 0 ? `${preparedToIssue} check${preparedToIssue === 1 ? ' is' : 's are'} saved for printing.` : `${issuableChecks.length} checks: ${printedToIssue} printed, ${preparedToIssue} saved for printing.`} Record a check as issued only after it's printed and handed out.`;

  const checkNumberChanges = useMemo(() => checks.filter((item) =>
    !item.voided && (checkNumberDrafts[item.id] ?? item.check_number ?? '').trim() !== (item.check_number || '').trim()
  ), [checkNumberDrafts, checks]);
  const checkNumberErrors = useMemo(() => {
    const errors: Record<number, string> = {};
    const owners = new Map<string, number[]>();
    checks.filter((item) => !item.voided && item.check_number).forEach((item) => {
      const value = (checkNumberDrafts[item.id] ?? item.check_number ?? '').trim();
      const validationError = checkNumberValidationError(value);
      if (validationError) errors[item.id] = validationError;
      if (value) owners.set(value, [...(owners.get(value) || []), item.id]);
    });
    owners.forEach((ids, number) => {
      if (ids.length > 1) ids.forEach((id) => { errors[id] = `Check #${number} is entered more than once.`; });
    });
    return errors;
  }, [checkNumberDrafts, checks]);

  const discardCheckNumberChanges = () => {
    setCheckNumberDrafts(Object.fromEntries(checks.map((item) => [item.id, item.check_number || ''])));
    setCheckNumberSaveError(null);
    setCheckNumberConflictLink(null);
  };

  const saveCheckNumberChanges = async (confirmed?: NextCheckNumberAdvance) => {
    if (readOnly || checkNumberChanges.length === 0 || Object.keys(checkNumberErrors).length > 0) return;
    setSavingCheckNumbers(true);
    setCheckNumberSaveError(null);
    setCheckNumberConflictLink(null);
    // A save answered after the panel left this visit to the pay run belongs
    // to that visit, and every step of it is ignored.
    const generation = runGenerationRef.current;
    const token = ++saveTokenRef.current;
    const viewRevision = viewRevisionRef.current;
    const active = () => generation === runGenerationRef.current && token === saveTokenRef.current;
    try {
      const changes = checkNumberChanges.map((item) => ({
        source_type: 'payroll_item' as const,
        source_id: item.id,
        check_number: (checkNumberDrafts[item.id] || '').trim(),
      }));
      const reason = 'Saved from the pay period Checks worksheet';
      // Only a confirmed save carries the counter change it agreed to.
      if (confirmed) await checksApi.updateCheckNumbers(payPeriod.id, changes, reason, advanceConfirmation(confirmed));
      else await checksApi.updateCheckNumbers(payPeriod.id, changes, reason);
    } catch (err) {
      if (!active()) return;
      // Nothing was saved. Ask again with the server's numbers (unless the
      // person has searched since), or say that someone else moved the next
      // check number after it was confirmed.
      const advance = nextCheckNumberAdvanceFromError(err);
      const changed = advance ? null : nextCheckNumberChangedFromError(err);
      if (advance) {
        if (viewRevision === viewRevisionRef.current) setPendingAdvance({ advance, drafts: checkNumberDrafts });
      } else if (changed) {
        setPendingAdvance(null);
        setCheckNumberSaveError(changed.message);
      } else {
        const conflict = checkNumberConflictFromError(err);
        setCheckNumberSaveError(conflict?.message ?? (err instanceof Error ? err.message : 'Could not save check numbers. No changes were applied.'));
        setCheckNumberConflictLink(conflict?.link ?? null);
      }
      setSavingCheckNumbers(false);
      return;
    }
    if (!active()) return;
    setPendingAdvance(null);
    // Saved. A failed reload must not read as a failed save.
    try {
      await load();
      if (!active()) return;
      await onChecksChanged?.();
    } catch {
      if (active()) notify({ tone: 'warning', message: "Check numbers saved, but the list didn't refresh. Reload the page to see them." });
    } finally {
      if (active()) setSavingCheckNumbers(false);
    }
  };

  // ---- Void complete callback ----
  const handleVoidComplete = async () => {
    if (currentRunScope.current !== runScope) return;
    setVoidTarget(null);
    setReverseTarget(null);
    await Promise.all([load(), onChecksChanged?.()]);
  };

  // ---- Reprint complete callback ----
  const handleReprintComplete = async () => {
    if (currentRunScope.current !== runScope) return;
    if (lostTarget) refocusCheckId.current = lostTarget.id;
    setReprintTarget(null);
    setLostTarget(null);
    await Promise.all([load(), onChecksChanged?.()]);
  };

  const closeReleaseDialog = async () => {
    if (releaseTarget) refocusCheckId.current = releaseTarget.id;
    setReleaseTarget(null);
    await load();
  };

  const handleReleaseComplete = async () => {
    if (currentRunScope.current !== runScope) return;
    await closeReleaseDialog();
    if (currentRunScope.current !== runScope) return;
    try {
      await onChecksChanged?.();
    } catch {
      if (currentRunScope.current === runScope) {
        notify({ tone: 'warning', message: "Check number released, but payroll totals didn't refresh. Reload the page to see them." });
      }
    }
  };

  if (payPeriod.status !== 'committed') {
    return (
      <div className="p-4 bg-yellow-50 border border-yellow-200 rounded-lg text-sm text-yellow-800">
        {isTestWorkspaceCompany(activeCompany)
          ? 'Payments and official earnings statements are unavailable in test workspaces. Review the payroll results in this workspace.'
          : 'Check printing is only available for committed pay periods.'}
      </div>
    );
  }

  if (loading) {
    return (
      <div className="flex items-center justify-center py-8 text-gray-500 text-sm">
        Loading checks and earnings statements…
      </div>
    );
  }

  if (error) {
    return (
      <div className="p-4 bg-red-50 border border-red-200 rounded-lg text-sm text-red-800">
        {error}
        <button className="ml-2 underline" onClick={load}>Retry</button>
      </div>
    );
  }

  const isFirstHawaiian4Up = meta?.check_stock_type === 'first_hawaiian_4up';
  const normalizedSearch = searchTerm.trim().toLowerCase();
  const filteredChecks = normalizedSearch
    ? checks.filter((item) => {
        const statusLabel = item.check_status || (item.check_number ? 'unprinted' : 'no check');

        return [
          item.employee_name,
          item.check_number,
          statusLabel,
        ].some((value) => value?.toLowerCase().includes(normalizedSearch));
      })
    : checks;
  // The search comes from the Payroll tab's employee search, so name it here.
  const pageSearchNote = `“${searchTerm.trim()}”, the search on the Payroll tab`;
  const checksById = new Map(checks.map((item) => [item.id, item]));
  const statementSearchTerms = [normalizedSearch, statementSearch.trim().toLowerCase()].filter(Boolean);
  const filteredStatements = statementItems.filter((item) =>
    statementSearchTerms.every((term) => item.employee_name.toLowerCase().includes(term)));
  const stubEligibleIds = filteredStatements.map((item) => item.id);
  const allVisibleStubsSelected = stubEligibleIds.length > 0 && stubEligibleIds.every((id) => selectedStubIdSet.has(id));
  const hasPrintableStub = statementItems.length > 0;
  // The checks index serializes this run's effective method as payment_delivery_method.
  const hasNonCheckStub = statementItems.some((item) =>
    item.statement_only || item.payment_delivery_method !== 'paper_check' || Number(item.net_pay) <= 0);
  const hasPhysicalChecks = checks.some((item) => !item.voided && Number(item.net_pay) > 0);
  const directDepositCount = statementItems.filter((item) => !item.statement_only && item.payment_delivery_method === 'direct_deposit').length;
  const statementOnlyCount = statementItems.filter((item) => item.statement_only).length;

  const toggleStubSelection = (item: EarningsStatementItem) => {
    setSelectedStubIds((current) =>
      current.includes(item.id) ? current.filter((id) => id !== item.id) : [...current, item.id]
    );
  };

  const toggleAllVisibleStubs = () => {
    setSelectedStubIds((current) => {
      const currentSet = new Set(current);
      if (allVisibleStubsSelected) {
        stubEligibleIds.forEach((id) => currentSet.delete(id));
      } else {
        stubEligibleIds.forEach((id) => currentSet.add(id));
      }
      return Array.from(currentSet);
    });
  };

  const handleViewStatement = async (item: EarningsStatementItem) => {
    const request = loadRequest.current;
    setActionLoading({ id: item.id, action: 'stub' });
    try {
      const result = await forPurpose('view', () => payStubsApi.batchPdf(payPeriod.id, [item.id]));
      if (request === loadRequest.current) setStatementPreview({
        blob: result.blob,
        filename: result.filename || `earnings_statement_${item.id}.pdf`,
        title: `Earnings statement — ${item.employee_name}`,
        note: 'Print on plain paper. This statement does not issue a check or bank transfer.',
      });
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Failed to open earnings statement' });
    } finally {
      setActionLoading(null);
    }
  };

  return (
    <div className="space-y-4">
      {/* Header + batch actions */}
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="space-y-1 text-sm text-gray-600">
          {meta && (
            <>
              <div className="flex flex-wrap gap-x-4 gap-y-1">
                <span><span className="font-medium text-gray-900">{meta.total}</span> paper checks</span>
                {meta.direct_deposit_count > 0 && <span><span className="font-medium text-blue-700">{meta.direct_deposit_count}</span> direct-deposit stubs</span>}
              </div>
              {meta.total > 0 && (
                <div role="group" aria-label="Paper check status" className="flex flex-wrap gap-x-4 gap-y-1">
                  <span className="font-medium text-gray-900">Paper check status</span>
                  <span><span className="font-medium text-yellow-700">{meta.unprinted}</span> not saved yet</span>
                  <span><span className="font-medium text-blue-700">{meta.prepared}</span> saved for printing</span>
                  <span><span className="font-medium text-green-700">{meta.printed}</span> printed</span>
                  <span><span className="font-medium text-success-700">{meta.delivered}</span> issued</span>
                  {meta.voided > 0 && (
                    <span><span className="font-medium text-red-700">{meta.voided}</span> voided</span>
                  )}
                </div>
              )}
            </>
          )}
          {normalizedSearch && (
            <span>
              Showing <span className="font-medium text-gray-900">{filteredChecks.length}</span> of{' '}
              <span className="font-medium text-gray-900">{checks.length}</span>
            </span>
          )}
        </div>

        <div className="grid w-full grid-cols-1 gap-2 sm:flex sm:w-auto sm:flex-wrap sm:items-center sm:justify-end [&>button]:w-full sm:[&>button]:w-auto">
          {isFirstHawaiian4Up && (
            <label className="flex items-center gap-2 text-sm text-gray-600">
              Start slot
              <select
                className="rounded border border-gray-300 bg-white px-2 py-1 text-sm"
                value={startingSlot}
                onChange={(e) => setStartingSlot(Number(e.target.value))}
                disabled={batchLoading}
              >
                <option value={1}>1</option>
                <option value={2}>2</option>
                <option value={3}>3</option>
                <option value={4}>4</option>
              </select>
            </label>
          )}
          {batchAction && (
            <span className="text-sm text-blue-600 animate-pulse mr-2">{batchAction}</span>
          )}
        </div>
      </div>

      {isFirstHawaiian4Up && hasPhysicalChecks && (
        <div className="rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-900">
          First Hawaiian 4-Up checks do not include a pay stub on the check stock. Print matching stubs on plain white paper after printing checks.
        </div>
      )}

      {hasPhysicalChecks && <section aria-label="Paying by check: what to do" className="rounded-xl border border-blue-100 bg-blue-50 px-4 py-3 text-sm text-blue-950">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <p className="font-semibold">Paying by check, step by step</p>
            <ol className="mt-1 list-decimal space-y-1 pl-5 leading-6">
              <li>Choose <strong>Print checks</strong>, check the numbers, and choose <strong>Get checks ready</strong> to save the PDF.</li>
              <li>Open the saved PDF and print it on your check paper.</li>
              <li>Once a check is handed to the business or the employee, choose <strong>Record Issued</strong> for it below, or <strong>Record all as issued</strong> when they all went out the same day.</li>
            </ol>
            <p className="mt-1 text-xs leading-5 text-blue-900">
              The business&apos;s later handout does not change the issue date.
              {checks.some((item) => item.aire_linked && !item.voided) && ' Linked time tracking hours are marked paid only when a check is recorded as issued.'}
            </p>
          </div>
          <CheckPrintingSetupLink />
        </div>
        {!readOnly && readyToIssue.length > 0 && (
          <div className="mt-3 flex flex-col gap-2 border-t border-blue-100 pt-3 sm:flex-row sm:items-center sm:justify-between">
            <div className="text-sm leading-5">
              <p>{issueReadyText}</p>
              {issuableChecks.length > MAX_CHECKS_PER_ISSUE && <p className="text-xs text-blue-900">Up to {MAX_CHECKS_PER_ISSUE} are recorded at a time; record the rest after.</p>}
              {heldChecks.length > 0 && (
                <p className="text-xs text-amber-900">
                  Not included: {heldChecks.map((item) => `#${item.check_number} ${item.employee_name} (${blockerWords(item)})`).join('; ')}.
                </p>
              )}
            </div>
            <Button className="shrink-0 max-sm:min-h-[44px]" disabled={batchToIssue.length === 0} onClick={() => setBatchIssueOpen(true)}>
              Record all as issued ({batchToIssue.length})
            </Button>
          </div>
        )}
      </section>}

      <section aria-label="Earnings statements" className="rounded-2xl border border-neutral-200 bg-white p-4 shadow-sm sm:p-6">
        <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h3 className="font-semibold text-neutral-950">Earnings statements</h3>
            <p className="mt-2 max-w-2xl text-sm text-neutral-600">Includes paper checks, direct deposits, and earned pay reduced to $0 by deductions. Statements print on plain paper and do not issue a payment.</p>
            <p className="mt-2 text-sm text-neutral-600">{statementItems.length} statement{statementItems.length === 1 ? '' : 's'} · {directDepositCount} direct deposit{directDepositCount === 1 ? '' : 's'} · {statementOnlyCount} statement only</p>
          </div>
          <div className="grid grid-cols-1 gap-2 sm:flex sm:flex-wrap sm:justify-end">
            <Button size="sm" onClick={() => void handlePrintPayStubs()} disabled={batchLoading || (!selectedStubIds.length && !hasNonCheckStub)}>
              {selectedStubIds.length ? `Print ${selectedStubIds.length} selected statement${selectedStubIds.length === 1 ? '' : 's'}` : 'Print non-check statements'}
            </Button>
            <Button size="sm" variant="outline" onClick={() => void handleDownloadPayStubs()} disabled={batchLoading || (!selectedStubIds.length && !hasNonCheckStub)}>
              {selectedStubIds.length ? 'Download selected statements' : 'Download non-check statements'}
            </Button>
          </div>
        </div>
        <p className="mt-3 text-sm text-neutral-600">Non-check statements include direct deposit and statement-only employees. Top-check stock already includes a stub. Use all statements when separate paper-check stubs are needed. Select employees below to print specific statements.</p>
        <div className="mt-3 flex flex-wrap gap-2">
          <Button size="sm" variant="outline" onClick={() => void handlePrintPayStubs(true)} disabled={batchLoading || !hasPrintableStub}>Print all earnings statements</Button>
          <Button size="sm" variant="outline" onClick={() => void handleDownloadPayStubs(true)} disabled={batchLoading || !hasPrintableStub}>Download all earnings statements</Button>
        </div>
        {statementItems.length > 0 ? (
          <>
            <div className="mt-4 flex flex-col gap-4 sm:flex-row sm:items-center sm:justify-between">
              <Input aria-label="Search earnings statements" placeholder="Search employees…" value={statementSearch} onChange={(event) => setStatementSearch(event.target.value)} className="sm:max-w-xs" />
              <div className="flex flex-wrap items-center gap-4 text-sm">
                <label className="flex min-h-12 items-center gap-2">
                  <input type="checkbox" className="h-4 w-4" checked={allVisibleStubsSelected} onChange={toggleAllVisibleStubs} disabled={stubEligibleIds.length === 0} aria-label="Select all visible earnings statements" />
                  Select visible
                </label>
                {selectedStubIds.length > 0 && <Button size="sm" variant="outline" onClick={() => setSelectedStubIds([])}>Clear selection ({selectedStubIds.length})</Button>}
              </div>
            </div>
            {filteredStatements.length === 0 && <p className="mt-4 text-sm text-neutral-500">{normalizedSearch && !statementSearch.trim() ? `No earnings statements match ${pageSearchNote}.` : 'No earnings statements match this search.'}</p>}
            {[true, false].map((statementOnly) => {
              const groupItems = filteredStatements.filter((item) => item.statement_only === statementOnly);
              if (!groupItems.length) return null;
              return (
                <div key={String(statementOnly)} className="mt-4">
                  <h4 className="text-sm font-semibold text-neutral-800">{statementOnly ? 'Statement only · no payment issued' : 'Paychecks and direct deposits'} ({groupItems.length})</h4>
                  <ul className="mt-2 space-y-2">
                    {groupItems.map((item) => {
                      const check = !readOnly && !statementOnly && item.payment_delivery_method !== 'direct_deposit' ? checksById.get(item.id) : undefined;
                      return (
                        <li key={item.id} className="rounded-xl border border-neutral-200 p-4 sm:grid sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center sm:gap-4" aria-label={`Earnings statement for ${item.employee_name}`}>
                          <div>
                            <label className="flex min-h-12 items-center gap-4">
                              <input type="checkbox" className="h-4 w-4 shrink-0" checked={selectedStubIdSet.has(item.id)} onChange={() => toggleStubSelection(item)} aria-label={`Select earnings statement for ${item.employee_name}`} />
                              <span className="min-w-0 break-words font-semibold text-neutral-950">{item.employee_name}</span>
                            </label>
                            <CancellationSyncNotice state={item.payment_cancellation_sync} reviewHref={timeTrackingReviewHref} />
                            <p className="ml-8 text-xs text-neutral-600">{item.statement_only ? 'No payment issued' : item.payment_delivery_method === 'direct_deposit' ? 'Direct deposit' : 'Paper check'} · Gross {formatCurrency(item.gross_pay)} · Deductions {formatCurrency(item.total_deductions)} · Net {formatCurrency(item.net_pay)}</p>
                          </div>
                          <div className="mt-4 grid grid-cols-2 gap-2 sm:mt-0 sm:flex sm:flex-wrap sm:justify-end [&>button]:min-h-11">
                            <BankPaymentEvidence readOnly={readOnly} item={depositsById.get(item.id)} onConfirm={setDepositTarget} />
                            {!readOnly && !item.statement_only && onChangePaymentMethod && <Button size="sm" variant="outline" aria-label={`Change payment method for ${item.employee_name}`} onClick={() => onChangePaymentMethod(item.id)}>Change method</Button>}
                            <Button size="sm" variant="outline" onClick={() => void handleViewStatement(item)} disabled={isActionLoading(item.id, 'stub')}>View</Button>
                            <Button size="sm" variant="outline" onClick={() => void handlePrintStubForItem(item)} disabled={isActionLoading(item.id, 'stub')}>Print</Button>
                            <Button size="sm" variant="outline" className={item.statement_only || !onChangePaymentMethod ? 'col-span-2 sm:col-span-1' : undefined} onClick={() => void handleDownloadStubForItem(item)} disabled={isActionLoading(item.id, 'stub')}>Download</Button>
                            {check && offersLostCheck(check) && <Button size="sm" variant="outline"
                              className="col-span-2 border-orange-300 text-orange-700 hover:bg-orange-50"
                              onClick={(event) => { lostReturnFocus.current = event.currentTarget; setLostTarget(check); }}
                              disabled={actionLoading?.id === check.id}
                              aria-label={`${LOST_CHECK_LABEL} #${check.check_number} for ${item.employee_name} (also for torn or damaged checks)`}>
                              {LOST_CHECK_LABEL}<span className="ml-1.5 text-xs font-normal">· Torn or damaged too</span>
                            </Button>}
                          </div>
                        </li>
                      );
                    })}
                  </ul>
                </div>
              );
            })}
          </>
        ) : <p className="mt-4 text-sm text-neutral-500">No earnings statements are needed for this run. Employees with no payroll activity are omitted.</p>}
      </section>

      {checkNumberChanges.length > 0 && (
        <div className="flex flex-col gap-3 rounded-xl border border-amber-300 bg-amber-50 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
          <div>
            <p className="text-sm font-semibold text-amber-950">
              {checkNumberChanges.length} unsaved check-number change{checkNumberChanges.length === 1 ? '' : 's'}
            </p>
            <p className="mt-0.5 text-xs text-amber-800">Review the highlighted fields. Nothing changes until you save.</p>
          </div>
          {!activeAdvance && <div className="flex gap-2">
            <Button size="sm" variant="outline" onClick={discardCheckNumberChanges} disabled={savingCheckNumbers}>Discard</Button>
            <Button ref={saveCheckNumbersButtonRef} size="sm" onClick={() => void saveCheckNumberChanges()} disabled={readOnly || savingCheckNumbers || Object.keys(checkNumberErrors).length > 0}>
              {savingCheckNumbers ? 'Saving…' : 'Save check numbers'}
            </Button>
          </div>}
        </div>
      )}
      {checkNumberChanges.length > 0 && activeAdvance && (
        <NextCheckNumberAdvancePrompt
          advance={activeAdvance}
          saving={savingCheckNumbers}
          onConfirm={() => void saveCheckNumberChanges(activeAdvance)}
          onCancel={() => { restoreSaveFocusRef.current = true; setPendingAdvance(null); }}
        />
      )}
      {checkNumberSaveError && <ActionFeedback retryKey={checkNumberSaveErrorFeedbackAttempt} tone="error" message={checkNumberSaveError} />}
      {checkNumberSaveError && <CheckNumberConflictLink link={checkNumberConflictLink} className="mt-1" />}

      {/* Checks table */}
      {filteredChecks.length === 0 ? (
        <div className="py-8 text-center text-gray-500 text-sm">
          {normalizedSearch ? `No checks match ${pageSearchNote}.` : <>
            No paper checks were issued for this pay period.
            <span className="mt-1 block">Tax payments, other checks and every check written so far are on <InAppLink className="font-semibold text-primary-700 underline" to="/checks-payments">Payments &amp; check register</InAppLink>.</span>
          </>}
        </div>
      ) : (
        <>
          <div className="space-y-3 sm:hidden">
            {filteredChecks.map((item) => {
              const latestEvent = item.events?.[item.events.length - 1];
              const shouldShowReason = Boolean(
                latestEvent?.reason && ['voided', 'reprinted', 'replaced', 'renumbered'].includes(latestEvent.event_type)
              );

              return (
                <div key={item.id} data-check-row={item.id} tabIndex={-1}>
                <MobileRecordCard tone={item.voided ? 'muted' : 'default'} className={linkedCheckId === item.id ? 'ring-2 ring-primary-300' : undefined}>
                  <div className="flex items-start justify-between gap-3">
                    <div className="min-w-0">
                      <p className="truncate font-semibold text-neutral-950">{item.employee_name}</p>
                      {item.department_name && <p className="truncate text-sm text-neutral-500">{item.department_name}</p>}
                    </div>
                    {checkStatusBadge(item)}
                  </div>

                  <div className="mt-4 grid grid-cols-1 gap-3">
                    <MobileField label="Net pay" value={formatCurrency(item.net_pay)} />
                  </div>

                  {item.number_release && <ReleasedCheckNumber history={item.number_release} />}
                  {item.number_release_review && <div className="mt-2">{releaseAction(item)}</div>}
                  {item.reprint_of_check_number && (
                    <p className="mt-2 text-xs text-orange-700">Replaces #{item.reprint_of_check_number}</p>
                  )}

                  {latestEvent && (
                    <div className="mt-3 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-xs text-neutral-600">
                      <p>
                        Last event: {eventLabel(latestEvent.event_type)} #{latestEvent.check_number || '—'}
                        {latestEvent.user_name ? ` by ${latestEvent.user_name}` : ''}
                        {formatEventTime(latestEvent.created_at) ? ` · ${formatEventTime(latestEvent.created_at)}` : ''}
                      </p>
                      {shouldShowReason && <p className="mt-1 text-orange-700">Reason: {latestEvent.reason}</p>}
                    </div>
                  )}

                  <CancellationSyncNotice state={item.payment_cancellation_sync} reviewHref={timeTrackingReviewHref} />

                  {!item.voided && item.check_number && (
                    <div className="mt-4 rounded-xl border border-slate-200 bg-slate-50 p-3">
                      <p className="mb-2 text-xs font-medium text-slate-500">Check number</p>
                      <InlineCheckNumberField
                        value={checkNumberDrafts[item.id] ?? item.check_number ?? ''}
                        ariaLabel={`Check number for ${item.employee_name}`}
                        disabled={readOnly || savingCheckNumbers || !canEditPayrollCheckNumber(item)}
                        dirty={checkNumberChanges.some((changed) => changed.id === item.id)}
                        error={checkNumberErrors[item.id]}
                        onChange={(value) => setCheckNumberDrafts((current) => ({ ...current, [item.id]: value }))}
                        onReset={() => setCheckNumberDrafts((current) => ({ ...current, [item.id]: item.check_number || '' }))}
                      />
                    </div>
                  )}

                  <MobileCardActions className="grid grid-cols-2">
                    {item.check_number && (
                      <Button
                        size="sm"
                        variant="outline"
                        onClick={() => handlePreviewPdf(item)}
                        disabled={isActionLoading(item.id, 'preview')}
                        className={item.voided ? 'text-gray-500' : ''}
                      >
                        {isActionLoading(item.id, 'preview') ? 'Loading…' : item.voided ? 'Void PDF' : 'Preview'}
                      </Button>
                    )}
                    {!item.voided && (
                      <Button size="sm" variant="outline" onClick={() => void handlePrintStubForItem(item)} disabled={isActionLoading(item.id, 'stub')}>
                        {isActionLoading(item.id, 'stub') ? 'Loading…' : 'Stub'}
                      </Button>
                    )}
                    {!readOnly && !item.voided && (item.check_status === 'prepared' || item.check_status === 'printed') && (
                      <Button size="sm" className="max-sm:min-h-[44px]" onClick={() => setDeliveryTarget(item)} disabled={Boolean(item.source_payment_blocker)} title={blockerWords(item)}>
                        Record Issued
                      </Button>
                    )}
                    {!readOnly && offersLostCheck(item) && (
                      <Button size="sm" variant="outline" onClick={() => { lostReturnFocus.current = null; setLostTarget(item); }} disabled={actionLoading?.id === item.id} aria-label={`${LOST_CHECK_LABEL} #${item.check_number} for ${item.employee_name}`} className="border-orange-300 text-orange-700 hover:bg-orange-50">
                        {LOST_CHECK_LABEL}
                      </Button>
                    )}
                    {!readOnly && !offersLostCheck(item) && item.payroll_included !== false && item.check_number && (
                      <Button size="sm" variant="outline" onClick={() => setReprintTarget(item)} disabled={actionLoading?.id === item.id} className="border-orange-300 text-orange-700 hover:bg-orange-50">
                        Reissue
                      </Button>
                    )}
                    {!readOnly && !item.voided && item.check_number && (
                      <Button size="sm" variant="outline" onClick={() => setVoidTarget(item)} disabled={actionLoading?.id === item.id} className="border-red-300 text-red-700 hover:bg-red-50">
                        Void
                      </Button>
                    )}
                    {!readOnly && item.voided && item.payroll_included !== false && <Button size="sm" variant="outline" onClick={() => setReverseTarget(item)}>Reverse paycheck</Button>}
                    {item.voided && <span className="text-xs italic text-red-600" title={item.void_reason ?? undefined}>Voided</span>}
                  </MobileCardActions>
                </MobileRecordCard>
                </div>
              );
            })}
          </div>

          <div className="hidden max-w-full overflow-x-auto overscroll-x-contain sm:block">
            <table className="min-w-[760px] w-full border-collapse text-sm">
            <thead>
              <tr className="border-b border-gray-200 bg-gray-50">
                <th className="px-3 py-2 text-left font-medium text-gray-600">Check #</th>
                <th className="px-3 py-2 text-left font-medium text-gray-600">Employee</th>
                <th className="px-3 py-2 text-right font-medium text-gray-600">Net Pay</th>
                <th className="px-3 py-2 text-center font-medium text-gray-600">Status</th>
                <th className="px-3 py-2 text-right font-medium text-gray-600">Actions</th>
              </tr>
            </thead>
            <tbody>
              {filteredChecks.map((item) => (
                <tr
                  key={item.id}
                  data-check-row={item.id} tabIndex={-1}
                  className={`border-b border-gray-100 hover:bg-gray-50 ${item.voided ? 'opacity-60' : ''} ${linkedCheckId === item.id ? 'bg-primary-50 ring-2 ring-inset ring-primary-300' : ''}`}
                >
                  <td className="px-3 py-2 text-gray-800">
                    <div className="flex items-center gap-2">
                      {item.number_release ? <ReleasedCheckNumber history={item.number_release} /> : item.voided || !item.check_number ? (
                        <span className="font-mono">{item.check_number || '—'}</span>
                      ) : (
                        <InlineCheckNumberField
                          value={checkNumberDrafts[item.id] ?? item.check_number ?? ''}
                          ariaLabel={`Check number for ${item.employee_name}`}
                          disabled={readOnly || savingCheckNumbers || !canEditPayrollCheckNumber(item)}
                          dirty={checkNumberChanges.some((changed) => changed.id === item.id)}
                          error={checkNumberErrors[item.id]}
                          onChange={(value) => setCheckNumberDrafts((current) => ({ ...current, [item.id]: value }))}
                          onReset={() => setCheckNumberDrafts((current) => ({ ...current, [item.id]: item.check_number || '' }))}
                        />
                      )}
                      {item.reprint_of_check_number && (
                        <span className="text-xs text-orange-700" title={`Reissued replacement for #${item.reprint_of_check_number}`}>
                          replaces #{item.reprint_of_check_number}
                        </span>
                      )}
                    </div>
                  </td>
                  <td className="px-3 py-2 text-gray-900">
                    <CancellationSyncNotice state={item.payment_cancellation_sync} reviewHref={timeTrackingReviewHref} />
                    <div className="space-y-0.5">
                      <div>{item.employee_name}</div>
                      {item.department_name && (
                        <div className="text-xs text-gray-500">{item.department_name}</div>
                      )}
                      {item.events && item.events.length > 0 && (() => {
                        const latest = item.events[item.events.length - 1];
                        const shouldShowReason = Boolean(
                          latest.reason && ['voided', 'reprinted', 'replaced', 'renumbered'].includes(latest.event_type)
                        );
                        return (
                          <div className="space-y-0.5 text-xs text-gray-500">
                            <div>
                              Last event: {eventLabel(latest.event_type)} #{latest.check_number || '—'}
                              {latest.user_name ? ` by ${latest.user_name}` : ''}
                              {formatEventTime(latest.created_at) ? ` · ${formatEventTime(latest.created_at)}` : ''}
                            </div>
                            {shouldShowReason && (
                              <div className="max-w-md text-orange-700">
                                Reason: {latest.reason}
                              </div>
                            )}
                          </div>
                        );
                      })()}
                    </div>
                  </td>
                  <td className="px-3 py-2 text-right font-medium text-gray-900">
                    {formatCurrency(item.net_pay)}
                  </td>
                  <td className="px-3 py-2 text-center">
                    {checkStatusBadge(item)}
                  </td>
                  <td className="px-3 py-2">
                    <div className="flex justify-end gap-1">
                      {/* Preview check PDF */}
                      {item.check_number && (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={() => handlePreviewPdf(item)}
                          disabled={isActionLoading(item.id, 'preview')}
                          className={`text-xs px-2 py-1 ${item.voided ? 'text-gray-500' : ''}`}
                        >
                          {isActionLoading(item.id, 'preview') ? '…' : item.voided ? 'VOID PDF' : 'Preview'}
                        </Button>
                      )}

                      {!item.voided && (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={() => void handlePrintStubForItem(item)}
                          disabled={isActionLoading(item.id, 'stub')}
                          className="text-xs px-2 py-1"
                        >
                          {isActionLoading(item.id, 'stub') ? '…' : 'Stub'}
                        </Button>
                      )}

                      {!readOnly && !item.voided && (item.check_status === 'prepared' || item.check_status === 'printed') && (
                        <Button
                          size="sm"
                          onClick={() => setDeliveryTarget(item)}
                          disabled={Boolean(item.source_payment_blocker)}
                          title={blockerWords(item)}
                          className="text-xs px-2 py-2"
                        >
                          Record Issued
                        </Button>
                      )}

                      {/* A lost, stolen or damaged check: one action, the reissue flow behind it */}
                      {!readOnly && offersLostCheck(item) && (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={() => { lostReturnFocus.current = null; setLostTarget(item); }}
                          disabled={actionLoading?.id === item.id}
                          aria-label={`${LOST_CHECK_LABEL} #${item.check_number} for ${item.employee_name}`}
                          className="text-xs px-2 py-1 text-orange-700 border-orange-300 hover:bg-orange-50"
                        >
                          {LOST_CHECK_LABEL}
                        </Button>
                      )}

                      {/* Reissue a voided check (its wages are still owed) */}
                      {!readOnly && !offersLostCheck(item) && item.payroll_included !== false && item.check_number && (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={() => setReprintTarget(item)}
                          disabled={actionLoading?.id === item.id}
                          className="text-xs px-2 py-1 text-orange-700 border-orange-300 hover:bg-orange-50"
                        >
                          Reissue
                        </Button>
                      )}

                      {/* Void */}
                      {!readOnly && !item.voided && item.check_number && (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={() => setVoidTarget(item)}
                          disabled={actionLoading?.id === item.id}
                          className="text-xs px-2 py-1 text-red-700 border-red-300 hover:bg-red-50"
                        >
                          Void
                        </Button>
                      )}

                      {!readOnly && item.voided && item.payroll_included !== false && <Button size="sm" variant="outline" onClick={() => setReverseTarget(item)}>Reverse paycheck</Button>}
                      {releaseAction(item)}
                      {/* Void history indicator */}
                      {item.voided && (
                        <span className="text-xs text-red-600 italic" title={item.void_reason ?? undefined}>
                          Voided
                        </span>
                      )}
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
            </table>
          </div>
        </>
      )}

      {readOnly && <p role="status" className="rounded-xl border border-amber-200 bg-amber-50 p-3 text-sm text-amber-900">{companyReadOnlyMessage(activeCompany)}</p>}

      {/* Modals */}
      {!readOnly && releaseTarget && payPeriod.company_id && <CheckNumberReleaseDialog item={releaseTarget} companyId={payPeriod.company_id}
        onClose={() => { void closeReleaseDialog(); }}
        onComplete={handleReleaseComplete} />}
      {reverseTarget && <VoidCheckModal operation="reverse" readOnly={readOnly} item={reverseTarget} onClose={() => setReverseTarget(null)} onComplete={handleVoidComplete} />}
      {voidTarget && (
        <VoidCheckModal
          readOnly={readOnly}
          item={voidTarget}
          onClose={() => setVoidTarget(null)}
          onComplete={handleVoidComplete}
        />
      )}
      {reprintTarget && (
        <ReprintCheckModal
          readOnly={readOnly}
          item={reprintTarget}
          onClose={() => setReprintTarget(null)}
          onComplete={handleReprintComplete}
        />
      )}
      {lostTarget && (
        <LostCheckDialog
          readOnly={readOnly}
          item={lostTarget}
          returnFocusRef={lostReturnFocus}
          onClose={() => setLostTarget(null)}
          onComplete={handleReprintComplete}
          onPrintChecks={onPrintChecks}
        />
      )}
      {depositTarget && (
        <RecordDirectDepositPaymentDialog
          readOnly={readOnly}
          item={depositTarget}
          onClose={() => setDepositTarget(null)}
          onComplete={async () => {
            if (currentRunScope.current !== runScope) return;
            setDepositTarget(null);
            try { await Promise.all([load(), onChecksChanged?.()]); }
            catch { notify({ tone: 'warning', message: 'Bank payment was recorded, but the payroll summary could not refresh. Refresh this run before another action.' }); }
          }}
        />
      )}
      {batchIssueOpen && (
        <RecordChecksIssuedDialog
          readOnly={readOnly}
          payPeriodId={payPeriod.id}
          payDate={payPeriod.pay_date}
          checks={batchToIssue}
          onClose={() => {
            setBatchIssueOpen(false);
            if (!listStaleAfterIssue.current) return;
            listStaleAfterIssue.current = false;
            void load();
          }}
          onComplete={async () => {
            if (currentRunScope.current !== runScope) return;
            listStaleAfterIssue.current = false;
            setBatchIssueOpen(false);
            await Promise.all([load(), onChecksChanged?.()]);
          }}
          onStale={() => { listStaleAfterIssue.current = true; }}
        />
      )}
      {deliveryTarget && (
        <RecordCheckDeliveryDialog
          readOnly={readOnly}
          payDate={payPeriod.pay_date}
          item={deliveryTarget}
          onClose={() => {
            setDeliveryTarget(null);
            if (!listStaleAfterIssue.current) return;
            listStaleAfterIssue.current = false;
            void load();
          }}
          onComplete={async () => {
            if (currentRunScope.current !== runScope) return;
            listStaleAfterIssue.current = false;
            setDeliveryTarget(null);
            await Promise.all([load(), onChecksChanged?.()]);
          }}
          onStale={() => { listStaleAfterIssue.current = true; }}
        />
      )}

      <PdfPreview artifact={statementPreview} onClose={() => setStatementPreview(null)} />

      <PdfPreview artifact={checkPreview} onClose={handleClosePreview} actions={previewItem && !previewItem.voided ? <>
        <Button variant="outline" disabled={isActionLoading(previewItem.id, 'stub')} onClick={() => void handlePrintStubForItem(previewItem)}>Print Stub</Button>
        <Button variant="outline" disabled={isActionLoading(previewItem.id, 'stub')} onClick={() => void handleDownloadStubForItem(previewItem)}>Download Stub</Button>
      </> : null} />
    </div>
  );
}
