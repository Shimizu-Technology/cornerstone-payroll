import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import {
  formatPayRate,
  payChangeMissedPayrolls,
  payrollAcknowledgement,
  payrollAcknowledged,
  payChangeTouchesLockedPayroll,
  payrollDateRange,
  resolvePayChangeEffectiveOn,
  savedPayrollRate,
  shortPayDate,
  type PayChangeEffectiveDateValue,
  type PayChangeTiming,
} from '@/lib/pay-change';
import { formatCurrency, formatDate } from '@/lib/utils';
import type { PayChangeEffectiveDates, PayChangePayroll } from '@/types';

interface PayChangeEffectiveDateProps {
  dates: PayChangeEffectiveDates;
  canCorrect: boolean;
  value: PayChangeEffectiveDateValue;
  onChange: (value: PayChangeEffectiveDateValue) => void;
  errors?: Record<string, string[]>;
  requireReason?: boolean;
  primaryRateChanged?: boolean;
  changedRates?: { label?: string; from: number; to: number }[];
}

export function PayChangeEffectiveDate({ dates, canCorrect, value, onChange, errors = {}, requireReason = true, primaryRateChanged = true, changedRates = [] }: PayChangeEffectiveDateProps) {
  const update = (patch: Partial<PayChangeEffectiveDateValue>) => onChange({ ...value, ...patch });
  const next = dates.next_payroll;
  const todayMisses = payChangeMissedPayrolls(dates, dates.today);
  const existingRate = (payroll: PayChangePayroll) => {
    const saved = primaryRateChanged ? savedPayrollRate(payroll) : undefined;
    return saved ? formatPayRate(saved.value, saved.unit) : 'its existing rates';
  };
  const missedSummary = (payrolls: PayChangePayroll[]) => payrolls.length === 1
    ? `the ${payrollDateRange(payrolls[0])} payroll will still use ${existingRate(payrolls[0])}`
    : `${payrolls.length} open payrolls will still use their existing rates`;
  const choices: Array<{ timing: PayChangeTiming; label: string }> = [
    { timing: 'today', label: `Today (${shortPayDate(dates.today)})${todayMisses.length ? ` — ${missedSummary(todayMisses)}` : ''}` },
    { timing: 'custom', label: 'Start with a later payroll / pick a date' },
  ];
  if (next || dates.next_payroll === undefined) {
    choices.unshift({ timing: 'next_uncommitted_period', label: next
      ? `Start with the ${payrollDateRange(next)} payroll${next.pay_date ? ` (paid ${shortPayDate(next.pay_date)})` : ''}`
      : `Start on ${shortPayDate(dates.next_uncommitted_period)}` });
  }
  const dateError = errors.compensation_effective_on?.[0];
  const reasonError = errors.compensation_change_reason?.[0];
  const touchesLocked = payChangeTouchesLockedPayroll(value, dates);
  const effectiveOn = resolvePayChangeEffectiveOn(value, dates);
  const missed = value.historicalCorrection ? [] : payChangeMissedPayrolls(dates, effectiveOn);
  const canUsePayroll = missed[0];
  const confirmed = missed.every((payroll) => payrollAcknowledged(payroll, value));

  return (
    <div className="mt-6 rounded-2xl border border-amber-200 bg-amber-50 p-4" data-testid="pay-change-effective-date">
      <fieldset aria-describedby="pay-change-effective-help">
        <legend className="text-sm font-semibold text-amber-950">
          When does this pay change take effect? <span className="text-danger-600">*</span>
        </legend>
        <p id="pay-change-effective-help" className="mt-1 text-xs leading-5 text-amber-800">
          Each payroll uses the rate in effect on its pay period end date. Approved and committed payroll keeps the rate it was paid at.
        </p>
        {changedRates.map(({ label, from, to }) => (
          <p key={label ?? 'base'} className="mt-1 text-sm font-semibold text-amber-950">
            {label && `${label} · `}{formatCurrency(from)} → {formatCurrency(to)}
          </p>
        ))}
        <div className="mt-3 space-y-2">
          {choices.map((choice) => (
            <label key={choice.timing} className="flex min-h-10 items-center gap-3 rounded-xl bg-white px-3 py-2 text-sm text-neutral-900 ring-1 ring-amber-200">
              <input
                type="radio"
                name="compensation_effective_on"
                className="shrink-0"
                value={choice.timing}
                checked={value.timing === choice.timing}
                onChange={() => update({ timing: choice.timing, historicalCorrection: false, acknowledgedPayrollIds: [] })}
                aria-invalid={Boolean(dateError)}
              />
              <span className="min-w-0 break-words">{choice.label}</span>
            </label>
          ))}
        </div>
        {value.timing === 'custom' && (
          <div className="mt-3">
            <label htmlFor="pay-change-custom-date" className="block text-xs font-medium text-amber-950">Pay change effective date</label>
            <Input
              id="pay-change-custom-date"
              name="compensation_effective_on"
              type="date"
              min={canCorrect ? undefined : dates.earliest_allowed ?? undefined}
              className="mt-1 bg-white"
              value={value.customDate}
              onChange={(event) => update({ customDate: event.target.value, historicalCorrection: false, acknowledgedPayrollIds: [] })}
              aria-invalid={Boolean(dateError)}
            />
          </div>
        )}
      </fieldset>

      {effectiveOn && missed.length > 0 && (
        <div className="mt-3 rounded-xl border border-amber-300 bg-white p-3 text-sm text-amber-950">
          <div role="status" className="space-y-1">
            {missed.length === 1
              ? <p>The {payrollDateRange(missed[0])} {missed[0].status === 'open payroll' ? 'open payroll' : `payroll (${missed[0].status})`} will still use {existingRate(missed[0])}.</p>
              : <p>{missedSummary(missed)} ({missed.map(payrollDateRange).join(', ')}).</p>}
            {confirmed ? <p className="font-semibold">Keeping {shortPayDate(effectiveOn)}. Save to apply this date.</p>
              : canUsePayroll && <p className="font-semibold">Start this pay change with that payroll instead?</p>}
          </div>
          {!confirmed && <div className="mt-2 flex flex-wrap gap-2">
            {canUsePayroll && <Button type="button" size="sm" className="min-h-11" onClick={() => update({
              timing: next?.effective_on === canUsePayroll.effective_on ? 'next_uncommitted_period' : 'custom',
              customDate: canUsePayroll.effective_on,
              historicalCorrection: false,
              acknowledgedPayrollIds: [],
            })}>Use {shortPayDate(canUsePayroll.effective_on)}</Button>}
            <Button type="button" size="sm" variant="outline" className="min-h-11" onClick={() => update({
              acknowledgedPayrollIds: missed.map(payrollAcknowledgement).filter((key) => key !== null),
            })}>Keep {shortPayDate(effectiveOn)}</Button>
          </div>}
        </div>
      )}

      {touchesLocked && canCorrect && (
        <label className="mt-3 flex items-start gap-3 rounded-xl bg-white px-3 py-2 text-sm text-neutral-900 ring-1 ring-amber-300">
          <input
            type="checkbox"
            className="mt-1 shrink-0"
            checked={value.historicalCorrection}
            onChange={(event) => update({ historicalCorrection: event.target.checked })}
          />
          <span>
            Record as a historical correction. The correction ends at the next recorded change or by {formatDate(dates.locked_through as string)}.
            Approved and paid amounts stay as saved. An open run ending within the corrected dates uses the corrected
            rate when recalculated. Open runs ending later keep their existing pay setup.
          </span>
        </label>
      )}
      {dateError && <p className="mt-2 text-sm text-danger-600" role="alert">{dateError}</p>}

      {requireReason && <><label htmlFor="pay-change-reason" className="mt-4 block text-sm font-semibold text-amber-950">
        Reason for this pay change <span className="text-danger-600">*</span>
      </label>
      <Input
        id="pay-change-reason"
        name="compensation_change_reason"
        className="mt-1 bg-white"
        value={value.reason}
        onChange={(event) => update({ reason: event.target.value })}
        placeholder="Example: Annual raise approved by the owner"
        aria-invalid={Boolean(reasonError)}
      />
      {reasonError && <p className="mt-1 text-sm text-danger-600">{reasonError}</p>}</>}
    </div>
  );
}
