import type { Employee } from '@/types';
import { formatDate } from '@/lib/display-date';

export const NOT_PAID_YET = 'Not paid yet';

/** "Last paid Dec 31, 2026" or "Not paid yet"; null when the server didn't send a date to go by. */
export function lastPaidText(employee: Pick<Employee, 'last_paid_on'>): string | null {
  if (employee.last_paid_on === undefined) return null;
  return employee.last_paid_on ? `Last paid ${formatDate(employee.last_paid_on)}` : NOT_PAID_YET;
}
