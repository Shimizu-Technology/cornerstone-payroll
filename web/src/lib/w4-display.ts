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

// A 2019 or older W-4's line 3 has Single, Married, and "Married, but withhold
// at higher Single rate". Payroll stores the last as single, so an older form's
// choices read as the form does; Head of Household (not on that form) stays as stored.
export const LEGACY_W4_FILING_LABELS: Partial<Record<FilingStatus, string>> = {
  single: 'Single, or married but withhold at the higher single rate',
  married: 'Married',
};

export function isLegacyW4Form(formYear: number | string | null | undefined): boolean {
  const year = Number(formYear);
  return Number.isFinite(year) && year > 0 && year < 2020;
}

export function formatW4FilingStatus(status: FilingStatus, exempt?: boolean, formYear?: number | null): string {
  if (exempt) return 'Blank (exempt; Single placeholder)';
  if (isLegacyW4Form(formYear) && LEGACY_W4_FILING_LABELS[status]) return LEGACY_W4_FILING_LABELS[status];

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

/** Days before the apply-by date when a W-4 review turns urgent (red). */
export const W4_REVIEW_URGENT_DAYS = 7;

/**
 * The pill on a W-4 waiting for review. The server flags `attention` as soon as the next payroll is the apply-by
 * payroll, which can be two weeks out; that reads as information until the apply-by date is within
 * W4_REVIEW_URGENT_DAYS (a weekly cycle, and the days a biweekly payroll is prepared before it pays) or past.
 * Dates are Guam calendar dates (YYYY-MM-DD).
 */
export function w4ReviewUrgency(row: { attention: boolean; due_on: string; apply_by: { pay_date?: string | null } | null },
  today: string): { label: string; variant: 'danger' | 'info' } | null {
  if (!row.attention) return null;
  const applyBy = row.apply_by?.pay_date || row.due_on;
  const days = Math.round((Date.parse(`${applyBy}T00:00:00Z`) - Date.parse(`${today}T00:00:00Z`)) / 86_400_000);
  if (Number.isNaN(days)) return { label: 'Review due', variant: 'danger' };
  if (days < 0) return { label: 'Review overdue', variant: 'danger' };
  if (days <= W4_REVIEW_URGENT_DAYS) return { label: 'Review due', variant: 'danger' };
  return { label: 'Due with the next payroll', variant: 'info' };
}
