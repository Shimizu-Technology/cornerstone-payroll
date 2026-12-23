import { w4AmountInCents, type W4Entries } from '@/employee/w4-contracts';

// The W-4 answers shared by the screens outside the employee app: the
// assisted W-4 (/assisted-w4) and the emailed W-4 link (/w4).

export const IDENTITY_FIELDS = [
  ['first_name', 'First name', true],
  ['middle_initial', 'Middle initial', false],
  ['last_name', 'Last name', true],
  ['address_line1', 'Mailing address', true],
  ['address_line2', 'Apartment or unit', false],
  ['city', 'City or town', true],
  ['state', 'State or territory', true],
  ['zip', 'ZIP code', true],
] as const;

export const AMOUNT_FIELDS = {
  credits: [
    ['step3_children_credit', 'Step 3(a) · Qualifying children amount'],
    ['step3_other_dependents_credit', 'Step 3(b) · Other dependents amount'],
    ['w4_dependent_credit', 'Step 3 · Total credits'],
  ],
  adjustments: [
    ['w4_step4a_other_income', 'Step 4(a) · Other income'],
    ['w4_step4b_deductions', 'Step 4(b) · Deductions'],
    ['additional_withholding', 'Step 4(c) · Extra withholding per pay period'],
  ],
} as const;

export function textValue(values: W4Entries, field: string): string {
  const value = values[field];
  return typeof value === 'string' ? value : '';
}

export function dependentCredits(entries: W4Entries): number {
  return (w4AmountInCents(textValue(entries, 'step3_children_credit')) ?? 0)
    + (w4AmountInCents(textValue(entries, 'step3_other_dependents_credit')) ?? 0);
}


/**
 * One answer changed. Step 3's total follows its two amounts until the
 * worker types a total of their own (the employee app's rule).
 */
export function applyW4Entry(old: W4Entries, key: string, value: string | boolean): W4Entries {
  const updated = { ...old, [key]: value };
  if (key === 'w4_dependent_credit') return { ...updated, step3_total_manual: true };
  if (key !== 'step3_children_credit' && key !== 'step3_other_dependents_credit') return updated;

  const savedTotal = w4AmountInCents(textValue(old, 'w4_dependent_credit'));
  const manual = typeof old.step3_total_manual === 'boolean'
    ? old.step3_total_manual
    : savedTotal !== null && savedTotal !== dependentCredits(old);
  const total = dependentCredits(updated);
  const hasComponent = textValue(updated, 'step3_children_credit') || textValue(updated, 'step3_other_dependents_credit');
  return {
    ...updated,
    step3_total_manual: manual,
    w4_dependent_credit: manual ? old.w4_dependent_credit : hasComponent ? (total / 100).toFixed(2) : '',
  };
}
