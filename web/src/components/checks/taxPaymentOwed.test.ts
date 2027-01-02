import { describe, expect, it } from 'vitest';
import type { PayrollLiabilityCenter, PayrollLiabilityCenterObligation } from '@/types';
import { amountQuestion, paydayList, taxPaymentOwed } from './taxPaymentOwed';

const row = (pay_date: string, unreserved_amount: number, more: Partial<PayrollLiabilityCenterObligation> = {}) => ({
  key: pay_date, pay_date, unreserved_amount, authority: 'Guam Department of Revenue and Taxation', status: 'unpaid', entry_ids: [Number(pay_date.slice(8))], ...more,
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

describe('amountQuestion', () => {
  const typed = taxPaymentOwed(center, 7, form)!;
  const linked = taxPaymentOwed(center, 7, { ...form, liability_entry_ids: [3, 17] })!;

  it('is quiet for the full amount, one payday, or nothing typed yet', () => {
    for (const amount of ['300', '300.00', '200', '']) expect(amountQuestion(typed, amount)).toBeNull();
    expect(amountQuestion(linked, '300.00')).toBeNull();
  });

  it('says how far off an amount is', () => {
    expect(amountQuestion(typed, '310')).toBe('This is $10.00 more than is owed, and it doesn’t match any one payday.');
    expect(amountQuestion(linked, '250')).toBe('This is $50.00 less than is owed. The rest will still show on Taxes owed.');
    expect(amountQuestion(linked, '300.01')).toContain('This is $0.01 more than is owed for these paydays.');
  });
});
