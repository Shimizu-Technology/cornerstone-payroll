import { apiClient, ApiError } from '@/services/api';
import { isPayee } from '@/components/checks/savedPayeeLabels';
import { parseDay } from '@/lib/display-date';
import { formatCurrency, formatDate } from '@/lib/utils';

export interface Payment {
  check_number: string | null;
  payable_to: string;
  amount: number | string;
}

export interface Selection {
  id: number;
  assumed_date: string;
  approve_1099: boolean;
  separate_instrument: boolean;
  separate_reason: string;
  pay_period_id?: number;
}

export interface PreviewRow {
  id: number;
  before: Payment & { check_type: string; created_at: string; printed_at: string | null; company_id?: number };
  original_date: string | null;
  original_year: number | null;
  assumed_date: string;
  tax_year_1099: number | null;
  date_conflict: boolean;
  year_change: boolean;
  exclusion?: string;
  link?: 'new' | 'existing';
  pre_tracking?: boolean;
  end_date?: string;
  pay_period_id?: number;
  collision?: 'supersede_only' | 'separate_instrument_required';
  collisions: { id: number; pay_period_id: number; end_date: string; check_number: string; payee: string; net_pay: string | number }[];
}

interface Preview<T = PreviewRow> {
  id: number;
  cutoff: string;
  rows: T[];
}

export type Draft = Preview;
export type Saved = Preview<PreviewRow & { decision: Omit<Selection, 'id' | 'pay_period_id'> & { tax_year_1099: number | null } }>;
export type Confirmation = 'staff' | 'client';

export interface CatchUp {
  id: number;
  confirmed_by: Confirmation;
  note: string;
  assumed_date: string;
  original_date: string | null;
  created_at: string;
  reversed_at?: string | null;
  reversal_reason?: string | null;
  /** The date the catch-up offered by default: the day the check was created in Guam. */
  default_date?: string | null;
}

/**
 * A caught-up payment's date, in words. Nothing records whether a date was
 * checked: one still equal to the default (the day the check was created) may
 * have been left as it was, so it says so. Any other date was entered by a
 * person. Without the default to compare, it is only the date recorded.
 */
export function paidDateWords(date: string, defaultDate: string | null | undefined): string {
  if (!defaultDate) return 'Date recorded ' + formatDate(date);
  return date === defaultDate
    ? `Paid ${formatDate(date)} (assumed: the day the check was created)`
    : 'Paid ' + formatDate(date);
}

export type Receipt = CatchUp & { non_employee_check_id: number; payment: Payment };

// Who confirmed a catch-up is the choice made when recording it, not the
// staff member who recorded it. Every screen shows this one value.
export function confirmedByLabel(confirmedBy: Confirmation) {
  return confirmedBy === 'client' ? 'Client' : 'Staff';
}

// A link to one payment on Payments & check register.
export function paymentLink(paymentId: number) {
  return '/checks-payments?tab=payments&payment=' + paymentId;
}

/** Catch up past payments with one saved check ready to pick. */
export function catchUpPath(paymentId: number, companyId: number) {
  return `/checks-payments/catch-up?payment=${paymentId}&company=${companyId}`;
}

// The first payroll end date whose Guam income tax a past check can be caught
// up against, as the server has it (CheckCatchUps::FitLinks::START_PPE).
const TAX_TRACKING_START = '2026-06-30';

/**
 * Whether a saved check, made for one payday's tax, can be marked paid by
 * catching it up. The server does this only for Guam income tax.
 */
export function canCatchUpTaxCheck(check: { check_type: string; payable_to: string }, periodEnd: string) {
  return check.check_type === 'tax_deposit' && isPayee(check.payable_to, 'Treasurer of Guam') && periodEnd >= TAX_TRACKING_START;
}

const path = '/admin/check_catch_ups';

