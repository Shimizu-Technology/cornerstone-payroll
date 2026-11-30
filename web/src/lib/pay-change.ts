import { formatCurrency, formatDate } from '@/lib/utils';
import type { PayChangeEffectiveDates, PayChangePayroll, PayrollRateChange } from '@/types';

// The explicit effective-date choice a pay change needs (M3-4).
export type PayChangeTiming = 'next_uncommitted_period' | 'today' | 'custom';

export interface PayChangeEffectiveDateValue {
  timing: PayChangeTiming | null;
  customDate: string;
  reason: string;
  historicalCorrection: boolean;
  acknowledgedPayrollIds: (number | string)[];
}

export const emptyPayChangeEffectiveDate = (): PayChangeEffectiveDateValue => ({
  timing: null,
  customDate: '',
  reason: '',
  historicalCorrection: false,
  acknowledgedPayrollIds: [],
});

export const shortPayDate = (date: string) =>
  formatDate(date, { year: undefined, month: 'short', day: 'numeric' });

export function payrollDateRange(payroll: Pick<PayChangePayroll, 'start_date' | 'end_date'>): string {
  const { start_date, end_date } = payroll;
  const start = shortPayDate(start_date);
  if (start_date === end_date) return start;
  const end = start_date.slice(0, 7) === end_date.slice(0, 7) ? Number(end_date.slice(8)) : shortPayDate(end_date);
  return `${start}–${end}`;
}

export function payChangeMissedPayrolls(dates: PayChangeEffectiveDates, effectiveOn: string | null) {
  if (!effectiveOn) return [];
  return [...(dates.open_payrolls ?? []), ...(dates.open_payroll_warnings ?? [])].filter(
    (payroll) => payroll.effective_on <= payroll.end_date && payroll.end_date < effectiveOn
  );
}

export function differingOpenPayroll(dates?: PayChangeEffectiveDates) {
  if (dates?.current_rate == null) return;
  return dates.open_payrolls?.find((payroll) =>
    payroll.recalculation_required || (payroll.rate != null && Number(payroll.saved_rate ?? payroll.rate) !== Number(dates.current_rate))
  );
}

export function payRateUnit({ employment_type, contractor_pay_type, salary_type }: {
  employment_type: string; contractor_pay_type?: string | null; salary_type?: string | null;
}): string {
  if (employment_type === 'hourly' || (employment_type === 'contractor' && contractor_pay_type === 'hourly')) return 'per hour';
  return salary_type === 'annual' && employment_type !== 'contractor' ? 'annual salary' : 'per pay period';
}

export const payrollAcknowledgement = (payroll: PayChangePayroll) => payroll.acknowledgement_key ?? payroll.id;

export function payrollAcknowledged(payroll: PayChangePayroll, value: PayChangeEffectiveDateValue): boolean {
  const key = payrollAcknowledgement(payroll);
  return key === null || value.acknowledgedPayrollIds.includes(key);
}

export function openPayrollRateText(payroll: PayChangePayroll, unit: string): string {
  const rate = (value: string | number | null | undefined) => `${formatCurrency(Number(value))} ${unit}`;
  const saved = rate(payroll.saved_rate ?? payroll.rate);
  if (payroll.recalculation_required) {
    const updated = payroll.rate != null && Number(payroll.rate) !== Number(payroll.saved_rate);
    return `Saved ${saved} — recalculate${updated ? ` for ${rate(payroll.rate)}` : ''}`;
  }
  return `This payroll uses ${saved}`;
}

export function nextPayrollRateText(change: PayrollRateChange, unit?: string): string {
  const description = Number(change.rate) > Number(change.old_rate) ? 'A raise to' : 'A new rate of';
  return `${description} ${formatCurrency(Number(change.rate))}${unit ? ` ${unit}` : ''}${change.label ? ` for ${change.label}` : ''} starts ${shortPayDate(change.effective_on)}`;
}

export function resolvePayChangeEffectiveOn(value: PayChangeEffectiveDateValue, dates: PayChangeEffectiveDates): string | null {
  if (value.timing === 'next_uncommitted_period') {
    return dates.next_payroll?.effective_on ?? (dates.next_payroll === undefined ? dates.next_uncommitted_period : null);
  }
  if (value.timing === 'today') return dates.today;
  if (value.timing === 'custom') return value.customDate || null;
  return null;
}

// Dates are ISO calendar dates, so string order is date order.
export function payChangeTouchesLockedPayroll(value: PayChangeEffectiveDateValue, dates: PayChangeEffectiveDates): boolean {
  const effectiveOn = resolvePayChangeEffectiveOn(value, dates);
  return Boolean(effectiveOn && dates.locked_through && effectiveOn <= dates.locked_through);
}

export function payChangeEffectiveDateErrors(
  value: PayChangeEffectiveDateValue,
  dates: PayChangeEffectiveDates,
  { basisChanged, canCorrect, requireReason = true }: { basisChanged: boolean; canCorrect: boolean; requireReason?: boolean },
): Record<string, string[]> {
  const errors: Record<string, string[]> = {};
  const effectiveOn = resolvePayChangeEffectiveOn(value, dates);
  if (!value.timing) {
    errors.compensation_effective_on = ['Choose when this pay change takes effect.'];
  } else if (!effectiveOn) {
    errors.compensation_effective_on = ['Enter the date this pay change takes effect.'];
  } else if (basisChanged && effectiveOn > dates.today) {
    errors.compensation_effective_on = ['Pay type changes take effect immediately. Choose today or an earlier date.'];
  } else if (payChangeTouchesLockedPayroll(value, dates) && (!canCorrect || !value.historicalCorrection)) {
    errors.compensation_effective_on = [
      `Payroll through ${formatDate(dates.locked_through as string)} is approved or committed. Choose a later date${canCorrect ? ' or record a historical correction' : ''}.`,
    ];
  } else if (!value.historicalCorrection && payChangeMissedPayrolls(dates, effectiveOn).some((payroll) =>
    !payrollAcknowledged(payroll, value)
  )) {
    errors.compensation_effective_on = ['Choose whether the open payroll should use this pay change.'];
  }
  if (requireReason && !value.reason.trim()) errors.compensation_change_reason = ['Explain why the pay is changing.'];
  return errors;
}
