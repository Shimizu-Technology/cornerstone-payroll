import { useEffect, useLayoutEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { AlreadyPaidButton } from './AlreadyPaidButton';
import { PaymentHoldNote } from './PaymentHoldNote';
import { UnsavedPayrollChangesGuard } from '@/components/routing/UnsavedPayrollChangesGuard';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { useCompany } from '@/contexts/CompanyContext';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { paymentHoldFromError } from '@/lib/payrollSourceHold';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { formatCurrency } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { remittanceRecording, type RecordedProof, type RecordingContext } from '@/services/remittance-recording';
import type { PayrollLiabilityCenter, PayrollLiabilityCenterObligation } from '@/types';

const PAYERS = [
  { value: 'cornerstone', label: 'Cornerstone' },
  { value: 'client', label: 'Client' },
  { value: 'other', label: 'Other payer' },
];

const METHODS = [
  { value: 'ach', label: 'ACH' },
  { value: 'eftps', label: 'EFTPS' },
  { value: 'wire', label: 'Wire' },
  { value: 'card', label: 'Card' },
  { value: 'check', label: 'Cornerstone check' },
  { value: 'client_paper_check', label: 'Check written by the client or another payer' },
  { value: 'cash', label: 'Cash' },
  { value: 'other', label: 'Other' },
];

const EVIDENCE = [
  { value: 'reference_only', label: 'Reference only' },
  { value: 'electronic_confirmation', label: 'Electronic confirmation' },
  { value: 'independently_verified', label: 'Independently verified' },
];

const WITHDRAWAL_REASONS = [
  { value: 'entered_in_error', label: 'Entered in error' },
  { value: 'duplicate', label: 'Duplicate' },
  { value: 'returned', label: 'Payment returned' },
  { value: 'not_for_this_period', label: 'Not for this payroll period' },
];

const WAGE_BASES = [
  { value: 'signed_receipts', label: 'Signed receipts' },
  { value: 'client_confirmation', label: 'Client confirmation' },
  { value: 'bank_statement', label: 'Bank statement' },
  { value: 'other', label: 'Other evidence' },
];

function message(caught: unknown) {
  return caught instanceof Error ? caught.message : 'The evidence could not be saved. Try again.';
}

type DuplicateReceipt = { id: number; recordedOn: string; canApplyAfterReview: boolean };
const UNSAVED_PAYMENT_MESSAGE = 'You have unsaved payment evidence. Leave without saving?';
const SAVE_IN_PROGRESS_MESSAGE = 'This is still being saved. If you leave now, check Payment and wage evidence in Taxes owed to see whether it was saved.';
type SaveFailure = (caught: unknown, action: string) => boolean;
type SaveNotice = { text: string; role: 'status' | 'alert' };
type SaveResult = { notice: SaveNotice; withdrawnId?: number; reloadEvidence?: boolean; focus?: boolean };

function duplicateReceipt(caught: unknown): DuplicateReceipt | null {
  if (!(caught instanceof ApiError) || caught.status !== 409 || !caught.data || typeof caught.data !== 'object') return null;
  const data = caught.data as Record<string, unknown>;
  if (data.code !== 'duplicate_remittance_receipt' || typeof data.settlement_id !== 'number' || typeof data.recorded_on !== 'string') return null;
  return { id: data.settlement_id, recordedOn: data.recorded_on, canApplyAfterReview: data.can_apply_reviewed_duplicate === true };
}

function mergeById<T extends { id: number }>(current: T[], next: T[]): T[] {
  return [...new Map([...current, ...next].map((row) => [row.id, row])).values()];
}

type RecordAction = (obligation: PayrollLiabilityCenterObligation) => ReactNode;

interface RecordingProps {
  center: PayrollLiabilityCenter;
  onUpdated: (center: PayrollLiabilityCenter) => void;
  /** View-only people see what was recorded and nothing to record, correct or withdraw. */
  readOnly?: boolean;
  /** `pending` is true while it isn't known whether this client records payments here: still loading, or it couldn't load. */
  children?: (recordAction?: RecordAction, pending?: boolean) => ReactNode;
}

export function RemittanceRecordingPanel(props: RecordingProps) {
  const { activeCompanyId } = useCompany();
  const sameClient = activeCompanyId === null || activeCompanyId === props.center.company_id;
  return <CompanyRemittanceRecordingPanel key={props.center.company_id} {...props} sameClient={sameClient} />;
}

function CompanyRemittanceRecordingPanel({ center, onUpdated, children, sameClient, readOnly = false }: RecordingProps & { sameClient: boolean }) {
  const companyId = center.company_id;
  const flag = center.remittance_recording_enabled;
  const enabled = sameClient && flag !== false;
  const flagKnown = flag === true;
  const [recording, setRecording] = useState<RecordingContext | null>(null);
  const [loadingMore, setLoadingMore] = useState(false);
  // The payday "Already paid this?" is being opened for, while the page of payrolls it is on loads.
  const [openingKey, setOpeningKey] = useState<string | null>(null);
  const [openProblem, setOpenProblem] = useState<{ key: string; text: string } | null>(null);
  const pagination = useRef<AbortController | null>(null);
  const [editor, setEditor] = useState<{ kind: 'payment'; proof?: RecordedProof; obligation?: PayrollLiabilityCenterObligation } | { kind: 'wages' } | { kind: 'withdraw'; proof: RecordedProof } | null>(null);
  const [notice, setNotice] = useState<SaveNotice | null>(null);
  const [saveResult, setSaveResult] = useState<SaveResult | null>(null);
  const noticeRef = useRef<HTMLParagraphElement>(null);
  const focusNotice = useRef(false);
  const [fetchError, setFetchError] = useState('');
  // An older API that leaves the flag out has answered that recording is off.
  const [legacyOff, setLegacyOff] = useState(false);
  const [retrying, setRetrying] = useState(false);
  const [refresh, setRefresh] = useState(0);
  const refreshController = useRef<AbortController | null>(null);
  const mounted = useRef(false);
  const scopeGeneration = useRef(0);
  const recordingGeneration = scopeGeneration.current;
  const clientStillSelected = useRef(sameClient);

  useLayoutEffect(() => {
    clientStillSelected.current = sameClient;
    if (sameClient) return;
    scopeGeneration.current += 1;
    refreshController.current?.abort();
    pagination.current?.abort();
    focusNotice.current = false;
  }, [sameClient]);

  // View-only closes whatever was open, and stops a payday still being opened.
  useLayoutEffect(() => {
    if (!readOnly) return;
    scopeGeneration.current += 1;
    pagination.current?.abort();
    setLoadingMore(false);
    setOpeningKey(null);
    setOpenProblem(null);
    setEditor(null);
  }, [readOnly]);

  useLayoutEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      refreshController.current?.abort();
      pagination.current?.abort();
    };
  }, []);

  useEffect(() => {
    pagination.current?.abort();
    setLoadingMore(false);
    setOpeningKey(null);
    setOpenProblem(null);
    if (!enabled) {
      setRetrying(false);
      setRecording(null);
      if (!sameClient) {
        setEditor(null);
        setNotice(null);
      }
      setFetchError('');
      return;
    }
    const controller = new AbortController();
    void remittanceRecording.get(companyId, controller.signal).then((data) => {
      if (controller.signal.aborted) return;
      setRetrying(false);
      setFetchError('');
      setRecording(data);
    }).catch((caught: unknown) => {
      if (controller.signal.aborted) return;
      setRetrying(false);
      if (caught instanceof ApiError && caught.status === 404) {
        setRecording(null);
        // Older API responses omit the flag during a web-first deploy; keep legacy dark-gate 404 silent until the API sends it.
        if (!flagKnown) {
          setLegacyOff(true);
          setFetchError('');
          return;
        }
      }
      setFetchError(message(caught));
    });
    return () => controller.abort();
  }, [companyId, enabled, flagKnown, center, refresh, sameClient]);

  useEffect(() => {
    if (!saveResult) return;
    if (!sameClient) {
      setSaveResult(null);
      return;
    }
    setSaveResult(null);
    setEditor(null);
    setFetchError('');
    setNotice(saveResult.notice);
    focusNotice.current = Boolean(saveResult.focus);
    if (saveResult.withdrawnId !== undefined) {
      setRecording(current => current && {
        ...current,
        settlements: current.settlements.filter(proof => proof.id !== saveResult.withdrawnId),
      });
    }
    if (saveResult.reloadEvidence) setRefresh(value => value + 1);
    refreshController.current?.abort();
    const controller = new AbortController();
    refreshController.current = controller;
    void remittanceRecording.center(companyId, controller.signal).then(response => {
      if (!controller.signal.aborted) onUpdated(response.payroll_liability_center);
    }).catch(() => {
      if (controller.signal.aborted) return;
      setNotice(current => current === saveResult.notice
        ? { ...current, text: `${current.text} Refresh this page for updated balances.` }
        : current);
    });
  }, [companyId, onUpdated, sameClient, saveResult]);

  useEffect(() => {
    if (editor || !focusNotice.current || !noticeRef.current) return;
    focusNotice.current = false;
    noticeRef.current.focus();
  }, [editor, notice, recording]);

  // The rows stay second in every state, so they keep what was typed in them.
  if (!sameClient) return <>{null}{children?.()}</>;

  const saveNotice = notice && <p ref={noticeRef} tabIndex={-1} role={notice.role}
    className={notice.role === 'alert' ? 'text-sm text-danger-800' : 'text-sm text-neutral-800'}>{notice.text}</p>;
  const retry = () => {
    setRetrying(true);
    setRefresh((value) => value + 1);
  };
  if (!recording) return <>
    {fetchError ? <div role="alert" className="flex flex-col gap-2 border-b border-danger-200 bg-danger-50 p-4 text-sm text-danger-900 sm:flex-row sm:items-center sm:justify-between sm:px-6">
      <span>The payments already recorded couldn’t be loaded, so a payment you already made can’t be recorded right now. {fetchError}</span>
      <Button type="button" size="sm" variant="outline" className="shrink-0" onClick={retry} loading={retrying} loadingLabel="Trying again…">Try again</Button>
    </div> : null}
    {children?.(undefined, (enabled && (flagKnown || !legacyOff)) || Boolean(fetchError))}
    {saveNotice && <div className="p-4">{saveNotice}</div>}
  </>;

  // The next page, added to the ones loaded; null when a newer load replaced it.
  const loadPage = async (loaded: RecordingContext, page: number, signal: AbortSignal): Promise<RecordingContext | null> => {
    const next = await remittanceRecording.get(companyId, signal, page);
    if (signal.aborted) return null;
    setFetchError('');
    if (loaded.withdraw_only !== next.withdraw_only) {
      setRefresh((value) => value + 1);
      return null;
    }
    const merged = {
      withdraw_only: next.withdraw_only,
      next_page: next.next_page,
      periods: mergeById(loaded.periods, next.periods),
      reservations: mergeById(loaded.reservations, next.reservations),
      settlements: mergeById(loaded.settlements, next.settlements),
    };
    setRecording(merged);
    return merged;
  };
  const loadMore = async () => {
    if (!recording.next_page || loadingMore) return;
    const controller = new AbortController();
    pagination.current = controller;
    setLoadingMore(true);
    try {
      await loadPage(recording, recording.next_page, controller.signal);
    } catch (caught) {
      if (!controller.signal.aborted) setFetchError(message(caught));
    } finally {
      if (!controller.signal.aborted) setLoadingMore(false);
    }
  };

  // Opens Record payment for a payday. Payrolls load a page at a time, so an
  // older one may need more pages first.
  const recordFor = async (obligation: PayrollLiabilityCenterObligation) => {
    if (openingKey || loadingMore) return;
    setOpenProblem(null);
    const has = (context: RecordingContext) => context.periods.some(({ id }) => id === obligation.pay_period_id);
    const controller = new AbortController();
    let loaded: RecordingContext | null = recording;
    if (!has(loaded)) {
      pagination.current = controller;
      setLoadingMore(true);
      setOpeningKey(obligation.key);
    }
    try {
      while (loaded && !has(loaded) && loaded.next_page) loaded = await loadPage(loaded, loaded.next_page, controller.signal);
      if (!loaded) return;
      if (has(loaded)) setEditor({ kind: 'payment', obligation });
      else setOpenProblem({ key: obligation.key, text: 'A payment can’t be recorded for this payday yet. Refresh the page and try again.' });
    } catch (caught) {
      if (!controller.signal.aborted) setOpenProblem({ key: obligation.key, text: `This payday’s payment records couldn’t be loaded. ${message(caught)}` });
    } finally {
      if (!controller.signal.aborted) {
        setLoadingMore(false);
        setOpeningKey(null);
      }
    }
  };

  const reportSaveFailure: SaveFailure = (caught, action) => {
    if (!mounted.current || !clientStillSelected.current) return true;
    // The window is still open with everything typed, so it shows the problem itself.
    if (recordingGeneration === scopeGeneration.current) return false;
    const duplicate = duplicateReceipt(caught);
    const refused = caught instanceof ApiError && caught.status >= 400 && caught.status < 500 && caught.status !== 408;
    const status = duplicate
      ? 'A matching receipt already exists. The new payment evidence was not recorded.'
      : refused
        ? `${action} was not recorded.`
        : `We couldn't confirm it was saved. Check Payment and wage evidence in Taxes owed.`;
    setSaveResult({ notice: { role: 'alert', text: status }, reloadEvidence: !recording.withdraw_only });
    return true;
  };

  const saved = (status: string, withdrawnId?: number) => {
    if (!mounted.current || !clientStillSelected.current) return;
    setSaveResult({
      notice: { role: 'status', text: status }, withdrawnId, reloadEvidence: !recording.withdraw_only,
      focus: recordingGeneration === scopeGeneration.current && editor?.kind === 'payment' && Boolean(editor.obligation),
    });
  };

  const hasHistorical = center.payments.some((payment) => payment.paid_at && !payment.voided && !payment.has_remittance_proof);

  const canRecord = (payPeriodId: number) => !readOnly && !recording.withdraw_only && recording.periods.some(({ id }) => id === payPeriodId);
  return (<>
    {null}
    {/* Where only old evidence can be withdrawn, recording is off, so a payment is prepared instead. */}
    {children?.(recording.withdraw_only ? undefined : (obligation) => !readOnly && <>
      {openProblem?.key === obligation.key
        ? <div role="alert" className="mt-2 space-y-2 text-sm text-danger-800">
            <p>{openProblem.text}</p>
            <Button type="button" size="sm" variant="outline" onClick={() => void recordFor(obligation)}>Try again</Button>
          </div>
        : <AlreadyPaidButton busy={openingKey === obligation.key} onClick={() => void recordFor(obligation)} />}
    </>)}
    <section className="space-y-4 border-t border-neutral-200 p-4 sm:p-6" aria-label="Payment and wage evidence">
      {!readOnly && !recording.withdraw_only && <div className="flex flex-wrap items-center gap-2">
        <Button type="button" onClick={() => setEditor({ kind: 'payment' })} disabled={!center.obligations.some(({ pay_period_id }) => canRecord(pay_period_id))}>Record payment</Button>
        <Button type="button" variant="outline" onClick={() => setEditor({ kind: 'wages' })} disabled={!recording.periods.length}>Attest wage delivery</Button>
      </div>}
      {fetchError && <div role="alert" className="flex flex-wrap items-center gap-2 text-sm text-danger-800">
        <span>{fetchError}</span>
        <Button type="button" size="sm" variant="outline" onClick={retry} loading={retrying} loadingLabel="Trying again…">Try again</Button>
      </div>}
      {saveNotice}
      {!recording.withdraw_only && hasHistorical && <p className="text-sm text-neutral-600">Payer not recorded for historical payments without proof.</p>}
      {recording.settlements.length > 0 && (
        <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
          {recording.settlements.map((proof) => (
            <li key={proof.id} className="flex flex-col gap-2 p-3 sm:flex-row sm:items-start sm:justify-between">
              <div className="min-w-0 space-y-1">
                <p className="font-medium text-neutral-950">{proof.authority} · {formatCurrency(Number(proof.amount))}</p>
                <p className="break-words text-sm text-neutral-700">{proof.payer_name} · {formatDate(proof.settled_on)} · {METHODS.find(({ value }) => value === proof.method)?.label} · {proof.reference}</p>
                {proof.payer === 'cornerstone' && proof.method === 'check' && !proof.instrument_check_id && !proof.review_message &&
                  <p className="text-sm text-neutral-600">Cornerstone check written outside Payroll. It isn’t in the check register.</p>}
                {Number(proof.unapplied_amount) > 0 && <p className="text-sm font-medium text-warning-900">{formatCurrency(Number(proof.unapplied_amount))} unapplied. {proof.review_message ?? 'Possible overpayment or credit. Review with the recipient.'}</p>}
                {Number(proof.unapplied_amount) === 0 && proof.review_message && <p className="text-sm text-warning-900">{proof.review_message}</p>}
              </div>
              <div className="flex flex-wrap gap-2">
                {!readOnly && !recording.withdraw_only && <Button type="button" size="sm" variant="outline" onClick={() => setEditor({ kind: 'payment', proof })}>Correct evidence</Button>}
                {!readOnly && proof.can_withdraw && <Button type="button" size="sm" variant="outline" onClick={() => setEditor({ kind: 'withdraw', proof })}>Withdraw proof</Button>}
              </div>
            </li>
          ))}
        </ul>
      )}
      {recording.next_page && <Button type="button" variant="outline" onClick={() => void loadMore()} disabled={loadingMore}>{loadingMore ? 'Loading…' : 'Load more evidence and payrolls'}</Button>}
      {editor?.kind === 'withdraw' && <WithdrawDialog companyId={companyId} proof={editor.proof} onClose={() => setEditor(null)} onSaved={(status) => saved(status, editor.proof.id)} onSaveFailure={reportSaveFailure} />}
      {!recording.withdraw_only && editor?.kind === 'payment' && (
        <RecordPaymentDialog center={center} recording={recording} previous={editor.proof} initialObligation={editor.obligation} onClose={() => setEditor(null)} onSaved={saved} onSaveFailure={reportSaveFailure} />
      )}
      {!recording.withdraw_only && editor?.kind === 'wages' && (
        <WageDeliveryDialog companyId={companyId} periods={recording.periods} onClose={() => setEditor(null)} onSaved={saved} onSaveFailure={reportSaveFailure} />
      )}
    </section>
  </>);
}

