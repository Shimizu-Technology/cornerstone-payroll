import type { Employee } from '@/types';
import { formatDate } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';

export const NOT_PAID_YET = 'Not paid yet';

/** A finished payroll can have a payday that hasn't come yet, so nobody has been paid from it today. */
export function paydayAhead(lastPaidOn?: string | null): boolean {
  return Boolean(lastPaidOn) && lastPaidOn! > guamBusinessDate();
}

/** "Last paid Dec 31, 2026", "Payday Dec 31, 2026" before that day in Guam, or "Not paid yet"; null when the server didn't send a date to go by. */
export function lastPaidText(employee: Pick<Employee, 'last_paid_on'>): string | null {
  if (employee.last_paid_on === undefined) return null;
  return employee.last_paid_on ? `${paydayAhead(employee.last_paid_on) ? 'Payday' : 'Last paid'} ${formatDate(employee.last_paid_on)}` : NOT_PAID_YET;
}
