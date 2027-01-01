import type { NonEmployeeCheckType } from '@/types';
import type { TemplatePeriodKind } from '@/services/check-payees';

// The one set of payment type names: Payments & check register, the pay run's
// other checks, and the saved payees and templates screens.
export const PAYMENT_TYPE_LABELS: Record<NonEmployeeCheckType, string> = {
  tax_deposit: 'Income tax payment',
  grt: 'GRT',
  estimated_tax: 'Estimated tax',
  w1_balance: 'W-1 balance',
  swica: 'SWICA',
  child_support: 'Child support',
  garnishment: 'Garnishment',
  vendor: 'Vendor',
  reimbursement: 'Reimbursement',
  contractor: 'Contractor',
  other: 'Other',
};

/** Whether a payee is this one, whatever its capitals and spacing. */
export function isPayee(payableTo: string | null | undefined, name: string): boolean {
  return payableTo?.trim().replace(/\s+/g, ' ').toLowerCase() === name.toLowerCase();
}

/**
 * A payment's type by name. The app files Social Security and Medicare paid to
 * the United States Treasury under the same stored type as Guam income tax,
 * so the payee decides which of the two it is called.
 */
export function paymentTypeName(type: NonEmployeeCheckType, payableTo?: string | null): string {
  if (type === 'tax_deposit' && isPayee(payableTo, 'United States Treasury')) return 'Federal payroll tax payment';
  return PAYMENT_TYPE_LABELS[type] ?? type;
}

export const PAYMENT_TYPES = Object.keys(PAYMENT_TYPE_LABELS) as NonEmployeeCheckType[];

export const PERIOD_KIND_LABELS: Record<TemplatePeriodKind, string> = {
  none: 'No period',
  month: 'Monthly',
  quarter: 'Quarterly',
  year: 'Yearly',
};

export const PERIOD_KINDS = Object.keys(PERIOD_KIND_LABELS) as TemplatePeriodKind[];

/** The placeholders each period kind fills, matching the server's rules. */
export const MEMO_TOKENS: Record<string, TemplatePeriodKind[]> = {
  '{Month}': ['month'],
  '{Quarter}': ['quarter'],
  '{Year}': ['month', 'quarter', 'year'],
};

export const MONTH_NAMES = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
];

/** A saved payee's usual type by name, or that it has none. */
export function defaultTypeName(type: NonEmployeeCheckType | null | undefined, payableTo: string | null | undefined): string {
  return type ? paymentTypeName(type, payableTo) : 'No default';
}

/** The placeholders a memo pattern uses that its period kind can't fill, or that don't exist. */
export function memoPatternProblem(pattern: string, kind: TemplatePeriodKind): string | null {
  const tokens = pattern.match(/\{[^{}]*\}/g) ?? [];
  for (const token of new Set(tokens)) {
    const kinds = MEMO_TOKENS[token];
    if (!kinds) return `${token} isn't a placeholder. Use ${Object.keys(MEMO_TOKENS).join(', ')}.`;
    if (!kinds.includes(kind)) return `${token} needs a ${token === '{Month}' ? 'monthly' : token === '{Quarter}' ? 'quarterly' : 'dated'} template.`;
  }
  if (/[{}]/.test(pattern.replace(/\{[^{}]*\}/g, ''))) return 'A brace is missing its pair.';
  return null;
}

/** The memo the pattern would give for a period, as the server renders it. */
export function renderMemoPattern(
  pattern: string,
  period: { tax_year?: number | null; tax_month?: number | null; tax_quarter?: number | null },
): string {
  return pattern
    .replaceAll('{Month}', period.tax_month ? MONTH_NAMES[period.tax_month - 1] ?? '' : '')
    .replaceAll('{Quarter}', period.tax_quarter ? `Q${period.tax_quarter}` : '')
    .replaceAll('{Year}', period.tax_year ? String(period.tax_year) : '')
    .replace(/\s+/g, ' ')
    .trim();
}

/** The last full month, quarter or year before a Guam-local date (YYYY-MM-DD), like the server's default. */
export function defaultTemplatePeriod(kind: TemplatePeriodKind, today: string) {
  const [year, month] = today.split('-').map(Number);
  if (kind === 'month') return month === 1 ? { tax_year: year - 1, tax_month: 12 } : { tax_year: year, tax_month: month - 1 };
  if (kind === 'quarter') {
    const quarter = Math.floor((month - 1) / 3) + 1;
    return quarter === 1 ? { tax_year: year - 1, tax_quarter: 4 } : { tax_year: year, tax_quarter: quarter - 1 };
  }
  if (kind === 'year') return { tax_year: year - 1 };
  return {};
}

export function periodLabel(period: { payment_period_type: TemplatePeriodKind; tax_year: number | null; tax_month: number | null; tax_quarter: number | null }): string {
  if (period.payment_period_type === 'month' && period.tax_year && period.tax_month) return `${MONTH_NAMES[period.tax_month - 1]} ${period.tax_year}`;
  if (period.payment_period_type === 'quarter' && period.tax_year && period.tax_quarter) return `Q${period.tax_quarter} ${period.tax_year}`;
  if (period.payment_period_type === 'year' && period.tax_year) return String(period.tax_year);
  return 'No period';
}
