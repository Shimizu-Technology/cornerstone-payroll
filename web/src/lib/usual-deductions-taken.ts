import type { PayrollHistoryRecord } from '@/services/api';

type Run = Pick<PayrollHistoryRecord, 'id' | 'record_type' | 'start_date' | 'end_date' | 'pay_date' | 'status' | 'correction_status' | 'parallel_run' | 'test_workspace_role' | 'includes_recurring_items'>;

/**
 * The other payday that takes the usual deductions (loans, retirement) for the
 * same pay period as a new run: the same payday, the same dates, or a period
 * the new payday falls in. A finished payday counts before one still being
 * worked on, then the latest.
 */
export function usualDeductionsTaken<T extends Run>(runs: readonly T[], run: { start_date: string; end_date: string; pay_date: string; id?: number }): T | null {
  if (!run.pay_date) return null;
  const start = run.start_date || run.pay_date;
  const end = run.end_date || run.pay_date;
  const same = (other: T): boolean => other.pay_date === run.pay_date
    || (other.start_date <= end && start <= other.end_date)
    || (other.start_date <= run.pay_date && run.pay_date <= other.end_date);
  return runs
    .filter(other => other.record_type === 'native' && other.id !== run.id && other.includes_recurring_items
      && other.correction_status !== 'voided' && !other.parallel_run && !other.test_workspace_role && same(other))
    .sort((a, b) => Number(finished(b)) - Number(finished(a)) || b.pay_date.localeCompare(a.pay_date))[0] ?? null;
}

export function finished(run: Pick<Run, 'status'>): boolean {
  return run.status === 'committed' || run.status === 'locked';
}
