import type { CheckIssueReviewRow } from '@/services/api';
import { formatCurrency, formatDate } from '@/lib/utils';

/** The server's reason code on a refused check delivery, when it sent one. */
export type CheckDeliveryErrorCode = 'check_changed' | 'issue_year_confirmation_required';

const CODES: readonly CheckDeliveryErrorCode[] = ['check_changed', 'issue_year_confirmation_required'];

export function checkDeliveryErrorCode(error: unknown): CheckDeliveryErrorCode | null {
  const code = (error as { data?: { code?: unknown } } | null)?.data?.code;
  return CODES.find((known) => known === code) ?? null;
}

/** A refusal that means the checks on screen changed (renumbered, reissued or a new amount) and should reload. */
export function isStaleCheckListCode(code: CheckDeliveryErrorCode | null): boolean {
  return code === 'check_changed';
}

/**
 * The confirmation a release in another calendar year than the check date
 * needs (a late-December payday handed out in January), or null.
 */
export function issueYearMismatch(payDate: string | null | undefined, issueDate: string): string | null {
  const checkYear = payDate?.slice(0, 4);
  const issueYear = issueDate.slice(0, 4);
  if (!checkYear || !/^\d{4}$/.test(checkYear) || !/^\d{4}$/.test(issueYear) || checkYear === issueYear) return null;
  return `This check is dated ${checkYear} but was released in ${issueYear}. Confirm the date is right.`;
}

/** Shown above a reloaded review after the server refused what was reviewed. */
export interface ReviewChangedNotice {
  title: string;
  /** One line per check that changed, in plain words. */
  changes: string[];
}

function checkLabel(row: CheckIssueReviewRow): string {
  return `Check #${row.check_number || '—'} (${row.payee || 'payee missing'})`;
}

/**
 * What changed between the checks a person reviewed and the same checks
 * loaded again: one line per check, naming it as it was shown.
 */
export function describeReviewChanges(before: CheckIssueReviewRow[], after: CheckIssueReviewRow[]): string[] {
  const now = new Map(after.map((row) => [row.payroll_item_id, row]));
  const shown = new Set(before.map((row) => row.payroll_item_id));
  const lines = before.flatMap((was) => {
    const row = now.get(was.payroll_item_id);
    if (!row) return [`${checkLabel(was)}: can't be recorded from this list any more.`];
    if (row.fingerprint === was.fingerprint) return [];

    const changed: string[] = [];
    if (row.check_number !== was.check_number) changed.push(`its number is now #${row.check_number || '—'}`);
    if (Number(row.net_pay) !== Number(was.net_pay)) changed.push(`the amount is now ${formatCurrency(Number(row.net_pay))}`);
    if ((row.payee ?? '') !== (was.payee ?? '')) changed.push(`the payee is now ${row.payee || 'missing'}`);
    if ((row.payee_address ?? '') !== (was.payee_address ?? '')) {
      changed.push(row.payee_address ? `the mailing address is now ${row.payee_address}` : 'it has no mailing address now');
    }
    if ((row.check_date ?? '') !== (was.check_date ?? '')) changed.push(`the check date is now ${row.check_date ? formatDate(row.check_date) : 'missing'}`);
    if (changed.length === 0) changed.push('the check itself changed (reissued, or its stub changed)');
    return [`${checkLabel(was)}: ${changed.join('; ')}.`];
  });
  const added = after.filter((row) => !shown.has(row.payroll_item_id)).map((row) => `${checkLabel(row)} is now in this list.`);
  return [...lines, ...added];
}

/** The notice after a refusal: nothing was recorded, and which checks changed and how. */
export function reviewChangedNotice(serverMessage: string, before: CheckIssueReviewRow[] | null, after: CheckIssueReviewRow[] | null): ReviewChangedNotice {
  const changes = before && after ? describeReviewChanges(before, after) : [];
  if (changes.length === 0) return { title: `Nothing was recorded. ${serverMessage}`, changes };
  const subject = changes.length === 1 ? 'A check' : `${changes.length} checks`;
  return { title: `Nothing was recorded. ${subject} changed since you opened this:`, changes };
}
