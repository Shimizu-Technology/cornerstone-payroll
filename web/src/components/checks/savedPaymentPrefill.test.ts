import { describe, expect, it } from 'vitest';
import type { CheckPaymentPrefill } from '@/services/check-payees';
import {
  applyPick, clearPick, editedSincePick, fieldList, followTemplateMemo, pickFields, templateMemoFor, typedFieldsOverwritten, withPrefillFields,
  type PrefillableForm, type SavedPick,
} from './savedPaymentPrefill';
import { renderMemoPattern } from './savedPayeeLabels';

// Fictional client data only.
const blank: PrefillableForm = {
  payable_to: '', check_type: 'grt', payment_period_type: 'month',
  tax_year: '2026', tax_month: '12', tax_quarter: '4', memo: '', description: '', template_memo: null,
};

const prefill = (overrides: Partial<CheckPaymentPrefill> = {}): CheckPaymentPrefill => ({
  check_payment_template_id: 5, check_payee_id: 9, payable_to: 'Treasurer of Guam', check_type: 'grt',
  payment_period_type: 'month', tax_year: 2026, tax_month: 11, tax_quarter: null,
  memo: 'GRT November 2026', description: null, period_defaulted: true, ...overrides,
});
const templatePick = (overrides: Partial<CheckPaymentPrefill> = {}, pattern = 'GRT {Month} {Year}'): SavedPick => ({
  kind: 'template',
  template: { id: 5, name: 'Monthly GRT', payee_name: 'Treasurer of Guam', memo_pattern: pattern, payment_period_type: 'month' },
  prefill: prefill(overrides),
});
const payeePick = (type: 'vendor' | null = 'vendor'): SavedPick => ({ kind: 'payee', payee: { id: 3, name: 'Island Power Co', default_check_type: type } });

function pickInto(form: PrefillableForm, pick: SavedPick, current: ReturnType<typeof applyPick>['applied'] | null = null) {
  const { source, fields } = pickFields(pick);
  return applyPick(form, current, source, fields);
}

describe('pickFields', () => {
  it('fills payee, type, period and the memo exactly as the server rendered it', () => {
    const { fields, source } = pickFields(templatePick());
    expect(fields).toEqual({
      payable_to: 'Treasurer of Guam', check_type: 'grt', payment_period_type: 'month',
      tax_year: '2026', tax_month: '11', memo: 'GRT November 2026',
    });
    expect(source).toMatchObject({ kind: 'template', periodText: 'November 2026', periodDefaulted: true });
  });

  it('never writes an amount or payment method, which templates and payees do not store', () => {
    const { fields } = pickFields(templatePick({ description: 'Gross receipts tax' }));
    expect(fields).not.toHaveProperty('amount');
    expect(fields).not.toHaveProperty('payment_method');
    expect(fields.description).toBe('Gross receipts tax');
  });

  it('writes a payee name, and its type only when the payee has a default', () => {
    expect(pickFields(payeePick()).fields).toEqual({ payable_to: 'Island Power Co', check_type: 'vendor' });
    expect(pickFields(payeePick(null)).fields).toEqual({ payable_to: 'Island Power Co' });
  });

  it('writes no memo for a template without a pattern, and only the year for a yearly one', () => {
    const { fields } = pickFields(templatePick({ payment_period_type: 'year', tax_month: null, memo: null }, ''));
    expect(fields).toEqual({ payable_to: 'Treasurer of Guam', check_type: 'grt', payment_period_type: 'year', tax_year: '2026' });
  });
});

describe('templateMemoFor', () => {
  const source = pickFields(templatePick()).source;
  it('renders like the template preview for a complete period of the same kind', () => {
    const form = { ...blank, tax_month: '10' };
    expect(templateMemoFor(source, form)).toBe('GRT October 2026');
    expect(templateMemoFor(source, form)).toBe(renderMemoPattern('GRT {Month} {Year}', { tax_year: 2026, tax_month: 10 }));
  });
  it('waits for a 4-digit year and the same period kind', () => {
    expect(templateMemoFor(source, { ...blank, tax_year: '202' })).toBeNull();
    expect(templateMemoFor(source, { ...blank, payment_period_type: 'quarter' })).toBeNull();
  });
});

describe('applyPick and clearPick', () => {
  it('fills the form and clearing puts every field back', () => {
    const form = { ...blank, memo: '' };
    const { next, applied } = pickInto(form, templatePick());
    expect(next.payable_to).toBe('Treasurer of Guam');
    expect(next.tax_month).toBe('11');
    expect(editedSincePick(next, applied)).toEqual([]);
    expect(clearPick(next, applied)).toEqual(form);
  });

  it('lists fields edited since the pick, which a clear would lose', () => {
    const { next, applied } = pickInto(blank, templatePick());
    const edited = { ...next, memo: 'GRT Nov 2026 (amended)', payable_to: 'Treasurer of Guam ' };
    expect(editedSincePick(edited, applied)).toEqual(['payable_to', 'memo']);
  });

  it('takes an earlier pick back before the next one, keeping what the user changed', () => {
    const first = pickInto(blank, templatePick({ description: 'Gross receipts tax' }));
    const changed = { ...first.next, description: 'Typed by hand' };
    const second = pickInto(changed, payeePick(), first.applied);
    // The template's untouched memo and period go back; the edited description stays.
    expect(second.next.memo).toBe('');
    expect(second.next.tax_month).toBe('12');
    expect(second.next.description).toBe('Typed by hand');
    expect(second.next.payable_to).toBe('Island Power Co');
    // Clearing the payee returns the form to before the first pick (except the hand edit).
    expect(clearPick(second.next, second.applied)).toEqual({ ...blank, description: 'Typed by hand' });
  });

  it('takes back a memo the template moved with the period, even after the period kind changed', () => {
    const first = pickInto(blank, templatePick());
    const followed = followTemplateMemo(first.next, { ...first.next, tax_month: '10' }, first.applied);
    expect(followed.memo).toBe('GRT October 2026');
    const noPeriod = followTemplateMemo(followed, { ...followed, payment_period_type: 'none' }, first.applied);
    expect(editedSincePick(noPeriod, first.applied)).toEqual(['payment_period_type', 'tax_month']);
    const second = pickInto(noPeriod, payeePick(), first.applied);
    expect(second.next.memo).toBe('');
    expect(second.next.template_memo).toBeNull();
  });
});

