import { useState } from 'react';
import { AlertTriangle, CalendarClock } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { ActionFeedback, useFeedbackState } from '@/components/ui/action-feedback';
import { formatCurrency } from '@/lib/utils';
import { formatLoanFullDate, formatLoanMonthYear, validateScheduleReason } from '@/lib/loan-schedules';
import type { EmployeeLoan, EmployeeLoanScheduleDetail } from '@/types';

interface LoanScheduleDetailPanelProps {
  loan: EmployeeLoan;
  scheduleDetail: EmployeeLoanScheduleDetail | null;
  loanSchedulesEnabled: boolean;
  canManageExceptions: boolean;
  onWaiveCarry: (loanId: number, amount: number, reason: string) => Promise<void>;
}

export function LoanScheduleDetailPanel({
  loan,
  scheduleDetail,
  loanSchedulesEnabled,
  canManageExceptions,
  onWaiveCarry,
}: LoanScheduleDetailPanelProps) {
  const switchOn = scheduleDetail?.switch_on ?? loanSchedulesEnabled;
  const canManage = scheduleDetail?.can_manage ?? canManageExceptions;
  const deductionSchedule = scheduleDetail?.deduction_schedule ?? loan.deduction_schedule ?? 'every_payday';
  const carriedAmount = Number(scheduleDetail?.carried_amount ?? loan.carried_amount ?? 0);
  const isScheduled = deductionSchedule === 'second_payday_of_month';
  const showPanel = (switchOn && isScheduled) || carriedAmount > 0;

  const [waiveOpen, setWaiveOpen] = useState(false);
  const [waiveAmount, setWaiveAmount] = useState('');
  const [waiveReason, setWaiveReason] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [waiveError, setWaiveError, waiveErrorAttempt] = useFeedbackState<string | null>(null);

  if (!showPanel) return null;

  const carriedOrigins = scheduleDetail?.carried_from ?? [];
  const warnings = scheduleDetail?.warnings ?? [];
  const months = scheduleDetail?.months ?? [];
  const nextScheduledPayday = scheduleDetail?.next_scheduled_payday ?? null;

  const openWaive = () => {
    setWaiveAmount(carriedAmount.toFixed(2));
    setWaiveReason('');
    setWaiveError(null);
    setWaiveOpen(true);
  };

  const handleWaiveSubmit = async (event: React.FormEvent) => {
    event.preventDefault();
    setWaiveError(null);
    const parsedAmount = Number(waiveAmount);
    if (!Number.isFinite(parsedAmount) || parsedAmount <= 0) {
      setWaiveError('Enter a waiver amount greater than $0.00.');
      return;
    }
    if (parsedAmount > carriedAmount + 0.0001) {
      setWaiveError(`Waiver amount cannot exceed the carried amount (${formatCurrency(carriedAmount)}).`);
      return;
    }
    const reasonError = validateScheduleReason(waiveReason);
    if (reasonError) {
      setWaiveError(reasonError);
      return;
    }

    setSubmitting(true);
    try {
      await onWaiveCarry(loan.id, Math.round(parsedAmount * 100) / 100, waiveReason.trim());
      setWaiveOpen(false);
      setWaiveReason('');
    } catch (error) {
      setWaiveError(error instanceof Error ? error.message : 'Could not waive the carried amount.');
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <section
      aria-label="Scheduled deductions"
      className="mb-4 space-y-3 rounded-2xl border border-indigo-200 bg-white p-4"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex items-center gap-2">
          <CalendarClock className="h-4 w-4 text-indigo-700" aria-hidden="true" />
          <h4 className="text-sm font-semibold text-neutral-950">Scheduled deductions</h4>
        </div>
        <span className="text-xs font-medium text-neutral-600">
          {isScheduled ? 'Second payday of each month' : 'Every payday'}
        </span>
      </div>

      {warnings.map((warning, idx) => (
        <div
          key={`${warning.code}-${idx}`}
          role={warning.code === 'carried_on_every_payday' ? 'alert' : 'status'}
          className="flex items-start gap-2 rounded-xl border border-amber-200 bg-amber-50 p-3 text-sm text-amber-950"
        >
          <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-amber-700" aria-hidden="true" />
          <p>
            {warning.message}
            {!switchOn && warning.code === 'carried_on_every_payday' && !warning.message.includes('Turn on scheduled loan deductions')
              && ' Turn on scheduled loan deductions to waive or collect it.'}
          </p>
        </div>
      ))}

      <dl className="grid grid-cols-1 gap-3 text-sm sm:grid-cols-2">
        {isScheduled && (
          <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3">
            <dt className="text-xs font-medium text-neutral-500">Next scheduled payday</dt>
            <dd className="mt-1 font-semibold text-neutral-950">
              {nextScheduledPayday ? formatLoanFullDate(nextScheduledPayday) : '—'}
            </dd>
          </div>
        )}
        <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3">
          <dt className="text-xs font-medium text-neutral-500">Carried amount</dt>
          <dd className="mt-1 font-semibold text-neutral-950">{formatCurrency(carriedAmount)}</dd>
          {carriedAmount > 0 && carriedOrigins.length > 0 && (
            <p className="mt-1 text-xs text-neutral-600">
              {carriedOrigins
                .map((origin) => `${formatCurrency(Number(origin.amount))} from ${formatLoanFullDate(origin.pay_date)}`)
                .join(' · ')}
            </p>
          )}
        </div>
      </dl>

      {carriedAmount > 0 && switchOn && canManage && !waiveOpen && (
        <div>
          <Button type="button" size="sm" variant="outline" className="min-h-11" onClick={openWaive}>
            Waive carried amount
          </Button>
        </div>
      )}

      {waiveOpen && (
        <form onSubmit={(event) => void handleWaiveSubmit(event)} className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4">
          <h5 className="text-sm font-semibold text-neutral-950">Waive carried amount</h5>
          <p className="text-xs leading-5 text-neutral-700">
            {loan.tracking_mode === 'balance_tracked'
              ? 'Waiving drops the catch-up amount but does not reduce the loan balance. Later installments will still repay the remaining balance.'
              : 'The waived amount will not be collected on future payrolls.'}
          </p>
          {waiveError && <ActionFeedback retryKey={waiveErrorAttempt} tone="error" message={waiveError} />}
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <label className="space-y-1 text-sm font-medium text-neutral-800">
              Amount to waive
              <Input
                name="waive_amount"
                type="text"
                inputMode="decimal"
                value={waiveAmount}
                onChange={(event) => setWaiveAmount(event.target.value)}
              />
            </label>
            <label className="space-y-1 text-sm font-medium text-neutral-800 sm:col-span-2">
              Reason <span className="text-danger-600">*</span>
              <textarea
                name="waive_reason"
                rows={2}
                maxLength={500}
                placeholder="Explain why this carried amount is being waived (5–500 characters)"
                className="w-full rounded-xl border border-neutral-300 bg-white px-3 py-2 text-sm text-neutral-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-600"
                value={waiveReason}
                onChange={(event) => setWaiveReason(event.target.value)}
              />
            </label>
          </div>
          <div className="flex flex-wrap gap-2">
            <Button type="submit" size="sm" className="min-h-11" disabled={submitting}>
              {submitting ? 'Waiving…' : 'Confirm waiver'}
            </Button>
            <Button type="button" size="sm" variant="outline" className="min-h-11" onClick={() => setWaiveOpen(false)} disabled={submitting}>
              Cancel
            </Button>
          </div>
        </form>
      )}

      {months.length > 0 && (
        <div>
          <h5 className="mb-2 text-xs font-semibold uppercase tracking-wide text-neutral-600">Monthly schedule history</h5>
          <div className="overflow-x-auto">
            <table className="min-w-[28rem] w-full text-sm">
              <thead>
                <tr className="border-b text-left text-neutral-500">
                  <th className="py-1 pr-3">Month</th>
                  <th className="py-1 pr-3 text-right">Scheduled</th>
                  <th className="py-1 pr-3 text-right">Taken</th>
                  <th className="py-1 pr-3 text-right">Short</th>
                  <th className="py-1 text-right">Waived</th>
                </tr>
              </thead>
              <tbody>
                {months.map((entry) => (
                  <tr key={entry.month} className="border-b last:border-0">
                    <td className="py-1.5 pr-3 font-medium text-neutral-900">{formatLoanMonthYear(entry.month)}</td>
                    <td className="py-1.5 pr-3 text-right tabular-nums">{formatCurrency(Number(entry.scheduled))}</td>
                    <td className="py-1.5 pr-3 text-right tabular-nums">{formatCurrency(Number(entry.paid))}</td>
                    <td className="py-1.5 pr-3 text-right tabular-nums">{formatCurrency(Number(entry.open))}</td>
                    <td className="py-1.5 text-right tabular-nums">{formatCurrency(Number(entry.waived))}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}
    </section>
  );
}
