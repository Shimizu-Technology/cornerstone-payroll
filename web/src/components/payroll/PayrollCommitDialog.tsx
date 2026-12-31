import { formatDate, formatDateRange } from '@/lib/display-date';
import { useEffect, useRef, useState } from 'react';
import { ApiError, payPeriodsApi, type PayrollCommitSnapshot } from '@/services/api';
import { payrollClientCommitReason } from '@/lib/payrollClientCommitReason';
import { Button } from '@/components/ui/button';
import { FicaHistoryReviewNotice } from './FicaHistoryReviewNotice';
import { BusyStatus } from '@/components/ui/busy-status';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { formatCurrency } from '@/lib/utils';
import { payrollTimeRecovery } from '@/lib/payrollTimeHold';
import { TIME_AFTER_APPROVAL, TIME_AFTER_APPROVAL_CODE } from '@/lib/payrollSourceHold';
import type { PayPeriod, PayrollSourceFreshness } from '@/types';

type Props = {
  open: boolean;
  sourceFreshness?: PayrollSourceFreshness | null;
  payPeriod: Pick<PayPeriod, 'id' | 'company_id' | 'status' | 'start_date' | 'end_date' | 'pay_date' | 'compliance_warnings' | 'wage_warnings' | 'annual_fica_review' | 'annual_fica_review_note' | 'correction_status' | 'payroll_review' | 'client_payroll_approval_required' | 'check_number_summary' | 'payroll_items' | 'outstanding_file_requests' | 'client_file_link_error' | 'unverified_employee_changes'>;
  companyName: string;
  processing: boolean;
  onCancel: () => void;
  onConfirm: (payPeriodId: number, snapshot: PayrollCommitSnapshot) => Promise<void>;
};
type Conflict =
  | { kind: 'time'; message: string }
  | { kind: 'counter'; previous: number; current: number }
  | { kind: 'reused_numbers'; counter?: { previous: number; current: number } }
  | { kind: 'requests'; added: number[]; changed: number[]; resolved: string[] }
  | { kind: 'verification_changes'; addedCount: number; updatedCount: number; resolvedCount: number };
const warningStyle = 'rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm leading-6 text-warning-950';
const verificationItemKey = (item: { id: number; updated_at: string }) => `${item.id}:${item.updated_at}`;
const containsPaperChecks = (items: PayPeriod['payroll_items'] = []) =>
  items.some(item => (item.effective_payment_delivery_method ?? item.payment_delivery_method ?? 'paper_check') === 'paper_check');

