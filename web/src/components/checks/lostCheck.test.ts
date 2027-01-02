import { describe, expect, it } from 'vitest';
import { lostCheckState, offersLostCheck, payHistoryOffersLostCheck, paycheckPath } from './lostCheck';

const base = { check_number: '1201', voided: false, payroll_included: true, reconciliation_status: 'prepared' as const };

describe('lostCheckState', () => {
  it('replaces a check in a saved print package, a printed one and an issued one', () => {
    expect(lostCheckState({ ...base, check_status: 'prepared' })).toEqual({ kind: 'replace', handedOver: false });
    expect(lostCheckState({ ...base, check_status: 'printed' })).toEqual({ kind: 'replace', handedOver: false });
    expect(lostCheckState({ ...base, check_status: 'delivered', reconciliation_status: 'issued' })).toEqual({ kind: 'replace', handedOver: true });
  });

  it('replaces a check the register says needs replacing, and a replacement check once printed', () => {
    expect(lostCheckState({ ...base, check_status: 'delivered', reconciliation_status: 'replacement_required' })).toEqual({ kind: 'replace', handedOver: true });
    // A check that already replaced an earlier one is a check like any other.
    expect(lostCheckState({ ...base, check_number: '1250', check_status: 'prepared' }).kind).toBe('replace');
  });

  it('says a check with a number but no print package was never printed', () => {
    expect(lostCheckState({ ...base, check_status: 'unprinted', reconciliation_status: 'unprepared' })).toEqual({ kind: 'not_printed' });
    // Nothing to lose yet, so its next step is to print it.
    expect(offersLostCheck({ ...base, check_status: 'unprinted', reconciliation_status: 'unprepared' })).toBe(false);
  });

  it('does not replace a cleared check, but still offers to explain', () => {
    const cleared = { ...base, check_status: 'delivered' as const, reconciliation_status: 'cleared' as const };
    expect(lostCheckState(cleared)).toEqual({ kind: 'cleared' });
    expect(offersLostCheck(cleared)).toBe(true);
  });

  it('leaves voided checks to Reissue, and has nothing for a reversed paycheck or no number', () => {
    expect(lostCheckState({ ...base, voided: true, check_status: 'voided', reconciliation_status: 'voided' })).toEqual({ kind: 'voided' });
    expect(offersLostCheck({ ...base, voided: true, check_status: 'voided', reconciliation_status: 'voided' })).toBe(false);
    expect(lostCheckState({ ...base, payroll_included: false, check_status: 'delivered' })).toEqual({ kind: 'none' });
    expect(lostCheckState({ ...base, check_number: null, check_status: null })).toEqual({ kind: 'none' });
  });
});

describe('payHistoryOffersLostCheck', () => {
  const record = { record_type: 'native', pay_period_id: 4, payroll_item_id: 9, check_number: '1201', payment_delivery_method: 'paper_check', payment_evidence: { status: 'issued' } };

  it('links a paper paycheck written in Payroll', () => {
    expect(payHistoryOffersLostCheck(record)).toBe(true);
    expect(payHistoryOffersLostCheck({ ...record, payment_evidence: { status: 'printed' } })).toBe(true);
    expect(payHistoryOffersLostCheck({ ...record, payment_evidence: { status: 'unissued' } })).toBe(false);
  });

  it('never links imported history, direct deposits or voided checks', () => {
    expect(payHistoryOffersLostCheck({ ...record, record_type: 'imported', pay_period_id: null, payroll_item_id: null })).toBe(false);
    expect(payHistoryOffersLostCheck({ ...record, payment_delivery_method: 'direct_deposit' })).toBe(false);
    expect(payHistoryOffersLostCheck({ ...record, payment_evidence: { status: 'voided' } })).toBe(false);
    expect(payHistoryOffersLostCheck({ ...record, check_number: null })).toBe(false);
  });
});

describe('paycheckPath', () => {
  it('opens the Paychecks tab on one check, and its Lost check when asked', () => {
    expect(paycheckPath(7, 4, 9)).toBe('/companies/7/pay-runs/4/checks?check=9');
    expect(paycheckPath(7, 4, 9, { lost: true, returnTo: '/companies/7/employees/2' }))
      .toBe('/companies/7/pay-runs/4/checks?return_to=%2Fcompanies%2F7%2Femployees%2F2&check=9&lost=1');
  });
});
