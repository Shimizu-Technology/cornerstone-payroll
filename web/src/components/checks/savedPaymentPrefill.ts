import type { NonEmployeeCheckType, PaymentPeriodType } from '@/types';
import type { CheckPayee, CheckPaymentPrefill, CheckPaymentTemplate, TemplatePeriodKind } from '@/services/check-payees';
import { MONTH_NAMES, periodLabel, renderMemoPattern } from './savedPayeeLabels';

// Prefilling the new-payment form from a saved payee or a payment template.
// A pick only writes form fields: the payment is saved through the same
// create request as one typed by hand. Nothing here talks to the server.

/** The new-payment form fields a saved payee or template can fill in. */
export interface PrefillableForm {
  payable_to: string;
  check_type: NonEmployeeCheckType;
  payment_period_type: PaymentPeriodType;
  tax_year: string;
  tax_month: string;
  tax_quarter: string;
  memo: string;
  description: string;
}

export type PrefillField = keyof PrefillableForm;

export const PREFILL_FIELD_LABELS: Record<PrefillField, string> = {
  payable_to: 'Payable to',
  check_type: 'Check type',
  payment_period_type: 'Tax/reporting period',
  tax_year: 'Tax year',
  tax_month: 'Tax month',
  tax_quarter: 'Tax quarter',
  memo: 'Memo',
  description: 'Description',
};

export type PickSource =
  | { kind: 'payee'; id: number; name: string }
  | {
    kind: 'template';
    id: number;
    name: string;
    payeeName: string;
    memoPattern: string | null;
    periodKind: TemplatePeriodKind;
    /** The server chose the last full period because none was given. */
    periodDefaulted: boolean;
    /** The period the template filled in, in words ("November 2026"), or null for none. */
    periodText: string | null;
  };

/** What the pick wrote, and what those fields held before it, so clearing can put them back. */
export interface AppliedPick {
  source: PickSource;
  wrote: Partial<PrefillableForm>;
  before: Partial<PrefillableForm>;
}

export type SavedPick =
  | { kind: 'payee'; payee: Pick<CheckPayee, 'id' | 'name' | 'default_check_type'> }
  | { kind: 'template'; template: Pick<CheckPaymentTemplate, 'id' | 'name' | 'payee_name' | 'memo_pattern' | 'payment_period_type'>; prefill: CheckPaymentPrefill };

const fieldsOf = (values: Partial<PrefillableForm>) => Object.keys(values) as PrefillField[];

/** The source and the field values a pick fills in. Only what the payee or template stores is written. */
export function pickFields(pick: SavedPick): { source: PickSource; fields: Partial<PrefillableForm> } {
  if (pick.kind === 'payee') {
    const { payee } = pick;
    return {
      source: { kind: 'payee', id: payee.id, name: payee.name },
      fields: {
        payable_to: payee.name,
        ...(payee.default_check_type ? { check_type: payee.default_check_type } : {}),
      },
    };
  }
  const { template, prefill } = pick;
  const kind = prefill.payment_period_type;
  const fields: Partial<PrefillableForm> = {
    payable_to: prefill.payable_to,
    check_type: prefill.check_type,
    payment_period_type: kind,
  };
  if (kind !== 'none' && prefill.tax_year) fields.tax_year = String(prefill.tax_year);
  if (kind === 'month' && prefill.tax_month) fields.tax_month = String(prefill.tax_month);
  if (kind === 'quarter' && prefill.tax_quarter) fields.tax_quarter = String(prefill.tax_quarter);
  // The memo exactly as the server renders the pattern for that period.
  if (prefill.memo) fields.memo = prefill.memo;
  if (prefill.description) fields.description = prefill.description;
  return {
    source: {
      kind: 'template',
      id: template.id,
      name: template.name,
      payeeName: prefill.payable_to,
      memoPattern: template.memo_pattern,
      periodKind: kind,
      periodDefaulted: prefill.period_defaulted,
      periodText: kind === 'none' ? null : periodLabel(prefill),
    },
    fields,
  };
}

const YEAR = /^\d{4}$/;

/**
 * The memo the template's pattern gives for the form's period now, as the
 * template preview renders it, or null when the form's period isn't one the
 * template fills (another kind, or not complete yet).
 */
export function templateMemoFor(source: PickSource, form: PrefillableForm): string | null {
  if (source.kind !== 'template' || !source.memoPattern) return null;
  if (form.payment_period_type !== source.periodKind) return null;
  const kind = source.periodKind;
  const period: { tax_year?: number; tax_month?: number; tax_quarter?: number } = {};
  if (kind !== 'none') {
    const year = form.tax_year.trim();
    if (!YEAR.test(year) || Number(year) < 2000 || Number(year) > 2100) return null;
    period.tax_year = Number(year);
  }
  if (kind === 'month') {
    const month = Number(form.tax_month);
    if (!Number.isInteger(month) || month < 1 || month > 12) return null;
    period.tax_month = month;
  }
  if (kind === 'quarter') {
    const quarter = Number(form.tax_quarter);
    if (!Number.isInteger(quarter) || quarter < 1 || quarter > 4) return null;
    period.tax_quarter = quarter;
  }
  return renderMemoPattern(source.memoPattern, period);
}

