import type { CheckRegisterRow, NonEmployeeCheck, PaymentListStatus, PayrollLiabilityObligationStatus } from '@/types';

/**
 * The one status vocabulary on Payments & check register. Every state the app stores
 * maps to one of these words; nothing is dropped. Payments and the check
 * register share it; Taxes owed keeps its own obligation words below.
 */
export type PaymentStatusWord = PaymentListStatus | 'issued';

type Tone = 'default' | 'success' | 'warning' | 'danger' | 'info';

export const PAYMENT_STATUS: Record<PaymentStatusWord, { label: string; tone: Tone; meaning: string }> = {
  draft: { label: 'Draft', tone: 'default', meaning: 'A draft that has not been saved for printing, printed or paid. A paper check with no number can’t be printed until it gets one.' },
  prepared: { label: 'Saved for printing', tone: 'info', meaning: 'In a current file, ready to print.' },
  printed: { label: 'Printed', tone: 'warning', meaning: 'Printed, not yet marked paid.' },
  paid: { label: 'Paid', tone: 'success', meaning: 'Marked paid. Used for every payment that isn’t a paycheck.' },
  issued: { label: 'Issued', tone: 'success', meaning: 'A paycheck handed over or delivered (Check register).' },
  cleared: { label: 'Cleared', tone: 'success', meaning: 'The bank shows the check cleared.' },
  replacement_needed: { label: 'Replacement needed', tone: 'danger', meaning: 'Lost, stale or damaged. Replace it from its pay run, or void it and create a new payment.' },
  superseded: { label: 'Duplicate of a paycheck', tone: 'info', meaning: 'Linked to the paycheck it repeated. Kept in the history; not counted.' },
  voided: { label: 'Voided', tone: 'default', meaning: 'Cancelled. Its number stays used and it isn’t counted.' },
};

export const OUTSIDE_APP = {
  label: 'Issued outside the app',
  meaning: 'Recorded as paid through Catch up past payments; it was never printed here.',
};

export const NOT_RECONCILABLE = 'No check number to match to the bank';

/** Filters offered on the Payments tab, in this order. */
export const PAYMENT_STATUS_FILTERS: PaymentListStatus[] = [
  'draft', 'prepared', 'printed', 'paid', 'cleared', 'replacement_needed', 'superseded', 'voided',
];

export const OBLIGATION_STATUS: Record<PayrollLiabilityObligationStatus, { label: string; tone: Tone; meaning: string }> = {
  unpaid: { label: 'Not started', tone: 'default', meaning: 'Nothing prepared or paid yet.' },
  partially_prepared: { label: 'Partly prepared', tone: 'info', meaning: 'A payment covers part of it.' },
  prepared: { label: 'Prepared', tone: 'info', meaning: 'A payment covers all of it, not yet paid.' },
  partially_paid: { label: 'Partly paid', tone: 'warning', meaning: 'Some of it is paid.' },
  paid: { label: 'Paid', tone: 'success', meaning: 'All of it is paid.' },
  overdue: { label: 'Late', tone: 'danger', meaning: 'Past the due date staff entered and not fully paid.' },
  credit: { label: 'Credit', tone: 'warning', meaning: 'More was paid than owed. Review it.' },
};

/**
 * A payment's status word. The server works it out (list_status); an older
 * payload without it falls back to the stored state, worded the same way.
 */
export function paymentStatusWord(check: NonEmployeeCheck): PaymentListStatus {
  if (check.list_status) return check.list_status;
  if (check.supersession) return 'superseded';
  if (check.voided) return 'voided';
  if (check.paid_at) return 'paid';
  if (check.printed_at) return 'printed';
  if (check.check_status === 'prepared') return 'prepared';
  return 'draft';
}

/** A check register row in the same words: paychecks are Issued, every other payment Paid. */
export function registerStatusWord(row: CheckRegisterRow): PaymentStatusWord {
  switch (row.status) {
    case 'voided': return 'voided';
    case 'cleared': return 'cleared';
    case 'replacement_required': return 'replacement_needed';
    case 'not_reconcilable': return 'paid';
    case 'issued': return row.source_type === 'payroll_item' ? 'issued' : 'paid';
    default: return row.issue_state === 'printed' ? 'printed' : row.status === 'prepared' ? 'prepared' : 'draft';
  }
}

export function paymentLinkPath(paymentId: number) {
  return `/checks-payments?tab=payments&payment=${paymentId}`;
}
