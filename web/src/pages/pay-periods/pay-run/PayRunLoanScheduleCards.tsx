import { useState } from 'react';
import { AlertTriangle, CalendarClock, CheckCircle2, Info } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { ActionFeedback, useFeedbackState } from '@/components/ui/action-feedback';
import { payPeriodsApi } from '@/services/api';
import { formatCurrency } from '@/lib/utils';
import {
  formatLoanFullDate,
  formatLoanMonthDay,
  formatLoanMonthName,
  formatLoanPeriodRange,
  formatLoanWeekdayDate,
  formatYearEndDayReason,
  validateScheduleReason,
  yearFromIsoDate,
} from '@/lib/loan-schedules';
import type {
  LoanScheduleBlocker,
  LoanScheduleDecisionRecord,
  LoanScheduleDecisionType,
  LoanScheduleMissedMonthGroup,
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
  companyId?: number;
  disabled?: boolean;
  onChanged?: () => void | Promise<unknown>;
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
  companyId,
  disabled = false,
  onChanged,
}: PayRunLoanScheduleCardsProps) {
  const schedule = payPeriod.loan_schedule;
  const effectiveCompanyId = companyId ?? payPeriod.company_id;
  const [pendingDecision, setPendingDecision] = useState<PendingDecisionDraft | null>(null);
  const [decisionReason, setDecisionReason] = useState('');
  const [revokingDecisionId, setRevokingDecisionId] = useState<number | null>(null);
  const [revokeReason, setRevokeReason] = useState('');
  const [yearEndPayDate, setYearEndPayDate] = useState<string>(
    schedule?.year_end_draft_prompt?.scheduled_on ?? ''
  );
  const [submitting, setSubmitting] = useState(false);
  const [actionError, setActionError, actionErrorAttempt] = useFeedbackState<string | null>(null);
  const [actionSuccess, setActionSuccess] = useState<string | null>(null);

  if (!schedule?.enabled) return null;

  const isEditable = (payPeriod.status === 'draft' || payPeriod.status === 'calculated')
    && payPeriod.correction_status !== 'voided'
    && !disabled;
  const canManage = Boolean(schedule.can_manage_exceptions) && isEditable;
  const activeDecisions = (schedule.decisions ?? []).filter((entry) => !entry.revoked_at);
  const hasActiveCollect = activeDecisions.some((entry) => entry.decision === 'collect_carried_on_run');
  const blockers = schedule.blockers ?? [];
  const showNeedsReview = schedule.slot_status === 'needs_review';
  const yearEndPrompt = schedule.year_end_draft_prompt;
  const monthName = formatLoanMonthName(schedule.slot_month || payPeriod.pay_date);

  const selectedYearEndDate = yearEndPrompt
    ? (yearEndPayDate === yearEndPrompt.proposed_on ? yearEndPrompt.proposed_on : yearEndPrompt.scheduled_on)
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
      await payPeriodsApi.createLoanScheduleDecision(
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
      await onChanged?.();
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
      await payPeriodsApi.revokeLoanScheduleDecision(payPeriod.id, decision.id, revokeReason.trim(), effectiveCompanyId);
      setRevokingDecisionId(null);
      setRevokeReason('');
      setActionSuccess('Revoked loan schedule decision. Recalculate this payroll to update amounts.');
      await onChanged?.();
    } catch (error) {
      setActionError(error instanceof Error ? error.message : 'Could not revoke loan schedule decision.');
    } finally {
      setSubmitting(false);
    }
  };

  const handleCreateYearEndDraft = async () => {
    if (!yearEndPrompt || !selectedYearEndDate) return;
    setActionError(null);
    setActionSuccess(null);
    setSubmitting(true);
    try {
      await payPeriodsApi.create(
        {
          start_date: yearEndPrompt.period_start,
          end_date: yearEndPrompt.period_end,
          pay_date: selectedYearEndDate,
          run_purpose: 'regular',
        },
        true,
      );
      const rangeText = formatLoanPeriodRange(yearEndPrompt.period_start, yearEndPrompt.period_end);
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
          <Button type="submit" size="sm" disabled={submitting}>
            {submitting ? 'Saving…' : pendingDecision.submitLabel}
          </Button>
          <Button type="button" size="sm" variant="outline" onClick={() => setPendingDecision(null)} disabled={submitting}>
            Cancel
          </Button>
        </div>
      </form>
    );
  };

  const renderMissedMonthGroup = (group: LoanScheduleMissedMonthGroup, blockerIndex: number) => {
    const missedMonthName = formatLoanMonthName(group.month);
    const movedMonthName = group.moved_to_month ? formatLoanMonthName(group.moved_to_month) : 'the next month';
    const formKey = `missed_month:${blockerIndex}:${group.month}`;
    const covers = group.loans.map((item) => ({
      employee_loan_id: item.employee_loan_id,
      month: group.month,
    }));

    return (
      <div key={group.month} className="space-y-2 rounded-xl border border-danger-200 bg-white/80 p-3">
        <p className="text-sm leading-6 text-danger-950">
          {missedMonthName}&apos;s scheduled payday was {formatLoanMonthDay(group.slot_pay_date)}, which was committed before
          the next payroll moved to {movedMonthName}, so {missedMonthName}&apos;s loan installment wasn&apos;t taken for these
          employees:
        </p>
        <ul className="list-disc space-y-1 pl-5 text-sm text-danger-900">
          {group.loans.map((item) => (
            <li key={`${item.employee_loan_id}-${group.month}`}>
              <span className="font-medium">{item.employee_name}</span> ({item.loan_name}{' '}
              {formatCurrency(item.amount)})
            </li>
          ))}
        </ul>
        <p className="text-xs text-danger-800">
          This action applies only to the listed loans above. You can still lower or skip any amount on the worksheet.
        </p>
        {canManage && pendingDecision?.key !== formKey && (
          <Button
            type="button"
            size="sm"
            variant="outline"
            className="border-danger-300 bg-white text-danger-900 hover:bg-danger-100"
            disabled={submitting}
            onClick={() => openDecisionPrompt({
              key: formKey,
              decision: 'take_missed_month',
              title: `Take ${missedMonthName}'s installment on this payroll`,
              submitLabel: `Take ${missedMonthName}'s installment on this payroll`,
              covers,
            })}
          >
            Take {missedMonthName}&apos;s installment on this payroll
          </Button>
        )}
        {renderDecisionForm(formKey)}
      </div>
    );
  };

  const renderBlockerCard = (blocker: LoanScheduleBlocker, index: number) => {
    const key = `${blocker.reason}:${index}`;
    const notScheduledKey = `already_recorded:${index}`;

    if (blocker.reason === 'missed_month' && blocker.missed_months?.length) {
      return (
        <Alert key={key} tone="error">
          <div className="flex items-start gap-3">
            <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
            <div className="min-w-0 flex-1 space-y-3">
              <p className="font-semibold text-danger-950">Missed scheduled loan installment</p>
              {blocker.missed_months.map((group) => renderMissedMonthGroup(group, index))}
            </div>
          </div>
        </Alert>
      );
    }

    const heading = blocker.reason === 'already_recorded'
      ? 'Scheduled loan installment already recorded for this month'
      : blocker.reason === 'later_month_recorded'
        ? 'Later month already recorded'
        : blocker.reason === 'duplicate_period'
          ? 'Duplicate regular payroll for this period'
          : 'Scheduled loan deductions blocked';

    return (
      <Alert key={key} tone="error">
        <div className="flex items-start gap-3">
          <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-danger-700" aria-hidden="true" />
          <div className="min-w-0 flex-1 space-y-2">
            <p className="font-semibold text-danger-950">{heading}</p>
            <p className="text-sm leading-6 text-danger-900">{blocker.message}</p>
            {blocker.reason === 'already_recorded' && blocker.can_override_not_scheduled !== false && canManage && pendingDecision?.key !== notScheduledKey && (
              <div>
                <Button
                  type="button"
                  size="sm"
                  variant="outline"
                  className="border-danger-300 bg-white text-danger-900 hover:bg-danger-100"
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
            {renderDecisionForm(notScheduledKey)}
          </div>
        </div>
      </Alert>
    );
  };

  const hasVisibleContent = Boolean(
    schedule.correction_source_took_scheduled_loans
    || showNeedsReview
    || blockers.length > 0
    || (schedule.can_collect_carried && !hasActiveCollect)
    || activeDecisions.length > 0
  );

  if (!hasVisibleContent) return null;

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

      {schedule.correction_source_took_scheduled_loans && (
        <Alert tone="warning">
          <div className="flex items-start gap-3">
            <Info className="mt-0.5 h-5 w-5 shrink-0 text-warning-800" aria-hidden="true" />
            <p className="text-sm leading-6 text-warning-950">
              The payroll this corrects took scheduled loan deductions. They will carry to{' '}
              {schedule.next_scheduled_payday ? formatLoanMonthDay(schedule.next_scheduled_payday) : 'the next scheduled payday'}{' '}
              unless you collect them on this run.
            </p>
          </div>
        </Alert>
      )}

      {showNeedsReview && (
        <Alert tone="warning">
          <div className="flex items-start gap-3">
            <CalendarClock className="mt-0.5 h-5 w-5 shrink-0 text-warning-800" aria-hidden="true" />
            <div className="min-w-0 flex-1 space-y-3">
              {yearEndPrompt ? (
                <>
                  <p className="font-semibold text-warning-950">Confirm year-end pay date before deducting scheduled loans</p>
                  <p className="text-sm leading-6 text-warning-900">
                    {formatLoanFullDate(yearEndPrompt.scheduled_on)} {formatYearEndDayReason(yearEndPrompt.day_reason)}. Will the{' '}
                    {formatLoanPeriodRange(yearEndPrompt.period_start, yearEndPrompt.period_end)} payroll be paid on
                  </p>
                  <fieldset className="space-y-2" aria-label="Year-end pay date choice">
                    <label className="flex cursor-pointer items-center gap-2 rounded-lg border border-warning-200 bg-white px-3 py-2 text-sm text-neutral-900">
                      <input
                        type="radio"
                        name={`year_end_pay_date_${payPeriod.id}`}
                        value={yearEndPrompt.scheduled_on}
                        checked={selectedYearEndDate === yearEndPrompt.scheduled_on}
                        onChange={() => setYearEndPayDate(yearEndPrompt.scheduled_on)}
                        disabled={!isEditable || submitting}
                      />
                      <span>
                        {formatLoanWeekdayDate(yearEndPrompt.scheduled_on)} ({yearFromIsoDate(yearEndPrompt.scheduled_on)} W-2)
                      </span>
                    </label>
                    <label className="flex cursor-pointer items-center gap-2 rounded-lg border border-warning-200 bg-white px-3 py-2 text-sm text-neutral-900">
                      <input
                        type="radio"
                        name={`year_end_pay_date_${payPeriod.id}`}
                        value={yearEndPrompt.proposed_on}
                        checked={selectedYearEndDate === yearEndPrompt.proposed_on}
                        onChange={() => setYearEndPayDate(yearEndPrompt.proposed_on)}
                        disabled={!isEditable || submitting}
                      />
                      <span>
                        {formatLoanWeekdayDate(yearEndPrompt.proposed_on)} ({yearFromIsoDate(yearEndPrompt.proposed_on)} W-2)
                      </span>
                    </label>
                  </fieldset>
                  {isEditable && (
                    <div>
                      <Button type="button" size="sm" disabled={submitting} onClick={() => void handleCreateYearEndDraft()}>
                        {submitting
                          ? 'Creating draft…'
                          : `Create the ${formatLoanPeriodRange(yearEndPrompt.period_start, yearEndPrompt.period_end)} draft payroll with this pay date`}
                      </Button>
                    </div>
                  )}
                  {canManage && (
                    <div className="border-t border-warning-200 pt-2">
                      <p className="text-xs text-warning-900">
                        Not ready to create it? Answer the loan question instead: is this payroll {monthName}&apos;s scheduled
                        loan payday?
                      </p>
                      <div className="mt-2 flex flex-wrap gap-2">
                        <Button
                          type="button"
                          size="sm"
                          variant="outline"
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
                </>
              ) : (
                <>
                  <p className="font-semibold text-warning-950">Confirm whether scheduled loans should deduct on this payroll</p>
                  {schedule.needs_review_reason && (
                    <p className="text-sm leading-6 text-warning-900">{schedule.needs_review_reason}</p>
                  )}
                  {schedule.uncreated_period_end && (
                    <p className="text-sm leading-6 text-warning-900">
                      Create the payroll for the period ending {formatLoanMonthDay(schedule.uncreated_period_end)} with its pay
                      date, and this question goes away.
                    </p>
                  )}
                  {schedule.month_paydays && schedule.month_paydays.length > 0 && (
                    <ul className="space-y-1 rounded-xl border border-warning-200 bg-white/80 p-2.5 text-xs text-neutral-800">
                      {schedule.month_paydays.map((row, idx) => (
                        <li key={`${row.period_end}-${row.pay_period_id ?? idx}`} className="flex flex-wrap justify-between gap-2">
                          <span>Period ending {formatLoanFullDate(row.period_end)}</span>
                          <span className="font-medium">
                            {row.pay_on ? formatLoanFullDate(row.pay_on) : 'Date pending'} ({row.status.replace(/_/g, ' ')})
                          </span>
                        </li>
                      ))}
                    </ul>
                  )}
                  <p className="text-sm font-medium text-warning-950">
                    Is this payroll {monthName}&apos;s scheduled loan payday (the second payday of {monthName}, or the only one)?
                  </p>
                  {canManage ? (
                    <>
                      <div className="flex flex-wrap gap-2">
                        <Button
                          type="button"
                          size="sm"
                          variant="outline"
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
      )}

      {blockers.map((blocker, index) => renderBlockerCard(blocker, index))}

      {schedule.can_collect_carried && !hasActiveCollect && (
        <div className="rounded-xl border border-neutral-200 bg-white p-4 text-sm">
          <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
            <div>
              <p className="font-semibold text-neutral-950">Carried loan amounts on this run</p>
              <p className="mt-1 text-xs leading-5 text-neutral-600">
                Off-cycle and correction runs do not take scheduled loan deductions by default.
                {Number(schedule.carried_total ?? 0) > 0
                  ? ` ${formatCurrency(Number(schedule.carried_total))} carried across ${schedule.carried_loan_count ?? 1} loan${(schedule.carried_loan_count ?? 1) === 1 ? '' : 's'} can be collected here, and you can still lower or skip any employee on the worksheet.`
                  : ' You can opt in to collect already-carried amounts here, then lower or skip per employee.'}
              </p>
            </div>
            {canManage && pendingDecision?.key !== 'collect_carried' && (
              <Button
                type="button"
                size="sm"
                variant="outline"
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
                    {decision.decided_by_name ? ` · Recorded by ${decision.decided_by_name}` : ''}
                  </p>
                  {decision.ignored && (
                    <p role="status" className="mt-1 text-xs text-amber-800">
                      {decision.ignored_reason || 'This decision no longer applies because the underlying condition cleared.'}
                    </p>
                  )}
                </div>
                {canManage && revokingDecisionId !== decision.id && (
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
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
                      className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-2.5 py-1.5 text-sm text-neutral-900"
                      value={revokeReason}
                      onChange={(event) => setRevokeReason(event.target.value)}
                      placeholder="Explain why this decision is being revoked"
                    />
                  </label>
                  <div className="flex flex-wrap gap-2">
                    <Button type="submit" size="sm" variant="danger" disabled={submitting}>
                      {submitting ? 'Revoking…' : 'Confirm revoke'}
                    </Button>
                    <Button type="button" size="sm" variant="outline" onClick={() => setRevokingDecisionId(null)} disabled={submitting}>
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
