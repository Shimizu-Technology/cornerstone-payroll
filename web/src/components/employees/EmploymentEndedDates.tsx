import type { Employee } from '@/types';
import { formatDate } from '@/lib/utils';

/**
 * A former employee's dates: when employment ended and, when the termination
 * recorded an earlier one, the last day they worked. Never the reason or notes.
 */
export function EmploymentEndedDates({ employee, className = '' }: {
  employee: Pick<Employee, 'status' | 'termination_date' | 'last_worked_on'>;
  className?: string;
}) {
  if (employee.status !== 'terminated' || !employee.termination_date) return null;
  const lastWorked = employee.last_worked_on && employee.last_worked_on !== employee.termination_date ? employee.last_worked_on : null;
  return (
    <p className={`flex flex-wrap gap-x-4 gap-y-1 text-sm text-neutral-700 ${className}`}>
      <span className="whitespace-nowrap">Employment ended <span className="font-semibold text-neutral-950">{formatDate(employee.termination_date)}</span></span>
      {lastWorked && <span className="whitespace-nowrap">Last day worked <span className="font-semibold text-neutral-950">{formatDate(lastWorked)}</span></span>}
    </p>
  );
}
