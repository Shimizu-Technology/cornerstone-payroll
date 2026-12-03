import { formatDate } from '@/lib/display-date';
import { filingStatusLabels } from '@/lib/utils';
import type { W4TimingRun } from '@/services/w4-paper-entry';
import type { FilingStatus } from '@/types';

const purposes: Record<string, string> = {
  regular: 'Regular payroll',
  off_cycle_tips: 'Off-cycle tips',
  bonus: 'Bonus',
  commission: 'Commission',
  correction: 'Correction',
  final: 'Final paycheck',
  adjustment: 'Adjustment',
};

const statuses: Record<string, string> = {
  draft: 'Draft',
  calculated: 'Calculated',
  approved: 'Approved',
  committed: 'Committed',
  predicted: 'Scheduled',
};

export function formatW4RunSummary(run: W4TimingRun): string {
  const range = run.start_date && run.end_date
    ? `${formatDate(run.start_date)} to ${formatDate(run.end_date)}`
    : `Pay date ${formatDate(run.pay_date)}`;
  return `${range} · ${purposes[run.run_purpose] || 'Payroll'} · ${statuses[run.status] || 'Status unavailable'}`;
}

export function formatW4FilingStatus(status: FilingStatus, exempt?: boolean): string {
  if (exempt) return 'Blank (exempt; Single placeholder)';

  const label = filingStatusLabels[status] || status;
  return label.charAt(0) + label.slice(1).toLowerCase();
}

const LOCKED_BY_AGENCY = 'Locked by tax agency';

// The server flags lock-in on the default payroll; once a reviewer picks
// another payroll, the badge follows that payroll's lock-in grid instead.
export function w4ReviewFlags(flags: string[], locked?: boolean): string[] {
  if (locked === undefined) return flags;
  const others = flags.filter((flag) => flag !== LOCKED_BY_AGENCY);
  return locked ? [LOCKED_BY_AGENCY, ...others] : others;
}
