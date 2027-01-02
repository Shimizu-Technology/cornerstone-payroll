import { isPayee } from './savedPayeeLabels';
import { formatDate } from '@/lib/display-date';
import type { NonEmployeeCheckType, PayrollLiabilityCenter, PayrollLiabilityCenterObligation } from '@/types';

const DRT = 'Guam Department of Revenue and Taxation';
const TREASURY = 'United States Treasury';

const cents = (value: number) => Math.round(value * 100);
const money = (value: number) => value.toLocaleString('en-US', { style: 'currency', currency: 'USD' });

/** Who a typed tax payment goes to, when Payroll keeps what is owed to them. */
function taxOffice(type: NonEmployeeCheckType | '', payableTo: string): string | null {
  if (type !== 'tax_deposit') return null;
  if (isPayee(payableTo, 'Treasurer of Guam') || isPayee(payableTo, DRT)) return DRT;
  return isPayee(payableTo, TREASURY) ? TREASURY : null;
}

const owedOn = (item: PayrollLiabilityCenterObligation) => Math.max(item.unreserved_amount, 0);
const oldestFirst = (a: PayrollLiabilityCenterObligation, b: PayrollLiabilityCenterObligation) => a.pay_date.localeCompare(b.pay_date);

export interface TaxPaymentOwed {
  /** Started from Taxes owed, so paying it settles these paydays. */
  linked: boolean;
  office: string;
  /** Oldest first. */
  paydays: PayrollLiabilityCenterObligation[];
  owed: number;
}

/** What is owed for the payment being written, or null when Payroll doesn't keep it. */
export function taxPaymentOwed(center: PayrollLiabilityCenter | null, companyId: number | null, form: {
  check_type: NonEmployeeCheckType | ''; payable_to: string; liability_entry_ids: number[];
}): TaxPaymentOwed | null {
  if (!center || center.company_id !== companyId) return null;
  const linked = form.liability_entry_ids.length > 0;
  const office = linked ? null : taxOffice(form.check_type, form.payable_to);
  const chosen = new Set(form.liability_entry_ids);
  const paydays = center.obligations.filter((item) => linked
    ? item.entry_ids.some((id) => chosen.has(id))
    : item.authority === office && item.status !== 'paid' && owedOn(item) > 0).sort(oldestFirst);
  if (linked ? paydays.length === 0 : !office) return null;
  return { linked, office: office ?? paydays[0].authority, paydays, owed: paydays.reduce((sum, item) => sum + cents(owedOn(item)), 0) / 100 };
}

/** The paydays by date: "Dec 3, 2026 and Dec 17, 2026", or the first and last of many. */
export function paydayList(paydays: PayrollLiabilityCenterObligation[]): string {
  const days = [...new Set(paydays.map((item) => item.pay_date))].map((day) => formatDate(day));
  if (days.length > 4) return `${days.length} paydays, ${days[0]} to ${days[days.length - 1]}`;
  return days.length < 2 ? days.join('') : `${days.slice(0, -1).join(', ')} and ${days[days.length - 1]}`;
}

/** What to check when the amount isn't what is owed. Never stops anyone saving. */
export function amountQuestion({ linked, paydays, owed }: TaxPaymentOwed, amount: string): string | null {
  const typed = Number(amount);
  if (amount === '' || !Number.isFinite(typed) || typed <= 0) return null;
  const difference = cents(typed) - cents(owed);
  if (difference === 0) return null;
  const gap = money(Math.abs(difference) / 100);
  if (linked) {
    return difference < 0
      ? `This is ${gap} less than is owed. The rest will still show on Taxes owed.`
      : `This is ${gap} more than is owed for ${paydays.length === 1 ? 'this payday' : 'these paydays'}. A payment for taxes owed can’t be more than what’s left to pay.`;
  }
  if (owed === 0) return 'Payroll shows nothing left to pay here. Check the amount before you save.';
  // Paying off one payday is ordinary, so it isn't questioned.
  if (paydays.some((item) => cents(owedOn(item)) === cents(typed))) return null;
  return `This is ${gap} ${difference < 0 ? 'less' : 'more'} than is owed, and it doesn’t match any one payday.`;
}