function lineKey(periodId: number, category: string) {
  return `${periodId}:${category}`;
}

function normalizePayee(text: string) {
  return text.trim().replace(/\s+/g, ' ').toLowerCase();
}

function cents(text: string | number) {
  return Math.round((Number(text) || 0) * 100);
}

export function RecordPaymentDialog({ center, recording, previous, initialObligation, onClose, onSaved, onSaveFailure }: {
  center: PayrollLiabilityCenter;
  recording: RecordingContext;
  previous?: RecordedProof;
  initialObligation?: PayrollLiabilityCenterObligation;
  onClose: () => void;
  onSaved: (status: string) => void;
  onSaveFailure?: SaveFailure;
}) {
  const visiblePeriods = new Set(recording.periods.map(({ id }) => id).concat(previous?.intended_allocation.map(({ pay_period_id }) => pay_period_id) ?? []));
  const visibleObligations = center.obligations.filter(({ pay_period_id }) => visiblePeriods.has(pay_period_id));
  const first = visibleObligations[0];
  const [authority, setAuthority] = useState(previous?.authority ?? initialObligation?.authority ?? first?.authority ?? '');
  const [payer, setPayer] = useState(previous?.payer ?? 'cornerstone');
  const [method, setMethod] = useState(previous?.method ?? 'ach');
  const [evidenceKind, setEvidenceKind] = useState(previous?.evidence_kind ?? 'reference_only');
  const [amount, setAmount] = useState(previous?.amount ?? '');
  const [lineAmounts, setLineAmounts] = useState<Record<string, string>>(() => {
    if (previous) return Object.fromEntries(previous.intended_allocation.map((line) => [lineKey(line.pay_period_id, line.category), line.amount]));
    return {};
  });
  const [selectedIds, setSelectedIds] = useState<number[]>([]);
  const [instrument, setInstrument] = useState<number | null>(previous?.instrument_check_id ?? null);
  const [replace, setReplace] = useState(false);
  const [busy, setBusy] = useState(false);
  const [dirty, setDirty] = useState(false);
  const [error, setError] = useState('');
  // A payroll this receipt pays is on hold: the refusal says why and links to it.
  const [hold, setHold] = useState<ReturnType<typeof paymentHoldFromError>>();
  const [duplicate, setDuplicate] = useState<DuplicateReceipt | null>(null);
  const pending = useRef(false);
  const requestKey = useRef(crypto.randomUUID());

  const obligations = visibleObligations.filter((obligation) => obligation.authority === authority)
    .sort((a, b) => Number(b.key === initialObligation?.key) - Number(a.key === initialObligation?.key));
  const lines = obligations.flatMap((obligation) =>
    obligation.categories.map(({ category, amount, outstanding_amount, unreserved_amount }) => ({
      obligation, category, open: outstanding_amount ?? amount, unreserved: unreserved_amount ?? amount,
      key: lineKey(obligation.pay_period_id, category),
    })));
  const payee = authority === 'Guam Department of Revenue and Taxation' ? 'Treasurer of Guam' : authority;
  const recipientPayments = recording.reservations.filter((payment) => normalizePayee(payment.payable_to) === normalizePayee(payee));
  const legacyPayments = center.payments.filter((payment) => payment.paid_at && !payment.voided &&
    !payment.has_remittance_proof && normalizePayee(payment.payable_to) === normalizePayee(payee));
  const matchingInstruments = [...recipientPayments, ...legacyPayments].filter((payment) => payment.payment_method === method);
  const electronic = ['ach', 'eftps', 'wire', 'card'].includes(method);
  const canIdentifyInstrument = payer === 'cornerstone' && (electronic || method === 'check');
  const amountFor = (key: string) => lineAmounts[key] ?? (lines.length === 1 ? amount : '');
  const enteredLines = lines.filter(({ key }) => cents(amountFor(key)) > 0);
  const receiptTotal = enteredLines.reduce((total, { key }) => total + cents(amountFor(key)), 0);
  const enteredKeys = new Set(enteredLines.map(({ key }) => key));
  const reservations = recipientPayments.filter((payment) =>
    payment.lines.some((line) => enteredKeys.has(lineKey(line.pay_period_id, line.category))) ||
    (payment.auto_generated_type === 'fit_deposit' && payment.pay_period_id != null &&
      enteredKeys.has(lineKey(payment.pay_period_id, 'guam_income_tax_withheld'))));
  const canReplace = (payment: RecordingContext['reservations'][number]) =>
    payment.payment_method !== 'check' || (!payment.prepared_at && !payment.printed_at && payment.id !== instrument);
  const selected = reservations.filter((payment) => selectedIds.includes(payment.id) && canReplace(payment));
  const available = enteredLines.reduce((total, { key, unreserved }) => {
    const released = reservations.filter((payment) => payment.id === instrument || (replace && selected.includes(payment)))
      .flatMap((payment) => payment.lines)
      .filter((line) => lineKey(line.pay_period_id, line.category) === key)
      .reduce((sum, line) => sum + cents(line.amount), 0);
    return total + Math.min(cents(amountFor(key)), Math.max(0, cents(unreserved) + released));
  }, 0);
  const appliedRevision = !!previous?.payment_ids.length;
  const estimatedUnapplied = duplicate && !duplicate.canApplyAfterReview ? cents(amount)
    : appliedRevision ? cents(previous.unapplied_amount) : Math.max(0, cents(amount) - available);

  async function save(form: HTMLFormElement, confirmation?: DuplicateReceipt) {
    if (pending.current) return;
    setHold(undefined);
    const fields = new FormData(form);
    const text = (key: string) => String(fields.get(key) ?? '').trim();
    const intended_allocation = enteredLines
      .map(({ obligation, category, key }) => ({ pay_period_id: obligation.pay_period_id, category, amount: amountFor(key) }));
    if (!intended_allocation.length) {
      setError('Enter at least one amount from the receipt breakdown.');
      return;
    }

    if (receiptTotal > cents(amount)) {
      setError('The receipt breakdown exceeds the total payment.');
      return;
    }
    pending.current = true;
    setBusy(true);
    setError('');
    try {
      const result = await remittanceRecording.record(center.company_id, {
        authority, payer, payer_name: text('payer_name'), method, amount, settled_on: text('settled_on'),
        reference: text('reference'), evidence_kind: evidenceKind, verification_source: text('verification_source'),
        note: text('note'), intended_allocation, instrument_check_id: appliedRevision ? previous.instrument_check_id :
          canIdentifyInstrument && matchingInstruments.some(({ id }) => id === instrument) ? instrument : null,
        idempotency_key: requestKey.current, supersedes_id: previous?.id, reservation_ids: selected.map(({ id }) => id), replace,
        ...(confirmation && { confirm_duplicate_id: confirmation.id, apply_reviewed_duplicate: confirmation.canApplyAfterReview }),
      });
      const unapplied = Number(result.settlement.unapplied_amount);
      setDirty(false);
      const success = method === 'eftps' ? 'EFTPS payment recorded.' : 'Payment recorded.';
      onSaved(unapplied > 0
        ? `${success} ${formatCurrency(unapplied)} unapplied. ${result.review_message ?? 'Review with the recipient.'}`
        : result.review_message ? `${success} ${result.review_message}` : success);
    } catch (caught) {
      if (onSaveFailure?.(caught, 'Payment evidence')) return;
      const match = duplicateReceipt(caught);
      if (match) {
        setDuplicate(match);
      } else {
        if (caught instanceof ApiError && caught.status >= 400 && caught.status < 500) setDuplicate(null);
        setHold(paymentHoldFromError(caught));
        setError(message(caught));
      }
    } finally {
      pending.current = false;
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(open) => {
      if (!open && !busy && (!dirty || window.confirm(UNSAVED_PAYMENT_MESSAGE))) onClose();
    }} dismissOnEscape={!busy}>
      {(dirty || busy) && <UnsavedPayrollChangesGuard dirty blockSearchChanges={busy} message={busy ? SAVE_IN_PROGRESS_MESSAGE : UNSAVED_PAYMENT_MESSAGE} />}
      <DialogContent className="w-full max-w-2xl">
        <DialogHeader>
          <DialogTitle>{previous ? 'Correct payment evidence' : 'Record payment'}</DialogTitle>
          <DialogDescription>Use the receipt to record a payment you already made. Enter the payer and receipt amounts. Any amount that cannot be applied stays available for review.</DialogDescription>
        </DialogHeader>
        <form className="space-y-4" onChange={() => { setDirty(true); setDuplicate(null); }} onSubmit={(event) => {
          event.preventDefault();
          if (!duplicate) void save(event.currentTarget);
        }}>
          <fieldset className="grid min-w-0 gap-3 sm:grid-cols-2" disabled={busy}>
            <div className="sm:col-span-2">
              <Select label="Recipient" value={authority} disabled={!!previous} onChange={(event) => {
                setAuthority(event.target.value);
                setLineAmounts({});
                setSelectedIds([]);
                setReplace(false);
                setInstrument(null);
              }} options={[...new Set(visibleObligations.map((item) => item.authority).concat(previous?.authority ?? []))].map((value) => ({ value, label: value }))} />
            </div>
            <Select label="Payer" value={payer} options={PAYERS} onChange={(event) => {
              const value = event.target.value;
              setPayer(value);
              if (method === 'check' && value !== 'cornerstone') setMethod('client_paper_check');
              if (method === 'client_paper_check' && value === 'cornerstone') setMethod('check');
            }} />
            <Input key={payer} name="payer_name" label="Payer name" defaultValue={previous?.payer === payer ? previous.payer_name : payer === 'cornerstone' ? 'Cornerstone' : ''} required />
            <Input name="settled_on" label="Payment date" type="date" defaultValue={previous?.settled_on ?? guamBusinessDate()} min="1900-01-01" max={guamBusinessDate()} readOnly={appliedRevision} required />
            <Input label="Total payment" type="number" min="0.01" step="0.01" inputMode="decimal" value={amount} onChange={(event) => setAmount(event.target.value)} required />
            <Select label="Method" value={method} options={METHODS.filter(({ value }) => value !== (payer === 'cornerstone' ? 'client_paper_check' : 'check'))}
              onChange={(event) => {
                setMethod(event.target.value);
                if (evidenceKind === 'electronic_confirmation') setEvidenceKind('reference_only');
              }} />
            <Input name="reference" label={electronic ? 'Confirmation number' : 'Payment reference'} defaultValue={previous?.reference} readOnly={appliedRevision && (electronic || !!previous?.instrument_check_id)} required />
            <Select label="How was the payment date confirmed?" value={evidenceKind} onChange={(event) => setEvidenceKind(event.target.value)}
              options={EVIDENCE.filter(({ value }) => electronic || value !== 'electronic_confirmation')} />
            {evidenceKind === 'independently_verified' && <Input name="verification_source" label="Verification source" helperText="For example, agency statement or bank record" defaultValue={previous?.verification_source ?? ''} required />}
            {!appliedRevision && canIdentifyInstrument && matchingInstruments.length > 0 && (
              <div className="sm:col-span-2">
                <Select label="Payroll instrument on the receipt" value={instrument ?? ''} onChange={(event) => setInstrument(Number(event.target.value) || null)}
                  options={[{ value: '', label: 'None selected' }, ...matchingInstruments.map((payment) => ({
                    value: String(payment.id),
                    label: `${payment.check_number ? `Check #${payment.check_number}` : `Payment #${payment.id}`} · ${formatCurrency(Number(payment.amount))}${'paid_at' in payment ? ' · paid, payer not recorded' : ' · prepared'}`,
                  }))]} />
              </div>
            )}
          </fieldset>
          <fieldset disabled={busy} className="space-y-2">
            <legend className="mb-2 text-sm font-semibold">Receipt breakdown by payroll and category</legend>
            {lines.map(({ key, category, obligation, open }) => (
              <ProofAmount key={key} category={category} obligation={obligation} open={open} value={amountFor(key)}
                onChange={(value) => setLineAmounts((current) => ({ ...current, [key]: value }))} />
            ))}
          </fieldset>
          <div className="flex flex-wrap gap-x-5 gap-y-1 text-sm" aria-live="polite">
            <p>Receipt breakdown total <strong>{formatCurrency(receiptTotal / 100)}</strong></p>
            <p>Estimated unapplied <strong>{formatCurrency(estimatedUnapplied / 100)}</strong></p>
          </div>
          {!appliedRevision && reservations.length > 0 && (
            <fieldset disabled={busy} className="space-y-2 rounded-lg border border-neutral-200 p-3">
              <legend className="px-1 text-sm font-semibold">Prepared payments</legend>
              <p className="text-sm text-neutral-700">Matching proof can settle a prepared payment. If the receipt differs, select the unpaid reservations to replace.</p>
              {reservations.map((payment) => (
                <label className="flex items-center gap-2 py-1 text-sm" key={payment.id}>
                  <input type="checkbox" checked={selected.includes(payment)} disabled={!canReplace(payment)}
                    onChange={(event) => setSelectedIds((current) => event.target.checked ? [...current, payment.id] : current.filter((id) => id !== payment.id))} />
                  {payment.check_number ? `Check #${payment.check_number}` : `Payment #${payment.id}`} · {formatCurrency(Number(payment.amount))}
                  {payment.printed_at ? ' · printed' : payment.prepared_at ? ' · saved for printing' : ''}
                </label>
              ))}
              {selected.length > 0 && (
                <label className="flex items-center gap-2 py-1 text-sm font-medium">
                  <input type="checkbox" checked={replace} onChange={(event) => setReplace(event.target.checked)} />
                  Void the selected reservations if the proof differs
                </label>
              )}
            </fieldset>
          )}
          <label className="block text-sm font-medium">Note (optional)<Textarea name="note" className="mt-1" defaultValue={previous?.note ?? ''} disabled={busy} /></label>
          {duplicate && <div role="alert" className="space-y-1 rounded-lg border border-warning-200 bg-warning-50 p-3 text-sm text-warning-900">
            <p>This looks like a receipt already recorded on {formatDate(duplicate.recordedOn)}. {duplicate.canApplyAfterReview
              ? 'Apply this proof only after verifying that it represents a separate payment.'
              : 'Record it anyway as a separate payment?'}</p>
            {!duplicate.canApplyAfterReview && <p>It will stay unapplied until staff review it.</p>}
          </div>}
          {error && <p role="alert" className="text-sm text-danger-700">{hold
            ? <PaymentHoldNote code={hold.code} companyId={center.company_id} payPeriodId={hold.payPeriodId} recording /> : error}</p>}
          <DialogFooter>
            <Button type="button" variant="outline" onClick={onClose} disabled={busy}>Cancel</Button>
            {duplicate ? <Button type="button" disabled={busy} onClick={(event) => {
              const form = event.currentTarget.form;
              if (form?.reportValidity()) void save(form, duplicate);
            }}>{busy ? 'Saving…' : duplicate.canApplyAfterReview ? 'Apply reviewed payment' : 'Record as separate payment'}</Button>
              : <Button type="submit" disabled={busy}>{busy ? 'Saving…' : 'Save payment evidence'}</Button>}
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function ProofAmount({ category, obligation, open, value, onChange }: {
  category: string;
  open: number;
  obligation: PayrollLiabilityCenterObligation;
  value: string;
  onChange: (value: string) => void;
}) {
  const label = category.replaceAll('_', ' ');
  return (
    <div className="grid items-center gap-2 rounded-lg border border-neutral-200 p-3 sm:grid-cols-[1fr_8rem]">
      <div className="text-sm"><p className="font-medium">{formatDateRange(obligation.period_start, obligation.period_end)}</p><p className="text-neutral-600">{label} · {formatCurrency(Math.max(0, open))} open</p></div>
      <Input aria-label={`Amount for ${label}, payroll ending ${obligation.period_end}`} type="number" min="0" step="0.01"
        inputMode="decimal" placeholder="0.00" value={value} onChange={(event) => onChange(event.target.value)} />
    </div>
  );
}

function WithdrawDialog({ companyId, proof, onClose, onSaved, onSaveFailure }: {
  companyId: number;
  proof: RecordedProof;
  onClose: () => void;
  onSaved: (status: string) => void;
  onSaveFailure: SaveFailure;
}) {
  const pending = useRef(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (pending.current) return;
    const reason = String(new FormData(event.currentTarget).get('reason') ?? '');
    pending.current = true;
    setBusy(true);
    setError('');
    try {
      await remittanceRecording.withdraw(companyId, proof.id, reason);
      onSaved('Payment proof withdrawn.');
    } catch (caught) {
      if (!onSaveFailure(caught, 'Payment proof withdrawal')) setError(message(caught));
    } finally {
      pending.current = false;
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }} dismissOnEscape={!busy}>
      {busy && <UnsavedPayrollChangesGuard dirty blockSearchChanges message={SAVE_IN_PROGRESS_MESSAGE} />}
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>Withdraw payment proof</DialogTitle>
          <DialogDescription>{proof.authority} · {formatCurrency(Number(proof.amount))} · {proof.reference}. The audit history keeps this evidence and the withdrawal reason.</DialogDescription>
        </DialogHeader>
        <form onSubmit={(event) => void submit(event)} className="space-y-4">
          <Select name="reason" label="Why are you withdrawing this proof?" options={WITHDRAWAL_REASONS} placeholder="Choose a reason" defaultValue="" disabled={busy} required />
          {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
          <DialogFooter>
            <Button type="button" variant="outline" onClick={onClose} disabled={busy}>Cancel</Button>
            <Button type="submit" disabled={busy}>{busy ? 'Withdrawing…' : 'Withdraw proof'}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function WageDeliveryDialog({ companyId, periods, onClose, onSaved, onSaveFailure }: {
  companyId: number;
  periods: RecordingContext['periods'];
  onClose: () => void;
  onSaved: (status: string) => void;
  onSaveFailure: SaveFailure;
}) {
  const pending = useRef(false);
  const [periodId, setPeriodId] = useState(periods[0]?.id);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const period = periods.find((item) => item.id === periodId);

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!periodId || pending.current) return;
    pending.current = true;
    const fields = new FormData(event.currentTarget);
    const text = (key: string) => String(fields.get(key) ?? '');
    setBusy(true);
    setError('');
    try {
      await remittanceRecording.attest(companyId, {
        pay_period_id: periodId, delivered_on: text('delivered_on'), basis: text('basis'), note: text('note'),
      });
      onSaved('Wage delivery attestation saved.');
    } catch (caught) {
      if (!onSaveFailure(caught, 'Wage delivery attestation')) setError(message(caught));
    } finally {
      pending.current = false;
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }} dismissOnEscape={!busy}>
      {busy && <UnsavedPayrollChangesGuard dirty blockSearchChanges message={SAVE_IN_PROGRESS_MESSAGE} />}
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>Attest wage delivery</DialogTitle>
          <DialogDescription>Record the date all wages in this payroll were available to employees.</DialogDescription>
        </DialogHeader>
        <form className="space-y-4" onSubmit={(event) => void submit(event)}>
          <fieldset className="space-y-4" disabled={busy}>
            <Select label="Payroll" value={periodId} onChange={(event) => setPeriodId(Number(event.target.value))}
              options={periods.map(({ id, start_date, end_date }) => ({ value: String(id), label: formatDateRange(start_date, end_date) }))} />
            <Input key={periodId} type="date" name="delivered_on" label="Wages available on" max={guamBusinessDate()} defaultValue={period?.delivered_on ?? ''} required />
            <Select label="Evidence" name="basis" options={WAGE_BASES} placeholder="Choose evidence" defaultValue="" required />
            <label className="block text-sm font-medium">Note (optional)<Textarea name="note" className="mt-1" /></label>
          </fieldset>
          {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
          <DialogFooter>
            <Button type="button" variant="outline" onClick={onClose} disabled={busy}>Cancel</Button>
            <Button type="submit" disabled={busy}>{busy ? 'Saving…' : 'Save attestation'}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
