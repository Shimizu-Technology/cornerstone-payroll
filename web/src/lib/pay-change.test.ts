import { expect, it } from 'vitest';
import { differingOpenPayroll, nextPayrollRateText, openPayrollRateText, payChangeEffectiveDateErrors, payChangeMissedPayrolls, emptyPayChangeEffectiveDate } from './pay-change';
import type { PayChangeEffectiveDates, PayChangePayroll } from '@/types';

const payroll: PayChangePayroll = {
  id: 12, start_date: '2026-11-16', end_date: '2026-11-29', pay_date: '2026-12-03',
  status: 'calculated', effective_on: '2026-11-16', rate: 10.25, rate_unit: 'per hour', saved_rate: 9.25, saved_rate_unit: 'per hour',
};

it('ignores an open run if the earliest legal effective date is after its end', () => {
  const dates: PayChangeEffectiveDates = {
    today: '2026-11-30', locked_through: '2026-11-29', next_uncommitted_period: '2026-11-30',
    open_payrolls: [{ ...payroll, effective_on: '2026-11-30' }],
  };
  expect(payChangeMissedPayrolls(dates, dates.today)).toEqual([]);
});

it('requires acknowledgement by the opaque key for client warnings', () => {
  const dates: PayChangeEffectiveDates = {
    today: '2026-11-30', locked_through: null, next_uncommitted_period: '2026-11-16',
    open_payroll_warnings: [{ ...payroll, id: null, status: 'open payroll', acknowledgement_key: 'opaque' }],
  };
  const value = { ...emptyPayChangeEffectiveDate(), timing: 'today' as const };
  const validation = { basisChanged: false, canCorrect: false, requireReason: false };
  expect(payChangeEffectiveDateErrors(value, dates, validation)).toHaveProperty('compensation_effective_on');
  expect(payChangeEffectiveDateErrors({ ...value, acknowledgedPayrollIds: ['opaque'] }, dates, validation)).toEqual({});
});

it('distinguishes saved stale rates from unchanged checks and supplies units', () => {
  expect(openPayrollRateText({ ...payroll, recalculation_required: true }))
    .toBe('Saved $9.25 per hour — recalculate for $10.25 per hour');
  expect(openPayrollRateText({ ...payroll, rate: 9.25 })).toBe('This payroll uses $9.25 per hour');
  expect(openPayrollRateText({ ...payroll, rate: 52000, rate_unit: 'annual salary', recalculation_required: true }))
    .toBe('Saved $9.25 per hour — recalculate for $52,000.00 annual salary');
  expect(openPayrollRateText({ ...payroll, saved_rate: undefined, recalculation_required: true }))
    .toBe('Recalculate this payroll for $10.25 per hour');
});

it('finds an open payroll with the same amount and a different unit', () => {
  expect(differingOpenPayroll({
    today: '2026-11-30', locked_through: null, next_uncommitted_period: '2026-11-16',
    current_rate: 9.25, current_rate_unit: 'per pay period', open_payrolls: [payroll],
  })).toEqual(payroll);
});

it.each([[52000, 'annual salary'], [25, 'per hour']])('does not flag an unchanged draft with a saved rate of %s %s', (rate, unit) => {
  expect(differingOpenPayroll({
    today: '2026-11-30', locked_through: null, next_uncommitted_period: '2026-11-16',
    current_rate: rate, current_rate_unit: unit,
    open_payrolls: [{ ...payroll, status: 'draft', rate, rate_unit: unit, saved_rate: rate, saved_rate_unit: unit }],
  })).toBeUndefined();
});

it('describes variable salary for stale payrolls and upcoming changes', () => {
  expect(openPayrollRateText({ ...payroll, rate: undefined, rate_unit: undefined, recalculation_required: true, variable_salary: true }))
    .toBe('Saved $9.25 per hour — recalculate. Salary is set each pay period');
  expect(nextPayrollRateText({
    old_rate: 9.25, old_rate_unit: 'per hour', rate: null, variable_salary: true, effective_on: '2026-11-30',
  })).toBe('Salary is set each pay period starting Nov 30');
});
