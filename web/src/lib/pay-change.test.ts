import { expect, it } from 'vitest';
import { openPayrollRateText, payChangeEffectiveDateErrors, payChangeMissedPayrolls, payRateUnit, emptyPayChangeEffectiveDate } from './pay-change';
import type { PayChangeEffectiveDates, PayChangePayroll } from '@/types';

const payroll: PayChangePayroll = {
  id: 12, start_date: '2026-11-16', end_date: '2026-11-29', pay_date: '2026-12-03',
  status: 'calculated', effective_on: '2026-11-16', rate: 10.25, saved_rate: 9.25,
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
  expect(openPayrollRateText({ ...payroll, recalculation_required: true }, 'per hour'))
    .toBe('Saved $9.25 per hour — recalculate for $10.25 per hour');
  expect(openPayrollRateText({ ...payroll, rate: 9.25 }, 'per hour')).toBe('This payroll uses $9.25 per hour');
  expect(payRateUnit({ employment_type: 'salary', salary_type: 'annual' })).toBe('annual salary');
  expect(payRateUnit({ employment_type: 'salary', salary_type: 'per_period' })).toBe('per pay period');
});
