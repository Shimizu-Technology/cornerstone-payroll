import type { PayrollItem } from '@/types';

type Row = Pick<PayrollItem, 'payroll_included' | 'earnings_statement_eligible' | 'gross_pay' | 'net_pay' | 'check_number'>;

/** Someone this payroll pays: the same people the Paychecks tab counts. */
export function paidInRun(item: Row): boolean {
  return item.payroll_included !== false
    && (item.earnings_statement_eligible ?? (Number(item.gross_pay || 0) !== 0 || Number(item.net_pay || 0) !== 0 || Boolean(item.check_number)));
}

/** One count of people for the whole page. Rows with no pay yet are said apart, never mixed in. */
export function payRunPeople(items: Row[]): { paid: number; noPay: number } {
  const paid = items.filter(paidInRun).length;
  return { paid, noPay: items.length - paid };
}

/** "23 people paid · 1 with no pay". */
export function payRunPeopleText(items: Row[]): string {
  const { paid, noPay } = payRunPeople(items);
  return `${paid} ${paid === 1 ? 'person' : 'people'} paid${noPay ? ` · ${noPay} with no pay` : ''}`;
}
