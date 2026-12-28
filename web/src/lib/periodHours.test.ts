import { readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';
import { tooManyHoursMessage, type PaidHours } from './periodHours';

const dates = ['2026-12-14', '2026-12-27'] as const;

it.each(['hours_worked', 'overtime_hours', 'holiday_hours'] as const)('refuses 9,080 typed into %s', field => {
  expect(tooManyHoursMessage({ [field]: 9080 }, { [field]: 80 }, ...dates)).toBe('9,080 hours is too many for one paycheck. Check the regular, overtime and holiday hours.');
});

it('allows a large PTO payout, not a typo', () => {
  expect(tooManyHoursMessage({ hours_worked: 40, pto_hours: 400 }, null, '2026-12-21', '2026-12-27')).toBeNull();
  expect(tooManyHoursMessage({ pto_hours: 9080 }, { pto_hours: 80 }, ...dates)).toBe('9,080 PTO hours is too many for one paycheck. Check the PTO hours.');
});

it('allows every real amount, including an earlier period paid in a two-day payroll', () => {
  expect(tooManyHoursMessage({ hours_worked: 80, overtime_hours: 10, holiday_hours: 16 }, null, ...dates)).toBeNull();
  expect(tooManyHoursMessage({ hours_worked: 160 }, null, '2026-12-28', '2026-12-29')).toBeNull();
  expect(tooManyHoursMessage({ hours_worked: 400 }, null, '2026-12-01', '2026-12-31')).toBeNull();
});

it('never blocks other corrections to a paycheck that already has more', () => {
  expect(tooManyHoursMessage({ hours_worked: 350 }, { hours_worked: 350 }, ...dates)).toBeNull();
  expect(tooManyHoursMessage({ hours_worked: 340 }, { hours_worked: 350 }, ...dates)).toBeNull();
  expect(tooManyHoursMessage({ hours_worked: 3500 }, { hours_worked: 350 }, ...dates)).toContain('3,500 hours');
});

it('still catches a typo when the dates are missing or wrong', () => {
  expect(tooManyHoursMessage({ hours_worked: 9080 }, null)).toContain('9,080');
  expect(tooManyHoursMessage({ hours_worked: '9080' }, null, '2026-12-27', '2026-12-14')).toContain('9,080');
});

it('is not thrown off by decimals that do not add up exactly', () => {
  expect(tooManyHoursMessage({ hours_worked: 335.8, overtime_hours: 0.1, holiday_hours: 0.1 }, null, ...dates)).toBeNull();
  expect(tooManyHoursMessage({ hours_worked: 340.3 }, { hours_worked: 170.1, overtime_hours: 170.2 }, ...dates)).toBeNull();
});

// The server refuses the same hours (api/app/services/payroll_hours_limit.rb).
describe('the hours limit matches the server (docs/contracts/fixtures/period_hours_limit.v1.json)', () => {
  const contract = JSON.parse(readFileSync(path.resolve(__dirname, '../../../docs/contracts/fixtures/period_hours_limit.v1.json'), 'utf8')) as {
    cases: { name: string; hours: PaidHours; already: PaidHours | null; start_date: string | null; end_date: string | null; message: string | null }[];
  };

  it.each(contract.cases.map(row => [row.name, row] as const))('%s', (_name, row) => {
    expect(tooManyHoursMessage(row.hours, row.already, row.start_date, row.end_date)).toBe(row.message);
  });
});
