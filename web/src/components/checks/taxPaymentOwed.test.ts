import { describe, expect, it } from 'vitest';
import type { PayrollLiabilityCenter, PayrollLiabilityCenterObligation } from '@/types';
import { amountQuestion, paydayList, taxPaymentOwed } from './taxPaymentOwed';

const row = (pay_date: string, unreserved_amount: number, more: Partial<PayrollLiabilityCenterObligation> = {}) => ({
  key: pay_date, pay_date, unreserved_amount, outstanding_amount: unreserved_amount, authority: 'Guam Department of Revenue and Taxation', status: 'unpaid', entry_ids: [Number(pay_date.slice(8))], ...more,
}) as PayrollLiabilityCenterObligation;
const center = { company_id: 7, obligations: [
  row('2026-12-17', 200), row('2026-12-03', 100), row('2026-11-19', 0, { status: 'paid' }),
  row('2026-12-18', 900, { authority: 'United States Treasury' }),
] } as PayrollLiabilityCenter;
const form = { check_type: 'tax_deposit' as const, payable_to: 'Treasurer of Guam', liability_entry_ids: [] as number[] };

describe('taxPaymentOwed', () => {
  it('adds up what is left to pay for a typed payment to either tax office', () => {
    const guam = taxPaymentOwed(center, 7, form)!;
    expect([guam.linked, guam.owed, paydayList(guam.paydays)]).toEqual([false, 300, 'Dec 3, 2026 and Dec 17, 2026']);
    expect(taxPaymentOwed(center, 7, { ...form, payable_to: 'united states treasury' })!.owed).toBe(900);
  });

  it('keeps to the chosen paydays for a payment started from Taxes owed', () => {
    const chosen = taxPaymentOwed(center, 7, { ...form, liability_entry_ids: [3] })!;
    expect([chosen.linked, chosen.owed, paydayList(chosen.paydays)]).toEqual([true, 100, 'Dec 3, 2026']);
  });

  it('has nothing to say about other payees, other taxes, or another client', () => {
    expect(taxPaymentOwed(center, 7, { ...form, payable_to: 'Harbor Supply Demo' })).toBeNull();
    // GRT also goes to the Treasurer of Guam, and isn't a payroll tax.
    expect(taxPaymentOwed(center, 7, { ...form, check_type: 'grt' as never })).toBeNull();
    expect(taxPaymentOwed(center, 8, form)).toBeNull();
  });
});

describe('taxes already in a payment that isn’t marked paid', () => {
  const held = (obligations: PayrollLiabilityCenterObligation[]) => taxPaymentOwed({ ...center, obligations } as PayrollLiabilityCenter, 7, form)!;

  it('are still owed, and a second payment for them is questioned', () => {
    const owed = held([row('2026-12-17', 0, { status: 'prepared', outstanding_amount: 500 })]);
    expect([owed.owed, owed.prepared, owed.paydays.length]).toEqual([0, 500, 0]);
    expect(amountQuestion(owed, '500')).toBe('The $500.00 owed is already in a payment that isn’t marked paid. Check Payments before you save another.');
  });

  it('are kept apart from what is left on a partly prepared payday', () => {
    const owed = held([row('2026-12-17', 200, { status: 'partially_prepared', outstanding_amount: 500 })]);
    expect([owed.owed, owed.prepared]).toEqual([200, 300]);
    expect(amountQuestion(owed, '200')).toBeNull();
    expect(amountQuestion(owed, '500')).toBe('This is $300.00 more than the $200.00 that isn’t in a payment yet, and it doesn’t match a payday, month or quarter.');
  });

  it('stop at what is still owed, and are nothing once it is paid or overpaid', () => {
    expect(held([row('2026-12-17', 0, { status: 'paid' })]).prepared).toBe(0);
    expect(held([row('2026-12-17', -20, { status: 'prepared', outstanding_amount: 500 })]).prepared).toBe(500);
    expect(held([row('2026-12-17', -20, { outstanding_amount: -20 })]).prepared).toBe(0);
  });
});

describe('amountQuestion', () => {
  const typed = taxPaymentOwed(center, 7, form)!;
  const linked = taxPaymentOwed(center, 7, { ...form, liability_entry_ids: [3, 17] })!;

  it('is quiet for the full amount, one payday, or nothing typed yet', () => {
    for (const amount of ['300', '300.00', '200', '']) expect(amountQuestion(typed, amount)).toBeNull();
    expect(amountQuestion(linked, '300.00')).toBeNull();
  });

  it('is quiet for one month or one quarter of several', () => {
    const several = { linked: false, office: 'x', prepared: 0, owed: 1000,
      paydays: [row('2026-08-06', 400), row('2026-10-08', 100), row('2026-11-05', 200), row('2026-11-19', 300)] };
    for (const amount of ['500', '600', '1000']) expect(amountQuestion(several, amount)).toBeNull();
    expect(amountQuestion(several, '700')).toContain('This is $300.00 less than is owed');
  });

  it('says how far off an amount is', () => {
    expect(amountQuestion(typed, '310')).toBe('This is $10.00 more than is owed, and it doesn’t match a payday, month or quarter.');
    expect(amountQuestion(linked, '250')).toBe('This is $50.00 less than is owed. The rest will still show on Taxes owed.');
    expect(amountQuestion(linked, '300.01')).toContain('This is $0.01 more than is owed for these paydays.');
  });
});
