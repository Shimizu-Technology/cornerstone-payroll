import { expect, it } from 'vitest';
import { payRunPeople, payRunPeopleText } from './pay-run-people';

const item = (gross: number, extra = {}) => ({ gross_pay: gross, net_pay: gross, check_number: null, payroll_included: true, ...extra });

it('counts the people who are paid, and says apart who has a row with no pay', () => {
  const items = [item(500), item(300), item(0)];
  expect(payRunPeople(items)).toEqual({ paid: 2, noPay: 1 });
  expect(payRunPeopleText(items)).toBe('2 people paid · 1 with no pay');
  expect(payRunPeopleText([item(500)])).toBe('1 person paid');
});

it('follows the server on who gets a paycheck, and leaves out rows kept only as a record', () => {
  expect(payRunPeople([item(0, { earnings_statement_eligible: true }), item(500, { payroll_included: false }), item(0, { check_number: '1001' })])).toEqual({ paid: 2, noPay: 1 });
});
