import type { CheckItem } from '@/types';
import { payRunPath } from '@/lib/routes';

/** The reissue reason a lost, stolen or damaged check starts with. */
export const LOST_CHECK_REASON = 'Lost check — stop payment requested at bank';

/** One name for the action everywhere a check is shown. */
export const LOST_CHECK_LABEL = 'Lost check';

/**
 * What a "Lost check" press can do for one paycheck, from what Payroll has
 * recorded about it. Only `replace` opens the reissue flow; the others say why
 * not and name the next step. None of them is a statement about the bank.
 *
 * Paychecks are printed from a saved print package, so a check in one
 * (prepared), printed, or issued counts as printed here.
 *
 * - replace: prepared, printed or issued (or a replacement was asked for), not voided.
 * - not_printed: a number but no saved print package, so no paper check yet.
 * - cleared: recorded as cleared on the check register.
 * - voided: already voided in Payroll; Reissue makes the new check.
 * - none: no check to act on (no number, or the paycheck was reversed).
 */
export type LostCheckState =
  | { kind: 'replace'; handedOver: boolean }
  | { kind: 'not_printed' }
  | { kind: 'cleared' }
  | { kind: 'voided' }
  | { kind: 'none' };

type LostCheckFields = Pick<CheckItem, 'check_number' | 'check_status' | 'reconciliation_status' | 'voided' | 'payroll_included'>;

export function lostCheckState(item: LostCheckFields): LostCheckState {
  if (item.payroll_included === false || !item.check_number) return { kind: 'none' };
  if (item.voided || item.check_status === 'voided') return { kind: 'voided' };
  if (item.reconciliation_status === 'cleared') return { kind: 'cleared' };
  if (item.check_status === 'delivered' || item.reconciliation_status === 'replacement_required') return { kind: 'replace', handedOver: true };
  if (item.check_status === 'printed' || item.check_status === 'prepared') return { kind: 'replace', handedOver: false };
  return { kind: 'not_printed' };
}

/** A Lost check button shows for every paycheck that has a check to talk about. */
export function offersLostCheck(item: LostCheckFields): boolean {
  const { kind } = lostCheckState(item);
  return kind === 'replace' || kind === 'not_printed' || kind === 'cleared';
}

/**
 * The pay run's Paychecks tab, opened on one check. With `lost`, the
 * Lost check window opens there too (for people who may change checks).
 */
export function paycheckPath(
  companyId: number,
  payRunId: number,
  payrollItemId: number,
  { lost = false, returnTo }: { lost?: boolean; returnTo?: string } = {},
): string {
  const base = payRunPath(companyId, payRunId, 'checks', { returnTo });
  const params = new URLSearchParams({ check: String(payrollItemId) });
  if (lost) params.set('lost', '1');
  return `${base}${base.includes('?') ? '&' : '?'}${params.toString()}`;
}

interface PayHistoryCheck {
  record_type: string;
  pay_period_id: number | null;
  payroll_item_id: number | null;
  check_number: string | null;
  payment_delivery_method?: string | null;
  payment_evidence?: { status: string } | null;
}

/**
 * A paper paycheck on the employee's pay history that Lost check can open on
 * its payday. Imported history was written outside Payroll, so it can't.
 */
export function payHistoryOffersLostCheck(record: PayHistoryCheck): boolean {
  return record.record_type === 'native'
    && Boolean(record.pay_period_id && record.payroll_item_id && record.check_number)
    && record.payment_delivery_method !== 'direct_deposit'
    && record.payment_evidence?.status !== 'voided';
}