export const catchUps = {
  preview: (companyId: number, cutoff: string) =>
    apiClient.post<Draft>(path + '/preview', { cutoff }, { companyId }),
  save: (companyId: number, preview_id: number, selections: Selection[]) =>
    apiClient.post<Saved>(path + '/save_preview', { preview_id, selections }, { companyId }),
  execute: (companyId: number, preview_id: number, confirmed_by: Confirmation, note: string) =>
    apiClient.post<{ records: (CatchUp & { non_employee_check_id: number })[] }>(
      path + '/execute', { preview_id, confirmed_by, note }, { companyId }),
  reverse: (companyId: number, id: number, reason: string) =>
    apiClient.post<CatchUp>(path + '/' + id + '/reverse', { reason }, { companyId }),
  // Every catch-up for the company, newest first, reversed ones included.
  async history(companyId: number, signal: AbortSignal): Promise<Receipt[]> {
    const { check_catch_ups } = await apiClient.get<{ check_catch_ups: Receipt[] }>(path, {}, { companyId, signal });
    return check_catch_ups;
  },
};

export const earliest = '2000-01-01';

export function validDate(date: string, today: string) {
  return Boolean(parseDay(date)) && date >= earliest && date <= today;
}

export function selectable(row: PreviewRow) {
  return !row.exclusion && row.collision !== 'supersede_only';
}

export function initialChoice(row: PreviewRow): Selection {
  return {
    id: row.id, assumed_date: row.assumed_date, approve_1099: false,
    separate_instrument: false, separate_reason: '', pay_period_id: row.pay_period_id,
  };
}

/** A check someone just saved starts picked, on the paid date they entered if it can be used. */
export function savedCheckChoice(row: PreviewRow, today: string): Selection {
  const entered = row.original_date;
  const usable = entered && validDate(entered, today) && !(row.link && row.end_date && entered < row.end_date);
  return { ...initialChoice(row), ...(usable ? { assumed_date: entered } : {}) };
}

// Why a payment can't be caught up, in the words every list here uses.
export const exclusions: Record<string, string> = {
  not_paper: 'This payment is not a paper check.',
  paid: 'Already paid.',
  voided: 'Voided check.',
  superseded: 'Already linked as a payroll duplicate.',
  confirmation: 'A confirmation number is already on file.',
  reconciliation: 'This check has reconciliation history.',
  proof: 'Payment evidence is on file or pending.',
  inconsistent_print_history: 'The print count and print history disagree.',
  current_package: 'In a current print package.',
  non_fit_allocation: 'Only FIT deposits can have a payroll allocation here.',
  pre_tracking_allocation: 'This early FIT check already has a payroll allocation.',
  wrong_recipient: 'The FIT recipient must be Treasurer of Guam.',
  invalid_allocation: 'The existing allocation does not match one eligible FIT payroll.',
  no_unique_fit_balance: 'No single FIT payroll balance matches this check.',
  competing_proof: 'Another payment record for this payroll needs review.',
  payroll_on_hold: 'Its payroll is on hold. Clear the hold, then build a new preview.',
  ambiguous_fit_checks: 'Multiple checks match the same FIT balance.',
};

export function exclusionReason(row: PreviewRow) {
  if (row.exclusion) return exclusions[row.exclusion] ?? row.exclusion.replaceAll('_', ' ');
  return 'Its number and amount match a paycheck. Review it in Payments.';
}

export function missingDecision(row: PreviewRow, choice: Selection, today: string) {
  if (!validDate(choice.assumed_date, today)) return 'Choose a date from 2000 through today in Guam.';
  if (row.link && row.end_date && choice.assumed_date < row.end_date) return 'Use the payroll end date or later.';
  if (row.tax_year_1099 && !choice.approve_1099) return 'Approve the 1099 effect.';
  if (row.collision && (!choice.separate_instrument || !choice.separate_reason.trim())) return 'Confirm a separate check and explain why.';
}

export function total(rows: PreviewRow[]) {
  return formatCurrency(rows.reduce((sum, row) => sum + Math.round(Number(row.before.amount) * 100), 0) / 100);
}

export function failure(error: unknown) {
  if (error instanceof ApiError && error.status === 409) {
    if ((error.data as { code?: string } | undefined)?.code === 'organization_changed') {
      return { action: 'refresh', message: 'The company changed organizations. Refresh and retry with the correct company.' };
    }
    return { action: 'rebuild', message: 'The checks or payroll changed. Build a new preview and review your selection again.' };
  }
  return { action: null, message: error instanceof Error ? error.message : 'Request failed. Please try again.' };
}
