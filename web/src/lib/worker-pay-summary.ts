import { formatCurrency } from '@/lib/utils';
import type { Employee } from '@/types';

export interface WorkerPayInput {
  employment_type?: string | null;
  /** hourly, annual, per_period, variable (salary) or flat_fee (contractor). */
  pay_type?: string | null;
  pay_rate?: string | number | null;
}

/** The pay unit the Workers roster sends, from an Employee record. */
export function employeePayInput(employee: Pick<Employee, 'employment_type' | 'salary_type' | 'contractor_pay_type' | 'pay_rate'>): WorkerPayInput {
  const payType = employee.employment_type === 'hourly'
    ? 'hourly'
    : employee.employment_type === 'salary'
      ? employee.salary_type || 'annual'
      : employee.contractor_pay_type || 'flat_fee';
  return { employment_type: employee.employment_type, pay_type: payType, pay_rate: employee.pay_rate };
}

export function payTypeLabel(input: WorkerPayInput): string {
  if (input.employment_type === 'hourly') return 'Hourly';
  if (input.employment_type === 'salary') return 'Salary';
  if (input.employment_type === 'contractor') return 'Contractor';
  return 'Not recorded';
}

/** "$18.50 / hour", "$52,000 / year", "Set each pay period", or "Not recorded" when the server sent nothing. */
export function payRateText(input: WorkerPayInput): string {
  if (input.pay_type === 'variable') return 'Set each pay period';
  const amount = input.pay_rate === null || input.pay_rate === undefined || input.pay_rate === '' ? NaN : Number(input.pay_rate);
  if (!Number.isFinite(amount)) return 'Not recorded';
  const unit = input.pay_type === 'hourly' ? ' / hour'
    : input.pay_type === 'per_period' ? ' / period'
      : input.pay_type === 'flat_fee' ? ' flat fee'
        : ' / year';
  return `${formatCurrency(amount)}${unit}`;
}

/** One line for a roster cell or hub row, e.g. "Hourly · $18.50 / hour". */
export function paySummaryLine(input: WorkerPayInput): string {
  const label = payTypeLabel(input);
  const rate = payRateText(input);
  return rate === 'Not recorded' ? label : `${label} · ${rate}`;
}
