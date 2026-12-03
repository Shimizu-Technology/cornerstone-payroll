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
  return dates.open_payrolls?.find((payroll) => {
    if (payroll.recalculation_required) return true;
    const saved = savedPayrollRate(payroll);
    return saved && (Number(saved.value) !== Number(dates.current_rate) ||
      (saved.unit != null && dates.current_rate_unit != null && saved.unit !== dates.current_rate_unit));
  });
}

export const payrollAcknowledgement = (payroll: PayChangePayroll) => payroll.acknowledgement_key ?? payroll.id;

export function payrollAcknowledged(payroll: PayChangePayroll, value: PayChangeEffectiveDateValue): boolean {
  const key = payrollAcknowledgement(payroll);
  return key === null || value.acknowledgedPayrollIds.includes(key);
}

export function formatPayRate(value: string | number, unit?: string | null): string {
  return [formatCurrency(Number(value)), unit].filter(Boolean).join(' ');
}

export function savedPayrollRate(payroll: PayChangePayroll) {
  if (payroll.saved_rate != null) return { value: payroll.saved_rate, unit: payroll.saved_rate_unit };
  if (!payroll.recalculation_required && payroll.rate != null) return { value: payroll.rate, unit: payroll.rate_unit };
}

export function openPayrollRateText(payroll: PayChangePayroll): string {
  const saved = savedPayrollRate(payroll);
  if (payroll.recalculation_required) {
    const savedText = saved ? `Saved ${formatPayRate(saved.value, saved.unit)} — recalculate` : 'Recalculate this payroll';
    if (payroll.variable_salary) return `${savedText}. Salary is set each pay period`;
    const updated = payroll.rate != null &&
      (!saved || Number(payroll.rate) !== Number(saved.value) || payroll.rate_unit !== saved.unit)
      ? ` for ${formatPayRate(payroll.rate, payroll.rate_unit)}` : '';
    return savedText + updated;
  }
  if (saved) return `This payroll uses ${formatPayRate(saved.value, saved.unit)}`;
  return payroll.variable_salary ? 'Salary is set each pay period' : 'Rate unavailable';
}

export function nextPayrollRateText(change: PayrollRateChange): string {
  if (change.variable_salary) return `Salary is set each pay period starting ${shortPayDate(change.effective_on)}`;
  const isRaise = change.old_rate != null && change.rate_unit === change.old_rate_unit && Number(change.rate) > Number(change.old_rate);
  return `${isRaise ? 'A raise to' : 'A new rate of'} ${formatPayRate(change.rate, change.rate_unit)}${change.label ? ` for ${change.label}` : ''} starts ${shortPayDate(change.effective_on)}`;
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