export function PayrollCommitDialog({ open, payPeriod: initialPeriod, sourceFreshness, companyName, processing, onCancel, onConfirm }: Props) {
  const [loaded, setLoaded] = useState<{ id: number; companyId?: number; period: PayPeriod } | null>(null);
  const [loading, setLoading] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [conflict, setConflict] = useState<Conflict | null>(null);
  const generation = useRef(0);
  const conflictAlert = useRef<HTMLDivElement>(null);
  const payPeriod = loaded?.id === initialPeriod.id && loaded.companyId === initialPeriod.company_id ? loaded.period : initialPeriod;
  const ready = loaded?.id === initialPeriod.id && loaded.companyId === initialPeriod.company_id && !loading;
  useEffect(() => {
    if (ready && conflict) {
      conflictAlert.current?.focus({ preventScroll: true });
      conflictAlert.current?.scrollIntoView?.({ block: 'nearest' });
    }
  }, [ready, conflict]);
  const busy = processing || submitting;
  const requests = payPeriod.outstanding_file_requests ?? [];
  const unverifiedChanges = payPeriod.unverified_employee_changes ?? [];
  const items = payPeriod.payroll_items?.filter(item => item.payroll_included !== false) ?? [];
  const warnings = [
    ...payPeriod.compliance_warnings?.filter(warning => warning !== payPeriod.annual_fica_review_note) ?? [],
    ...payPeriod.wage_warnings?.filter(warning => !warning.review).map(warning => warning.message) ?? [],
  ];
  const totalNet = items.reduce((sum, item) => sum + Number(item.net_pay || 0), 0);

  const [checkedVerificationKeys, setCheckedVerificationKeys] = useState<Set<string>>(() => new Set());
  const toggleVerificationKey = (key: string, checked: boolean) => {
    setCheckedVerificationKeys((previous) => {
      const next = new Set(previous);
      if (checked) next.add(key);
      else next.delete(key);
      return next;
    });
  };

  useEffect(() => {
    const current = ++generation.current;
    setLoaded(null);
    setError(null);
    setConflict(null);
    setCheckedVerificationKeys(new Set());
    setLoading(true);
    setSubmitting(false);
    if (open) {
      payPeriodsApi.get(initialPeriod.id, initialPeriod.company_id).then(({ pay_period }) => {
        if (current === generation.current) setLoaded({ id: initialPeriod.id, companyId: initialPeriod.company_id, period: pay_period });
      }).catch(err => {
        if (current === generation.current) setError(err instanceof Error ? err.message : 'Could not load the commit details. Close this dialog and try again.');
      }).finally(() => { if (current === generation.current) setLoading(false); });
    }
    return () => { generation.current += 1; };
  }, [open, initialPeriod.id, initialPeriod.company_id]);
  // A replaced file keeps the status (File sent) but bumps the version, so the box asks again.
  const requestKey = `${payPeriod.id}:${open}:${requests.map(request => `${request.id}:${request.status}:${request.lock_version ?? ''}`).join(',')}`;
  const [acknowledgedKey, setAcknowledgedKey] = useState<string | null>(null);
  useEffect(() => { setAcknowledgedKey(null); setCheckedVerificationKeys(new Set()); }, [open, payPeriod.id]);
  const acknowledged = acknowledgedKey === requestKey;
  const allUnverifiedAcknowledged = unverifiedChanges.every((item) => checkedVerificationKeys.has(verificationItemKey(item)));
  const clientCommitReason = payPeriod.client_file_link_error || payrollClientCommitReason(payPeriod);
  const hasPaperChecks = containsPaperChecks(items);
  const numbering = payPeriod.check_number_summary;
  // W-F: with the hold rule on, time that came in after approval has its own
  // code and words. With it off the code stays payroll_source_unsealed.
  const timeHold = sourceFreshness?.commit_allowed === false
    ? (sourceFreshness.code === TIME_AFTER_APPROVAL_CODE ? TIME_AFTER_APPROVAL : undefined)
      ?? payrollTimeRecovery(sourceFreshness) ?? 'Commit is on hold. Close this dialog and review the time notice on the Payroll tab.'
    : conflict?.kind === 'time' ? conflict.message : undefined;
  const canConfirm = ready && !timeHold && (!requests.length || acknowledged) && allUnverifiedAcknowledged && !clientCommitReason && !busy && payPeriod.status === 'approved' &&
    payPeriod.correction_status !== 'voided' && (!hasPaperChecks || !!numbering);
  const confirm = async () => {
    if (!canConfirm) return;
    const current = generation.current;
    setSubmitting(true);
    setError(null);
    try {
      await onConfirm(payPeriod.id, {
        acknowledged_outstanding_file_request_ids: requests.map(request => request.id),
        // Every state carries its version; without versions (an older server) only the IDs are checked.
        ...(requests.every(request => typeof request.lock_version === 'number') ? {
          acknowledged_outstanding_file_request_states: requests.map(request => ({ id: request.id, status: request.status, version: request.lock_version as number })),
        } : {}),
        ...(hasPaperChecks && numbering ? { expected_next_check_number: numbering.next_check_number } : {}),
        ...(hasPaperChecks && numbering?.reused_check_numbers ? { expected_reused_check_numbers: numbering.reused_check_numbers } : {}),
        ...(unverifiedChanges.length > 0 ? {
          acknowledged_verification_items: unverifiedChanges.map((item) => ({ id: item.id, updated_at: item.updated_at })),
        } : {}),
      });
    } catch (err) {
      if (current !== generation.current) return;
      const data = err instanceof ApiError ? err.data as {
        code?: string; disposition_allowed?: boolean; details?: { disposition_allowed?: boolean; reused_check_numbers_changed?: boolean };
      } | undefined : undefined;
      const code = data?.code;
      if (err instanceof ApiError && err.status === 409 && code === TIME_AFTER_APPROVAL_CODE) {
        setConflict({ kind: 'time', message: TIME_AFTER_APPROVAL });
        return;
      }
      if (err instanceof ApiError && err.status === 409 &&
          (code === 'payroll_source_changed' || code === 'payroll_time_stale' || code === 'payroll_time_not_authorized')) {
        // Commit can return only the code. The time check refreshes on a 409
        // and determines whether a plan is available for this run.
        const recovery = payrollTimeRecovery({ code, disposition_allowed: data?.disposition_allowed ?? data?.details?.disposition_allowed });
        setConflict({ kind: 'time', message: recovery ?? 'Time changed after approval. Close this dialog and review the time notice on the Payroll tab.' });
        return;
      }
      if (code === 'outstanding_file_requests_changed' || code === 'check_number_changed' || code === 'unverified_changes_changed') {
        setAcknowledgedKey(null);
        setCheckedVerificationKeys(new Set());
        setLoaded(null);
        setConflict(null);
        setLoading(true);
        try {
          const { pay_period } = await payPeriodsApi.get(initialPeriod.id, initialPeriod.company_id);
          if (current === generation.current) {
            setLoaded({ id: initialPeriod.id, companyId: initialPeriod.company_id, period: pay_period });
            const refreshedNumbering = pay_period.status === 'approved' && containsPaperChecks(pay_period.payroll_items)
              ? pay_period.check_number_summary : null;
            if (code === 'check_number_changed' && numbering && refreshedNumbering) {
              const counter = { previous: numbering.next_check_number, current: refreshedNumbering.next_check_number };
              if (data?.details?.reused_check_numbers_changed) {
                setConflict({ kind: 'reused_numbers', counter: counter.previous !== counter.current ? counter : undefined });
              } else {
                setConflict({ kind: 'counter', ...counter });
              }
            } else if (code === 'outstanding_file_requests_changed') {
              const updated = pay_period.outstanding_file_requests ?? [];
              setConflict({ kind: 'requests', added: updated.filter(request => !requests.some(old => old.id === request.id)).map(request => request.id),
                changed: updated.filter(request => requests.some(old => old.id === request.id && (old.status !== request.status || old.lock_version !== request.lock_version))).map(request => request.id),
                resolved: requests.filter(old => !updated.some(request => request.id === old.id)).map(request => request.title) });
            } else if (code === 'unverified_changes_changed') {
              const updated = pay_period.unverified_employee_changes ?? [];
              const oldById = new Map(unverifiedChanges.map((item) => [item.id, item]));
              const updatedById = new Map(updated.map((item) => [item.id, item]));
              const addedCount = updated.filter((item) => !oldById.has(item.id)).length;
              const updatedCount = updated.filter((item) => {
                const prior = oldById.get(item.id);
                return prior && prior.updated_at !== item.updated_at;
              }).length;
              const resolvedCount = unverifiedChanges.filter((item) => !updatedById.has(item.id)).length;
              setConflict({ kind: 'verification_changes', addedCount, updatedCount, resolvedCount });
            } else {
              // Nothing to show beside the numbering (no paper checks or no summary): say why Confirm stopped.
              setError(err instanceof Error ? err.message : 'This payroll changed. Review it and confirm again.');
            }
          }
        } catch {
          if (current === generation.current) setError('Could not reload the commit details. Close this dialog and try again.');
        } finally {
          if (current === generation.current) setLoading(false);
        }
      } else {
        setError(err instanceof Error ? err.message : 'Could not commit payroll. Try again.');
      }
    } finally {
      if (current === generation.current) setSubmitting(false);
    }
  };
  return <Dialog open={open} onOpenChange={value => { if (!value && !busy) onCancel(); }} dismissOnEscape={!busy}>
    <DialogContent className="max-h-[calc(100dvh-2rem)] overflow-y-auto">
      <DialogHeader>
        <DialogTitle>Commit and finalize payroll?</DialogTitle>
        <DialogDescription>This locks the calculated payroll and updates year-to-date totals. Checks and bank payments require separate issuance or settlement confirmation.</DialogDescription>
      </DialogHeader>
      {loading && <p role="status" className="rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-700">Loading current requests and check numbering…</p>}
      {timeHold && <div role="alert" ref={conflictAlert} tabIndex={-1} className={warningStyle}>{timeHold}</div>}
      {error && <p role="alert" className={warningStyle}>{error}</p>}
      {ready && <div className="space-y-4">
        <dl className="grid gap-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm sm:grid-cols-2">
          <div><dt className="text-neutral-600">Company</dt><dd className="font-semibold text-neutral-950">{companyName}</dd></div>
          <div><dt className="text-neutral-600">Pay run</dt><dd className="font-semibold text-neutral-950">#{payPeriod.id}</dd></div>
          <div><dt className="text-neutral-600">Work dates</dt><dd>{formatDateRange(payPeriod.start_date, payPeriod.end_date)}</dd></div>
          <div><dt className="text-neutral-600">Scheduled pay date</dt><dd>{formatDate(payPeriod.pay_date)}</dd></div>
          <div><dt className="text-neutral-600">Payroll items</dt><dd>{items.length}</dd></div>
          <div><dt className="text-neutral-600">Total net pay</dt><dd className="font-semibold">{formatCurrency(totalNet)}</dd></div>
        </dl>
        {hasPaperChecks && numbering && <section aria-label="Check numbering" className="space-y-2 text-sm leading-6 text-neutral-700">
          {conflict?.kind === 'counter' && <div role="alert" ref={conflictAlert} tabIndex={-1} className={warningStyle}>The next check number changed to {conflict.current} (it was {conflict.previous}). Check your stock, then confirm again.</div>}
          {conflict?.kind === 'reused_numbers' && <div role="alert" ref={conflictAlert} tabIndex={-1} className={warningStyle}>
            {conflict.counter && `The next check number changed to ${conflict.counter.current} (it was ${conflict.counter.previous}). `}
            The check numbers this payroll can reuse changed. Review the updated numbers and confirm again.
          </div>}
          {!!numbering.reused_check_numbers?.length && (
            <p>This payroll will reuse {numbering.reused_check_numbers.map(({ check_number }) => `#${check_number}`).join(', ')}.</p>
          )}
          <p>{numbering.reused_check_numbers?.length ? 'Other paper checks will be numbered from' : 'Paper checks will be numbered from'} {numbering.next_check_number} (last used: {numbering.last_used_check_number ?? 'none'})</p>
          {numbering.last_used_check_number !== null && numbering.next_check_number <= numbering.last_used_check_number && <p role="alert" className="font-semibold text-warning-900">The next check number ({numbering.next_check_number}) is at or below the last one used ({numbering.last_used_check_number}). Check the stock before committing.</p>}
          {numbering.can_change && <a className="font-medium text-primary-700 underline" href="/check-settings">Review check settings</a>}
        </section>}
        <FicaHistoryReviewNotice payPeriod={payPeriod} />
        {warnings.length > 0 && <div className={warningStyle}>
          <p className="font-semibold">Review these warnings before committing</p>
          <ul className="mt-2 list-disc space-y-1 pl-5">{warnings.map((warning, index) => <li className="break-words" key={index}>{warning}</li>)}</ul>
        </div>}
        {(!!requests.length || conflict?.kind === 'requests') && <section aria-label="Outstanding client file requests" className="space-y-3 text-sm">
          {conflict?.kind === 'requests' && <div role="alert" ref={conflictAlert} tabIndex={-1} className={warningStyle}>
            <p>{requests.length ? 'A file request was added, changed or resolved. Review the list and tick the box again.' : 'A file request was added or resolved. No requests remain outstanding. Review the updated details, then confirm again.'}</p>
            {!!conflict.resolved.length && <p className="mt-2 break-words">Resolved: {conflict.resolved.join('; ')}</p>}
          </div>}
          <div className={warningStyle}>
            <p className="font-semibold">Outstanding client file requests</p>
            {requests.length ? <>
              <ul className="mt-2 list-disc space-y-2 pl-5">{requests.map(request => <li key={request.id} className="break-words">{request.title} — {request.status_label}{conflict?.kind === 'requests' && conflict.added.includes(request.id) && <span className="font-semibold"> — Added</span>}{conflict?.kind === 'requests' && conflict.changed.includes(request.id) && <span className="font-semibold"> — Changed</span>}</li>)}</ul>
              <label className="mt-3 flex min-h-11 cursor-pointer items-start gap-3 leading-6">
                <input type="checkbox" className="mt-1 h-5 w-5 shrink-0" checked={acknowledged} disabled={busy}
                  onChange={event => setAcknowledgedKey(event.target.checked ? requestKey : null)} />
                <span>I reviewed these outstanding requests and will finalize payroll without the requested files being accepted.</span>
              </label>
            </> : <p className="mt-2">None outstanding.</p>}
          </div>
        </section>}
        {(!!unverifiedChanges.length || conflict?.kind === 'verification_changes') && (() => {
          const renderItemRow = (item: (typeof unverifiedChanges)[number]) => {
            const key = verificationItemKey(item);
            const checked = checkedVerificationKeys.has(key);
            const statusLabel = item.status === 'returned_to_client' ? 'Sent back to client' : 'Pending verification';
            return (
              <li key={key} className="rounded-lg border border-warning-200 bg-white/80 p-3">
                <label className="flex min-h-11 cursor-pointer items-start gap-3 leading-6">
                  <input
                    type="checkbox"
                    className="mt-1 h-5 w-5 shrink-0"
                    checked={checked}
                    disabled={busy}
                    onChange={(event) => toggleVerificationKey(key, event.target.checked)}
                  />
                  <span className="min-w-0 flex-1 break-words">
                    <span className="font-semibold text-neutral-950">{item.employee_name}</span>
                    <span> — {item.summary}</span>
                    <span className="ml-1.5 text-xs font-medium text-warning-800">({statusLabel})</span>
                    {payPeriod.company_id && (
                      <a
                        className="ml-2 text-xs font-medium text-primary-700 underline"
                        href={`/companies/${payPeriod.company_id}/employees/${item.employee_id}`}
                        target="_blank"
                        rel="noreferrer"
                      >
                        Open employee
                      </a>
                    )}
                  </span>
                </label>
              </li>
            );
          };

          const groupedByEmployee = unverifiedChanges.length > 10
            ? Array.from(
              unverifiedChanges.reduce((map, item) => {
                const group = map.get(item.employee_id) ?? { employeeId: item.employee_id, employeeName: item.employee_name, items: [] as typeof unverifiedChanges };
                group.items.push(item);
                map.set(item.employee_id, group);
                return map;
              }, new Map<number, { employeeId: number; employeeName: string; items: typeof unverifiedChanges }>()).values()
            )
            : null;

          return (
            <section aria-label="Unverified employee changes" className="space-y-3 text-sm">
              {conflict?.kind === 'verification_changes' && (
                <div role="alert" ref={conflictAlert} tabIndex={-1} className={warningStyle}>
                  <p>
                    {unverifiedChanges.length
                      ? 'Unverified employee changes were added, edited, or resolved. Review every item and tick each box again.'
                      : 'Unverified employee changes were resolved. No unverified items remain. Review the updated details, then confirm again.'}
                  </p>
                </div>
              )}
              <div className={warningStyle}>
                <p className="font-semibold">
                  Changed since last payroll, not verified ({unverifiedChanges.length})
                </p>
                {unverifiedChanges.length ? (
                  <>
                    <p className="mt-1 text-warning-900">
                      Acknowledge each item to commit now. Acknowledged items stay in the To verify queue until verified by Cornerstone.
                    </p>
                    {groupedByEmployee ? (
                      <div className="mt-3 space-y-2">
                        {groupedByEmployee.map((group) => {
                          const checkedInGroup = group.items.filter((item) => checkedVerificationKeys.has(verificationItemKey(item))).length;
                          return (
                            <details key={group.employeeId} open className="rounded-lg border border-warning-200 bg-warning-50/50 p-2">
                              <summary className="min-h-11 cursor-pointer font-semibold text-neutral-950">
                                {group.employeeName} ({checkedInGroup}/{group.items.length} acknowledged)
                              </summary>
                              <ul className="mt-2 space-y-2">{group.items.map(renderItemRow)}</ul>
                            </details>
                          );
                        })}
                      </div>
                    ) : (
                      <ul className="mt-3 space-y-2">{unverifiedChanges.map(renderItemRow)}</ul>
                    )}
                  </>
                ) : (
                  <p className="mt-2">No unverified changes remaining.</p>
                )}
              </div>
            </section>
          );
        })()}
        {clientCommitReason && <p role="alert" className={`${warningStyle} whitespace-pre-wrap break-words`}>{clientCommitReason}</p>}
        <p className="text-sm leading-6 text-neutral-600">Review this run before confirming. Later payroll changes must use the corrections workflow.</p>
      </div>}
      <BusyStatus className="mt-3" busy={busy}>Committing payroll… This can take a few seconds.</BusyStatus>
      <DialogFooter className="gap-2 sm:gap-0">
        <Button className="max-sm:min-h-[44px]" type="button" variant="outline" disabled={busy} onClick={onCancel}>Keep reviewing</Button>
        <Button className="max-sm:min-h-[44px]" type="button" loading={busy} loadingLabel="Committing…" disabled={!canConfirm} onClick={() => void confirm()}>Confirm commit</Button>
      </DialogFooter>
    </DialogContent>
  </Dialog>;
}