const escapeRegExp = (text: string) => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const TOKEN_SHAPES: Record<string, string> = {
  '{Month}': `(?:${MONTH_NAMES.join('|')})`,
  '{Quarter}': 'Q[1-4]',
  '{Year}': '\\d{4}',
};

/**
 * The memo is the template's pattern for some complete period: what the
 * template wrote, or what it followed to. A memo the user rewrote doesn't fit.
 */
function memoFitsPattern(source: PickSource, memo: string): boolean {
  if (source.kind !== 'template' || !source.memoPattern) return false;
  const pattern = source.memoPattern.replace(/\s+/g, ' ').trim();
  const shape = pattern.split(/(\{[^{}]*\})/).map((part) => TOKEN_SHAPES[part] ?? escapeRegExp(part)).join('');
  return new RegExp(`^${shape}$`).test(memo);
}

/** The pick's value is still in the field: never edited, or a memo that followed a period change. */
function untouched(form: PrefillableForm, applied: AppliedPick, field: PrefillField): boolean {
  if (form[field] === applied.wrote[field]) return true;
  return field === 'memo' && form.memo === templateMemoFor(applied.source, form);
}

/** Fields the pick filled in that the user has changed since. Clearing the pick would undo these. */
export function editedSincePick(form: PrefillableForm, applied: AppliedPick): PrefillField[] {
  return fieldsOf(applied.wrote).filter((field) => !untouched(form, applied, field));
}

/**
 * Fields a new pick would overwrite that hold something the user typed: not
 * blank, not what the form opened with, and not left as an earlier pick wrote it.
 */
export function typedFieldsOverwritten(
  form: PrefillableForm,
  baseline: PrefillableForm,
  applied: AppliedPick | null,
  incoming: Partial<PrefillableForm>,
): PrefillField[] {
  return fieldsOf(incoming).filter((field) => {
    const value = form[field];
    const same = (left: unknown, right: unknown) => String(left).replace(/\s+/g, ' ').trim().toLowerCase() === String(right).replace(/\s+/g, ' ').trim().toLowerCase();
    // The same text in other capitals or spacing loses nothing.
    if (same(value, incoming[field]) || String(value).trim() === '' || value === baseline[field]) return false;
    if (applied && field in applied.wrote && untouched(form, applied, field)) return false;
    return true;
  });
}

/**
 * The form after a pick. An earlier pick is taken back first, so its
 * untouched fields don't linger (a template's memo on a payee pick); fields
 * the user changed stay. Clearing the new pick returns the form to how it
 * was before the first one.
 */
export function applyPick<F extends PrefillableForm>(
  form: F,
  current: AppliedPick | null,
  source: PickSource,
  incoming: Partial<PrefillableForm>,
): { next: F; applied: AppliedPick } {
  const base = { ...form };
  const before: Partial<PrefillableForm> = {};
  if (current) {
    for (const field of fieldsOf(current.wrote)) {
      if (!untouched(form, current, field)) continue;
      if (field in incoming) before[field] = current.before[field] as never;
      else base[field] = current.before[field] as never;
    }
  }
  for (const field of fieldsOf(incoming)) {
    if (!(field in before)) before[field] = form[field] as never;
  }
  return { next: { ...base, ...incoming }, applied: { source, wrote: { ...incoming }, before } };
}

/** The form with the pick taken back: every field it filled in returns to what it held before. */
export function clearPick<F extends PrefillableForm>(form: F, applied: AppliedPick): F {
  return { ...form, ...applied.before };
}

/**
 * A period change in the form moves a template's memo with it, as long as the
 * memo is still the one the template wrote. A memo the user edited is left alone.
 */
export function followTemplateMemo<F extends PrefillableForm>(previous: F, next: F, applied: AppliedPick | null): F {
  if (!applied || applied.source.kind !== 'template' || !('memo' in applied.wrote)) return next;
  if (next.memo !== previous.memo) return next;
  const periodChanged = (['payment_period_type', 'tax_year', 'tax_month', 'tax_quarter'] as const)
    .some((field) => next[field] !== previous[field]);
  // A half-typed year leaves the memo as it was, so the memo is followed while it still fits the pattern.
  if (!periodChanged || !(untouched(previous, applied, 'memo') || memoFitsPattern(applied.source, previous.memo))) return next;
  const memo = templateMemoFor(applied.source, next);
  return memo === null || memo === next.memo ? next : { ...next, memo };
}

const PERIOD_FIELDS: PrefillField[] = ['payment_period_type', 'tax_year', 'tax_month', 'tax_quarter'];

/** "Payable to, Check type and Memo". `collapsePeriod` names the period fields once, as "the period". */
export function fieldList(fields: PrefillField[], { collapsePeriod = false }: { collapsePeriod?: boolean } = {}): string {
  const labels = [...new Set(fields.map((field) => (collapsePeriod && PERIOD_FIELDS.includes(field) ? 'Tax/reporting period' : PREFILL_FIELD_LABELS[field])))];
  if (labels.length <= 1) return labels.join('');
  return `${labels.slice(0, -1).join(', ')} and ${labels[labels.length - 1]}`;
}