describe('typedFieldsOverwritten', () => {
  it('names fields the user typed that the pick would replace', () => {
    const typed = { ...blank, memo: 'My own memo', payable_to: 'treasurer  of guam' };
    expect(typedFieldsOverwritten(typed, blank, null, pickFields(templatePick()).fields)).toEqual(['memo']);
  });
  it('names a month picked by hand that a quarterly template would hide', () => {
    const typed = { ...blank, tax_month: '9' };
    const quarterly = pickFields(templatePick({ payment_period_type: 'quarter', tax_month: null, tax_quarter: 3, memo: 'SWICA Q3 2026' }, 'SWICA {Quarter} {Year}')).fields;
    expect(typedFieldsOverwritten(typed, blank, null, quarterly)).toEqual(['tax_month']);
    expect(typedFieldsOverwritten(blank, blank, null, quarterly)).toEqual([]);
  });

  it('ignores blanks, the opening values and an earlier pick left as it wrote them', () => {
    const { next, applied } = pickInto(blank, payeePick());
    expect(typedFieldsOverwritten(next, blank, applied, pickFields(templatePick()).fields)).toEqual([]);
  });
});

describe('followTemplateMemo', () => {
  it('moves an untouched memo with the period, and leaves an edited one alone', () => {
    const { next, applied } = pickInto(blank, templatePick());
    const moved = followTemplateMemo(next, { ...next, tax_month: '9' }, applied);
    expect(moved.memo).toBe('GRT September 2026');
    expect(editedSincePick(moved, applied)).toEqual(['tax_month']);
    const twice = followTemplateMemo(moved, { ...moved, tax_month: '8' }, applied);
    expect(twice.memo).toBe('GRT August 2026');

    const edited = { ...next, memo: 'Hand memo' };
    expect(followTemplateMemo(edited, { ...edited, tax_month: '9' }, applied).memo).toBe('Hand memo');
  });

  it('treats a memo typed back to the first prefill, after the memo moved, as typed by hand', () => {
    const { next, applied } = pickInto(blank, templatePick());
    const moved = followTemplateMemo(next, { ...next, tax_month: '10' }, applied);
    const retyped = { ...moved, memo: 'GRT November 2026' };
    expect(editedSincePick(retyped, applied)).toContain('memo');
    expect(followTemplateMemo(retyped, { ...retyped, tax_month: '9' }, applied).memo).toBe('GRT November 2026');
  });

  it('never moves a memo typed by hand, even one that looks like the template’s', () => {
    const { next, applied } = pickInto(blank, templatePick());
    const typed = { ...next, memo: 'GRT October 2026' };
    expect(followTemplateMemo(typed, { ...typed, tax_month: '12' }, applied).memo).toBe('GRT October 2026');
  });

  it('keeps the memo while the year is half typed', () => {
    const { next, applied } = pickInto(blank, templatePick());
    expect(followTemplateMemo(next, { ...next, tax_year: '20' }, applied).memo).toBe('GRT November 2026');
  });
});

describe('withPrefillFields', () => {
  it('takes only the prefill fields, keeping others set meanwhile', () => {
    const current = { ...blank, check_number: '3147' };
    const computed = { ...blank, payable_to: 'Island Power Co', check_number: '' };
    expect(withPrefillFields(current, computed)).toEqual({ ...blank, payable_to: 'Island Power Co', check_number: '3147' });
  });
});

describe('fieldList', () => {
  it('joins labels and can name the period once', () => {
    expect(fieldList(['payable_to', 'memo'])).toBe('Payable to and Memo');
    expect(fieldList(['payable_to', 'payment_period_type', 'tax_year', 'tax_month', 'memo'], { collapsePeriod: true }))
      .toBe('Payable to, Tax/reporting period and Memo');
  });
});

describe('followTemplateMemo across a half-typed year', () => {
  it('follows again once the year is complete', () => {
    const { next, applied } = pickInto(blank, templatePick());
    const cleared = followTemplateMemo(next, { ...next, tax_year: '' }, applied);
    expect(cleared.memo).toBe('GRT November 2026');
    const partial = followTemplateMemo(cleared, { ...cleared, tax_year: '202' }, applied);
    const complete = followTemplateMemo(partial, { ...partial, tax_year: '2025' }, applied);
    expect(complete.memo).toBe('GRT November 2025');
    expect(complete.template_memo).toBe('GRT November 2025');
  });
});
