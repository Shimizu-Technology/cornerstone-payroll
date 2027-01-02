import type { PayrollLiabilityCenterObligation } from '@/types';

/** Every unpaid payday in one payment. */
export const ALL_PAYDAYS = 'all';

interface PaydayChoice {
  value: string;
  label: string;
  /** What a payment for these paydays comes to. */
  amount: number;
  obligations: PayrollLiabilityCenterObligation[];
}

const monthName = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', month: 'long', year: 'numeric' });
const shortMonth = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', month: 'short' });

const monthOf = (payDate: string) => payDate.slice(0, 7);

function quarterOf(payDate: string): string {
  return `${payDate.slice(0, 4)}-Q${Math.ceil(Number(payDate.slice(5, 7)) / 3)}`;
}

function quarterLabel(quarter: string): string {
  const year = Number(quarter.slice(0, 4));
  const first = (Number(quarter.slice(-1)) - 1) * 3;
  return `${shortMonth.format(Date.UTC(year, first))} to ${shortMonth.format(Date.UTC(year, first + 2))} ${year} (quarter ${quarter.slice(-1)})`;
}

function choice(value: string, label: string, obligations: PayrollLiabilityCenterObligation[]): PaydayChoice {
  const cents = obligations.reduce((sum, item) => sum + Math.round(item.unreserved_amount * 100), 0);
  return { value, label: `${label} · ${obligations.length} payday${obligations.length === 1 ? '' : 's'}`, amount: cents / 100, obligations };
}

/** Which quarters these paydays are in, oldest first. */
const quartersIn = (obligations: PayrollLiabilityCenterObligation[]) => [...new Set(obligations.map((item) => quarterOf(item.pay_date)))].sort();

export function spansQuarters(obligations: PayrollLiabilityCenterObligation[]): boolean {
  return quartersIn(obligations).length > 1;
}

/**
 * The ways to split one agency's unpaid paydays into a payment: each month,
 * then each quarter with more than one month in it, then everything. Paydays in
 * one month leave nothing to choose.
 */
export function paydayChoices(obligations: PayrollLiabilityCenterObligation[]): PaydayChoice[] {
  const months = [...new Set(obligations.map((item) => monthOf(item.pay_date)))].sort();
  if (months.length <= 1) return obligations.length ? [choice(ALL_PAYDAYS, 'All unpaid', obligations)] : [];
  const quarters = quartersIn(obligations);
  const inQuarter = (quarter: string) => obligations.filter((item) => quarterOf(item.pay_date) === quarter);
  return [
    ...months.map((month) => choice(month, monthName.format(Date.UTC(Number(month.slice(0, 4)), Number(month.slice(5)) - 1)),
      obligations.filter((item) => monthOf(item.pay_date) === month))),
    ...quarters.filter((quarter) => new Set(inQuarter(quarter).map((item) => monthOf(item.pay_date))).size > 1)
      .map((quarter) => choice(quarter, quarterLabel(quarter), inQuarter(quarter))),
    ...(quarters.length > 1 ? [choice(ALL_PAYDAYS, 'All unpaid', obligations)] : []),
  ];
}

/** The first day of the quarter before the one `day` is in. */
export function startOfLastQuarter(day: string): string {
  const year = Number(day.slice(0, 4));
  const thisQuarter = Math.floor((Number(day.slice(5, 7)) - 1) / 3);
  return new Date(Date.UTC(year, (thisQuarter - 1) * 3, 1)).toISOString().slice(0, 10);
}
