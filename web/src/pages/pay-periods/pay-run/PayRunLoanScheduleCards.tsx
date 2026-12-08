import { useState } from 'react';
import { AlertTriangle, CalendarClock, CheckCircle2, Info } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { ActionFeedback, useFeedbackState } from '@/components/ui/action-feedback';
import { payPeriodsApi } from '@/services/api';
import { formatCurrency } from '@/lib/utils';
import {
  formatLoanFullDate,
  formatLoanMonthName,
  formatLoanPeriodRange,
  formatLoanWeekdayDate,
  validateScheduleReason,
  yearFromIsoDate,
} from '@/lib/loan-schedules';
import type {
  LoanScheduleDecisionRecord,
  LoanScheduleDecisionType,
  LoanScheduleRunBoard,
  LoanScheduleRunCard,
  PayPeriod,
} from '@/types';

const DECISION_LABELS: Record<LoanScheduleDecisionType, string> = {
  scheduled_payday: 'Counted as scheduled loan payday',
  not_scheduled_payday: 'Takes no scheduled loan installment',
  take_missed_month: 'Taking missed month installment on this payroll',
  collect_carried_on_run: 'Collecting carried loan amounts on this run',
};

interface PayRunLoanScheduleCardsProps {
  payPeriod: PayPeriod;
  loanSchedule: LoanScheduleRunBoard | null;
  companyId?: number;
  disabled?: boolean;
  onChanged?: (updatedBoard?: LoanScheduleRunBoard) => void | Promise<unknown>;
}

interface PendingDecisionDraft {
  key: string;
  decision: LoanScheduleDecisionType;
  title: string;
  submitLabel: string;
  covers?: Array<{ employee_loan_id: number; month: string }>;
}

