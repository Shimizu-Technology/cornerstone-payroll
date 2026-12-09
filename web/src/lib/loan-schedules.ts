import type { LoanCarriedOrigin, NamedLoanOption } from '@/types';

const SHORT_MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'] as const;
const LONG_MONTHS = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
] as const;
const SHORT_WEEKDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'] as const;

function parseIsoDateParts(iso: string | null | undefined): { year: number; month: number; day: number } | null {
  if (!iso) return null;
  const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso.trim());
  if (!match) return null;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  if (!year || month < 1 || month > 12 || day < 1 || day > 31) return null;
  return { year, month, day };
}

/** "Nov 25, 2026" */
export function formatLoanFullDate(iso: string | null | undefined): string {
  const parts = parseIsoDateParts(iso);
  if (!parts) return iso ?? '—';
  return `${SHORT_MONTHS[parts.month - 1]} ${parts.day}, ${parts.year}`;
}

/** "Nov 25" */
export function formatLoanMonthDay(iso: string | null | undefined): string {
  const parts = parseIsoDateParts(iso);
  if (!parts) return iso ?? '—';
  return `${SHORT_MONTHS[parts.month - 1]} ${parts.day}`;
}

/** "November" */
export function formatLoanMonthName(iso: string | null | undefined): string {
  const parts = parseIsoDateParts(iso);
  if (!parts) return iso ?? '';
  return LONG_MONTHS[parts.month - 1];
}

/** "November 2026" */
export function formatLoanMonthYear(iso: string | null | undefined): string {
  const parts = parseIsoDateParts(iso);
  if (!parts) return iso ?? '—';
  return `${LONG_MONTHS[parts.month - 1]} ${parts.year}`;
}

/** "Fri Dec 31, 2027" */
export function formatLoanWeekdayDate(iso: string | null | undefined): string {
  const parts = parseIsoDateParts(iso);
  if (!parts) return iso ?? '—';
  const weekday = new Date(Date.UTC(parts.year, parts.month - 1, parts.day)).getUTCDay();
  return `${SHORT_WEEKDAYS[weekday]} ${SHORT_MONTHS[parts.month - 1]} ${parts.day}, ${parts.year}`;
}

/** "Dec 16–31" (or "Dec 20–Jan 2" across months) */
export function formatLoanPeriodRange(startIso: string, endIso: string): string {
  const start = parseIsoDateParts(startIso);
  const end = parseIsoDateParts(endIso);
  if (!start || !end) return `${startIso}–${endIso}`;
  if (start.year === end.year && start.month === end.month) {
    return `${SHORT_MONTHS[start.month - 1]} ${start.day}–${end.day}`;
  }
  return `${SHORT_MONTHS[start.month - 1]} ${start.day}–${SHORT_MONTHS[end.month - 1]} ${end.day}`;
}

export function yearFromIsoDate(iso: string | null | undefined): number | null {
  return parseIsoDateParts(iso)?.year ?? null;
}

export function formatCarriedOriginShortList(origins: LoanCarriedOrigin[] | undefined): string {
  if (!origins?.length) return '';
  const uniqueDates = Array.from(new Set(origins.map((entry) => entry.pay_date).filter(Boolean))).sort();
  if (!uniqueDates.length) return '';
  if (uniqueDates.length === 1) return formatLoanMonthDay(uniqueDates[0]);
  if (uniqueDates.length === 2) return `${formatLoanMonthDay(uniqueDates[0])} and ${formatLoanMonthDay(uniqueDates[1])}`;
  if (uniqueDates.length === 3) {
    return `${formatLoanMonthDay(uniqueDates[0])}, ${formatLoanMonthDay(uniqueDates[1])} and ${formatLoanMonthDay(uniqueDates[2])}`;
  }
  return `${formatLoanMonthDay(uniqueDates[uniqueDates.length - 1])} and ${uniqueDates.length - 1} earlier`;
}

export function validateScheduleReason(reason: string): string | null {
  const trimmed = reason.trim();
  if (trimmed.length < 5) return 'Enter a reason of at least 5 characters.';
  if (trimmed.length > 500) return 'Keep the reason under 500 characters.';
  return null;
}

export interface NamedLoanDraft { mode: 'default' | 'override'; amount: number | null }

/** The amount a loan takes on this payroll when left on its default. */
export function namedLoanDefaultAmount(option: NamedLoanOption): number {
  return option.deduction_schedule === 'second_payday_of_month'
    ? Number(option.target ?? option.scheduled_amount)
    : option.scheduled_amount;
}

/**
 * After an input-preserving reload, drafts left on the default follow the
 * fresh default amount (a run decision can change a loan's target); staged
 * overrides stay exactly as typed.
 */
export function refreshDefaultNamedLoanDrafts(
  previous: Record<string, Record<string, NamedLoanDraft>>,
  options: NamedLoanOption[],
): Record<string, Record<string, NamedLoanDraft>> {
  let changed = false;
  const next = { ...previous };
  options.forEach((option) => {
    const employeeKey = String(option.employee_id);
    const loanKey = String(option.loan_id);
    const draft = previous[employeeKey]?.[loanKey];
    if (!draft || draft.mode !== 'default') return;
    const defaultAmount = namedLoanDefaultAmount(option);
    if (draft.amount === defaultAmount) return;
    next[employeeKey] = { ...next[employeeKey], [loanKey]: { mode: 'default', amount: defaultAmount } };
    changed = true;
  });
  return changed ? next : previous;
}