export function PayRunLoanScheduleCards({
  payPeriod,
  loanSchedule,
  companyId,
  disabled = false,
  onChanged,
}: PayRunLoanScheduleCardsProps) {
  const effectiveCompanyId = companyId ?? payPeriod.company_id;
  const yearEndCard = (loanSchedule?.cards ?? []).find(
    (card): card is Extract<LoanScheduleRunCard, { type: 'needs_review' }> =>
      card.type === 'needs_review' && card.blocking && Boolean(card.year_end),
  );
  const yearEndInfo = yearEndCard?.year_end;

  const [pendingDecision, setPendingDecision] = useState<PendingDecisionDraft | null>(null);
  const [decisionReason, setDecisionReason] = useState('');
  const [revokingDecisionId, setRevokingDecisionId] = useState<number | null>(null);
  const [revokeReason, setRevokeReason] = useState('');
  const [yearEndPayDate, setYearEndPayDate] = useState<string>(yearEndInfo?.scheduled_on ?? '');
  const [submitting, setSubmitting] = useState(false);
  const [actionError, setActionError, actionErrorAttempt] = useFeedbackState<string | null>(null);
  const [actionSuccess, setActionSuccess] = useState<string | null>(null);

  if (!loanSchedule) return null;

  const blockingCards = (loanSchedule.cards ?? []).filter((card) => card.blocking);
  if (!loanSchedule.enabled && blockingCards.length === 0) return null;

  const isEditable = loanSchedule.editable
    && payPeriod.correction_status !== 'voided'
    && !disabled;
  const canManage = Boolean(loanSchedule.can_manage) && isEditable;
  const activeDecisions = (loanSchedule.decisions ?? []).filter((entry) => !entry.revoked_at);
  const collect = loanSchedule.collect;
  const showCollectPrompt = loanSchedule.enabled && Boolean(collect?.available) && !collect?.active_decision_id;
  const monthName = formatLoanMonthName(loanSchedule.month || payPeriod.pay_date);

  const selectedYearEndDate = yearEndInfo
    ? (yearEndPayDate === yearEndInfo.proposed_on ? yearEndInfo.proposed_on : yearEndInfo.scheduled_on)
    : '';

  const openDecisionPrompt = (draft: PendingDecisionDraft) => {
    setActionError(null);
    setActionSuccess(null);
    setRevokingDecisionId(null);
    setPendingDecision(draft);
    setDecisionReason('');
  };

  const submitDecision = async (event: React.FormEvent) => {
    event.preventDefault();
    if (!pendingDecision) return;
    setActionError(null);
    const reasonError = validateScheduleReason(decisionReason);
    if (reasonError) {
      setActionError(reasonError);
      return;
    }

    setSubmitting(true);
    try {
      const res = await payPeriodsApi.createLoanScheduleDecision(
        payPeriod.id,
        {
          decision: pendingDecision.decision,
          reason: decisionReason.trim(),
          ...(pendingDecision.covers?.length ? { covers: pendingDecision.covers } : {}),
        },
        effectiveCompanyId,
      );
      setPendingDecision(null);
      setDecisionReason('');
      setActionSuccess('Saved loan schedule decision. Recalculate this payroll to apply it.');
      await onChanged?.(res.loan_schedule);
    } catch (error) {
      setActionError(error instanceof Error ? error.message : 'Could not save loan schedule decision.');
    } finally {
      setSubmitting(false);
    }
  };

  const submitRevoke = async (event: React.FormEvent, decision: LoanScheduleDecisionRecord) => {
    event.preventDefault();
    setActionError(null);
    const reasonError = validateScheduleReason(revokeReason);
    if (reasonError) {
      setActionError(reasonError);
      return;
    }

    setSubmitting(true);
    try {
      const res = await payPeriodsApi.revokeLoanScheduleDecision(
        payPeriod.id,
        decision.id,
        revokeReason.trim(),
        effectiveCompanyId,
      );
      setRevokingDecisionId(null);
      setRevokeReason('');
      setActionSuccess('Revoked loan schedule decision. Recalculate this payroll to update amounts.');
      await onChanged?.(res.loan_schedule);
    } catch (error) {
      setActionError(error instanceof Error ? error.message : 'Could not revoke loan schedule decision.');
    } finally {
      setSubmitting(false);
    }
  };

  const handleCreateYearEndDraft = async () => {
    if (!yearEndInfo || !selectedYearEndDate) return;
    setActionError(null);
    setActionSuccess(null);
    setSubmitting(true);
    try {
      await payPeriodsApi.create(
        {
          start_date: yearEndInfo.period_start,
          end_date: yearEndInfo.period_end,
          pay_date: selectedYearEndDate,
          run_purpose: 'regular',
        },
        true,
        effectiveCompanyId,
      );
      const rangeText = formatLoanPeriodRange(yearEndInfo.period_start, yearEndInfo.period_end);
      setActionSuccess(`Created the ${rangeText} draft payroll paid on ${formatLoanFullDate(selectedYearEndDate)}.`);
      await onChanged?.();
    } catch (error) {
      setActionError(error instanceof Error ? error.message : 'Could not create the draft payroll.');
    } finally {
      setSubmitting(false);
    }
  };

  const renderDecisionForm = (expectedKey: string) => {
    if (!pendingDecision || pendingDecision.key !== expectedKey) return null;
    return (
      <form
        onSubmit={(event) => void submitDecision(event)}
        className="mt-3 space-y-2 rounded-xl border border-neutral-200 bg-white p-3 text-neutral-900"
      >
        <p className="text-xs font-semibold text-neutral-900">{pendingDecision.title}</p>
        <label className="block text-xs font-medium text-neutral-700">
          Reason (required, 5–500 characters)
          <textarea
            rows={2}
            maxLength={500}
            className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-1.5 text-sm text-neutral-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-600"
            value={decisionReason}
            onChange={(event) => setDecisionReason(event.target.value)}
            placeholder="Record why this payroll decision was made"
          />
        </label>
        <div className="flex flex-wrap gap-2">
          <Button type="submit" size="sm" className="min-h-11 whitespace-normal text-left" disabled={submitting}>
            {submitting ? 'Saving…' : pendingDecision.submitLabel}
          </Button>
          <Button type="button" size="sm" variant="outline" className="min-h-11" onClick={() => setPendingDecision(null)} disabled={submitting}>
            Cancel
          </Button>
        </div>
      </form>
    );
  };

  const renderCard = (card: LoanScheduleRunCard, index: number) => {
    if (!card.blocking) return null;

    if (card.type === 'needs_review') {
      const yearEnd = card.year_end;
      const canAnswer = canManage
        && card.actions.includes('scheduled_payday')
        && card.actions.includes('not_scheduled_payday');

      return (
        <Alert key={`needs_review:${index}`} tone="warning">
          <div className="flex items-start gap-3">
            <CalendarClock className="mt-0.5 h-5 w-5 shrink-0 text-warning-800" aria-hidden="true" />
            <div className="min-w-0 flex-1 space-y-3">
              {yearEnd ? (
                <>
                  <p className="font-semibold text-warning-950">Confirm year-end pay date before deducting scheduled loans</p>
                  <p className="text-sm leading-6 text-warning-900">{yearEnd.question}</p>
                  <fieldset className="space-y-2" aria-label="Year-end pay date choice">
                    <label className="flex min-h-11 cursor-pointer items-center gap-2 rounded-lg border border-warning-200 bg-white px-3 py-2 text-sm text-neutral-900">
                      <input
                        type="radio"
                        name={`year_end_pay_date_${payPeriod.id}`}
                        value={yearEnd.scheduled_on}
                        checked={selectedYearEndDate === yearEnd.scheduled_on}
                        onChange={() => setYearEndPayDate(yearEnd.scheduled_on)}
                        disabled={!isEditable || submitting}
                      />
                      <span>
                        {formatLoanWeekdayDate(yearEnd.scheduled_on)} ({yearFromIsoDate(yearEnd.scheduled_on)} W-2)
                      </span>
                    </label>
                    <label className="flex min-h-11 cursor-pointer items-center gap-2 rounded-lg border border-warning-200 bg-white px-3 py-2 text-sm text-neutral-900">
                      <input
                        type="radio"
                        name={`year_end_pay_date_${payPeriod.id}`}
                        value={yearEnd.proposed_on}
                        checked={selectedYearEndDate === yearEnd.proposed_on}
                        onChange={() => setYearEndPayDate(yearEnd.proposed_on)}
                        disabled={!isEditable || submitting}
                      />
                      <span>
                        {formatLoanWeekdayDate(yearEnd.proposed_on)} ({yearFromIsoDate(yearEnd.proposed_on)} W-2)
                      </span>
                    </label>
                  </fieldset>
                  {isEditable && card.actions.includes('create_draft_payroll') && (
                    <div>
                      <Button type="button" size="sm" className="min-h-11 whitespace-normal text-left" disabled={submitting} onClick={() => void handleCreateYearEndDraft()}>
                        {submitting
                          ? 'Creating draft…'
                          : `Create the ${formatLoanPeriodRange(yearEnd.period_start, yearEnd.period_end)} draft payroll with this pay date`}
                      </Button>
                    </div>
                  )}
                  {canAnswer && (
                    <div className="border-t border-warning-200 pt-2">
                      <p className="text-xs text-warning-900">
                        Not ready to create it? Answer the loan question instead: {card.question}
                      </p>
                      <div className="mt-2 flex flex-wrap gap-2">
                        <Button
                          type="button"
                          size="sm"
                          variant="outline"
                          className="min-h-11"
                          disabled={submitting}
                          onClick={() => openDecisionPrompt({
                            key: 'needs_review:yes',
                            decision: 'scheduled_payday',
                            title: `Yes — take ${monthName}'s scheduled loan deductions on this payroll`,
                            submitLabel: 'Confirm Yes (scheduled payday)',
                          })}
                        >
                          Yes
                        </Button>
                        <Button
                          type="button"
                          size="sm"
                          variant="outline"
                          className="min-h-11"
                          disabled={submitting}
                          onClick={() => openDecisionPrompt({
                            key: 'needs_review:no',
                            decision: 'not_scheduled_payday',
                            title: `No — do not take ${monthName}'s scheduled loan deductions on this payroll`,
                            submitLabel: 'Confirm No (not scheduled payday)',
                          })}
                        >
                          No
                        </Button>
                      </div>
                      {renderDecisionForm('needs_review:yes')}
                      {renderDecisionForm('needs_review:no')}
                    </div>
                  )}
                  {!canManage && isEditable && card.actions.includes('scheduled_payday') && (
                    <p className="text-xs text-warning-800">
                      Ask an administrator or accountant to answer the loan question for this payday before approving payroll.
                    </p>
                  )}
                </>
              ) : (
                <>
                  <p className="font-semibold text-warning-950">Confirm whether scheduled loans should deduct on this payroll</p>
                  {card.message && (
                    <p className="text-sm leading-6 text-warning-900">{card.message}</p>
                  )}
                  {card.create_first && (
                    <p className="text-sm leading-6 text-warning-900">{card.create_first}</p>
                  )}
                  {card.rows.length > 0 && (
                    <ul className="space-y-1 rounded-xl border border-warning-200 bg-white/80 p-2.5 text-xs text-neutral-800">
                      {card.rows.map((row, idx) => (
                        <li key={`${row.period_end}-${row.pay_period_id ?? idx}`} className="flex flex-wrap justify-between gap-2">
                          <span>Period ending {formatLoanFullDate(row.period_end)}</span>
                          <span className="font-medium">
                            {row.pay_on ? formatLoanFullDate(row.pay_on) : 'Date pending'} ({row.status.replace(/_/g, ' ')})
                          </span>
                        </li>
                      ))}
                    </ul>
                  )}
                  <p className="text-sm font-medium text-warning-950">{card.question}</p>
                  {canAnswer ? (
                    <>
                      <div className="flex flex-wrap gap-2">
                        <Button
                          type="button"
                          size="sm"
                          variant="outline"
                          className="min-h-11"
                          disabled={submitting}
                          onClick={() => openDecisionPrompt({
                            key: 'needs_review:yes',
                            decision: 'scheduled_payday',
                            title: `Yes — take ${monthName}'s scheduled loan deductions on this payroll`,
                            submitLabel: 'Confirm Yes (scheduled payday)',
                          })}
                        >
                          Yes
                        </Button>
                        <Button
                          type="button"
                          size="sm"
                          variant="outline"
                          className="min-h-11"
                          disabled={submitting}
                          onClick={() => openDecisionPrompt({
                            key: 'needs_review:no',
                            decision: 'not_scheduled_payday',
                            title: `No — do not take ${monthName}'s scheduled loan deductions on this payroll`,
                            submitLabel: 'Confirm No (not scheduled payday)',
                          })}
                        >
                          No
                        </Button>
                      </div>
                      {renderDecisionForm('needs_review:yes')}
                      {renderDecisionForm('needs_review:no')}
                    </>
                  ) : (
                    <p className="text-xs text-warning-800">
                      Ask an administrator or accountant to confirm this payday before approving payroll.
                    </p>
                  )}
                </>
              )}
            </div>
          </div>
        </Alert>
      );
    }

    if (card.type === 'missed_month') {
      const formKey = `missed_month:${index}:${card.month}`;
      const canTakeMissed = canManage && card.actions.includes('take_missed_month') && card.covers.length > 0;

      return (
        <Alert key={formKey} tone="error">
          <div className="flex items-start gap-3">
            <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
            <div className="min-w-0 flex-1 space-y-3">
              <p className="font-semibold text-danger-950">Missed scheduled loan installment</p>
              <div className="space-y-2 rounded-xl border border-danger-200 bg-white/80 p-3">
                <p className="text-sm leading-6 text-danger-950">{card.message}</p>
                <ul className="list-disc space-y-1 pl-5 text-sm text-danger-900">
                  {card.loans.map((item) => (
                    <li key={`${item.employee_loan_id}-${card.month}`}>
                      <span className="font-medium">{item.employee_name}</span> ({item.loan_name}{' '}
                      {formatCurrency(Number(item.amount))})
                    </li>
                  ))}
                </ul>
                <p className="text-xs text-danger-800">
                  This action applies only to the listed loans above. You can still lower or skip any amount on the worksheet.
                </p>
                {canTakeMissed && pendingDecision?.key !== formKey && (
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    className="min-h-11 whitespace-normal text-left border-danger-300 bg-white text-danger-900 hover:bg-danger-100"
                    disabled={submitting}
                    onClick={() => openDecisionPrompt({
                      key: formKey,
                      decision: 'take_missed_month',
                      title: card.action_label,
                      submitLabel: card.action_label,
                      covers: card.covers,
                    })}
                  >
                    {card.action_label}
                  </Button>
                )}
                {!canManage && isEditable && card.actions.includes('take_missed_month') && (
                  <p className="text-xs text-danger-800">
                    Ask an administrator or accountant to decide whether to take the missed installment before approving payroll.
                  </p>
                )}
                {renderDecisionForm(formKey)}
              </div>
            </div>
          </div>
        </Alert>
      );
    }

    const notScheduledKey = `already_recorded:${index}`;
    const heading = card.type === 'already_recorded'
      ? 'Scheduled loan installment already recorded for this month'
      : card.type === 'later_month_recorded'
        ? 'Later month already recorded'
        : card.type === 'duplicate_period'
          ? 'Duplicate regular payroll for this period'
          : 'Scheduled loan deductions blocked';

    return (
      <Alert key={`${card.type}:${index}`} tone="error">
        <div className="flex items-start gap-3">
          <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
          <div className="min-w-0 flex-1 space-y-2">
            <p className="font-semibold text-danger-950">{heading}</p>
            <p className="text-sm leading-6 text-danger-900">{card.message}</p>
            {card.type === 'already_recorded'
              && card.actions.includes('not_scheduled_payday')
              && canManage
              && pendingDecision?.key !== notScheduledKey && (
                <div>
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    className="min-h-11 whitespace-normal text-left border-danger-300 bg-white text-danger-900 hover:bg-danger-100"
                    disabled={submitting}
                    onClick={() => openDecisionPrompt({
                      key: notScheduledKey,
                      decision: 'not_scheduled_payday',
                      title: 'Confirm this payroll takes no scheduled loan installment',
                      submitLabel: 'Confirm no scheduled installment',
                    })}
                  >
                    This payroll takes no scheduled installment
                  </Button>
                </div>
            )}
            {card.type === 'already_recorded'
              && card.actions.includes('not_scheduled_payday')
              && !canManage
              && isEditable && (
                <p className="text-xs text-danger-800">
                  Ask an administrator or accountant to confirm this payroll takes no scheduled installment before approving payroll.
                </p>
            )}
            {renderDecisionForm(notScheduledKey)}
          </div>
        </div>
      </Alert>
    );
  };

  const needsRecalculation = Boolean(loanSchedule.editable) && (loanSchedule.lines ?? []).some((line) => line.stale);

  const hasVisibleContent = Boolean(
    loanSchedule.correction_notice
    || needsRecalculation
    || blockingCards.length > 0
    || showCollectPrompt
    || activeDecisions.length > 0
  );

  if (!hasVisibleContent) return null;

  const carriedLoans = collect?.carried ?? [];
  const carriedTotal = carriedLoans.reduce((sum, entry) => sum + Number(entry.amount), 0);

  return (
    <section aria-label="Scheduled loan deductions" className="space-y-3">
      {actionError && <ActionFeedback retryKey={actionErrorAttempt} tone="error" message={actionError} />}
      {actionSuccess && (
        <Alert tone="success">
          <div className="flex items-center gap-2 text-sm text-success-900">
            <CheckCircle2 className="h-4 w-4 shrink-0 text-success-700" aria-hidden="true" />
            <span>{actionSuccess}</span>
          </div>
        </Alert>
      )}

      {loanSchedule.correction_notice && (
        <Alert tone="warning">
          <div className="flex items-start gap-3">
            <Info className="mt-0.5 h-5 w-5 shrink-0 text-warning-800" aria-hidden="true" />
            <p className="text-sm leading-6 text-warning-950">{loanSchedule.correction_notice}</p>
          </div>
        </Alert>
      )}

      {needsRecalculation && (
        <Alert tone="warning">
          <div className="flex items-start gap-3">
            <Info className="mt-0.5 h-5 w-5 shrink-0 text-warning-800" aria-hidden="true" />
            <p role="status" className="text-sm leading-6 text-warning-950">
              Scheduled loan amounts changed since this payroll was calculated. Recalculate this payroll before approving.
            </p>
          </div>
        </Alert>
      )}

      {blockingCards.map((card, index) => renderCard(card, index))}

      {showCollectPrompt && (
        <div className="rounded-xl border border-neutral-200 bg-white p-4 text-sm">
          <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
            <div>
              <p className="font-semibold text-neutral-950">Carried loan amounts on this run</p>
              <p className="mt-1 text-xs leading-5 text-neutral-600">
                Off-cycle and correction runs do not take scheduled loan deductions by default.
                {carriedTotal > 0
                  ? ` ${formatCurrency(carriedTotal)} carried across ${carriedLoans.length} loan${carriedLoans.length === 1 ? '' : 's'} can be collected here, and you can still lower or skip any employee on the worksheet.`
                  : ' You can opt in to collect already-carried amounts here, then lower or skip per employee.'}
              </p>
            </div>
            {canManage && pendingDecision?.key !== 'collect_carried' && (
              <Button
                type="button"
                size="sm"
                variant="outline"
                className="min-h-11 whitespace-normal text-left"
                disabled={submitting}
                onClick={() => openDecisionPrompt({
                  key: 'collect_carried',
                  decision: 'collect_carried_on_run',
                  title: 'Collect carried loan amounts on this run',
                  submitLabel: 'Collect carried loan amounts',
                })}
              >
                Collect carried loan amounts on this run
              </Button>
            )}
          </div>
          {renderDecisionForm('collect_carried')}
        </div>
      )}

      {activeDecisions.length > 0 && (
        <div className="space-y-2 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm">
          <p className="text-xs font-semibold uppercase tracking-wide text-neutral-600">Recorded loan schedule decisions</p>
          {activeDecisions.map((decision) => (
            <div key={decision.id} className="rounded-lg border border-neutral-200 bg-white p-3">
              <div className="flex flex-wrap items-start justify-between gap-2">
                <div>
                  <p className="font-medium text-neutral-950">{DECISION_LABELS[decision.decision]}</p>
                  <p className="mt-0.5 text-xs text-neutral-600">
                    Reason: {decision.reason}
                    {decision.decided_by ? ` · Recorded by ${decision.decided_by}` : ''}
                  </p>
                  {decision.applied === false && (
                    <p role="status" className="mt-1 text-xs text-amber-800">
                      This decision no longer applies because the underlying condition cleared.
                    </p>
                  )}
                </div>
                {canManage && revokingDecisionId !== decision.id && (
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    className="min-h-11"
                    disabled={submitting}
                    onClick={() => {
                      setPendingDecision(null);
                      setActionError(null);
                      setRevokingDecisionId(decision.id);
                      setRevokeReason('');
                    }}
                  >
                    Revoke
                  </Button>
                )}
              </div>
              {revokingDecisionId === decision.id && (
                <form onSubmit={(event) => void submitRevoke(event, decision)} className="mt-3 space-y-2 border-t border-neutral-200 pt-2">
                  <label className="block text-xs font-medium text-neutral-700">
                    Reason to revoke (5–500 characters)
                    <textarea
                      rows={2}
                      maxLength={500}
                      className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-1.5 text-sm text-neutral-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-600"
                      value={revokeReason}
                      onChange={(event) => setRevokeReason(event.target.value)}
                      placeholder="Explain why this decision is being revoked"
                    />
                  </label>
                  <div className="flex flex-wrap gap-2">
                    <Button type="submit" size="sm" variant="danger" className="min-h-11" disabled={submitting}>
                      {submitting ? 'Revoking…' : 'Confirm revoke'}
                    </Button>
                    <Button type="button" size="sm" variant="outline" className="min-h-11" onClick={() => setRevokingDecisionId(null)} disabled={submitting}>
                      Cancel
                    </Button>
                  </div>
                </form>
              )}
            </div>
          ))}
          {isEditable && (
            <p className="text-xs text-neutral-600">Any decision change requires recalculating this payroll before approval.</p>
          )}
        </div>
      )}
    </section>
  );
}
