import { readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';
import { highHoursMessage, hoursTextMessage, isHoursNumber, roundHours, tooManyHoursMessage, type PaidHours } from './periodHours';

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
    questions: { name: string; hours: PaidHours; already: PaidHours | null; start_date: string | null; end_date: string | null; question: string | null }[];
    hours_text: { name: string; hours_text: unknown; message: string | null }[];
  };

  it.each(contract.cases.map(row => [row.name, row] as const))('%s', (_name, row) => {
    expect(tooManyHoursMessage(row.hours, row.already, row.start_date, row.end_date)).toBe(row.message);
  });

  it.each(contract.questions.map(row => [row.name, row] as const))('asks: %s', (_name, row) => {
    expect(highHoursMessage(row.hours, row.already, row.start_date, row.end_date)).toBe(row.question);
  });

  it.each(contract.hours_text.map(row => [row.name, row] as const))('reads text: %s', (_name, row) => {
    expect(isHoursNumber(row.hours_text) ? null : hoursTextMessage(row.hours_text)).toBe(row.message);
  });
});

describe('hours round to hundredths, half up, as the server saves them', () => {
  it.each([[80.125, 80.13], [80.124, 80.12], [1.005, 1.01], [0.125, 0.13], [80, 80], [-5.125, -5.13], [-0.001, 0]])('%s becomes %s', (typed, saved) => {
    expect(roundHours(typed)).toBe(saved);
  });
});

it('keeps an absurdly large number as typed, so the limit refuses it', () => {
  expect(roundHours(1e19)).toBe(1e19);
  expect(tooManyHoursMessage({ hours_worked: roundHours(1e19) }, null, ...dates)).toContain('too many for one paycheck');
});

describe('high but possible hours ask for a second look, scaled to the period', () => {
  it.each([
    ['a week', '2026-12-21', '2026-12-27', 84, '84.5 hours in 7 days is more than 12 hours a day.'],
    ['two weeks', '2026-12-14', '2026-12-27', 168, '168.5 hours in 14 days is more than 12 hours a day.'],
    ['half a month', '2026-12-16', '2026-12-31', 192, '192.5 hours in 16 days is more than 12 hours a day.'],
    ['a one-day bonus run', '2026-12-24', '2026-12-24', 12, '12.5 hours in one day is more than 12 hours a day.'],
  ])('%s: up to the most is quiet, more asks', (_period, start, end, most, message) => {
    expect(highHoursMessage({ hours_worked: most }, null, start, end)).toBeNull();
    expect(highHoursMessage({ hours_worked: most - 0.5, overtime_hours: 1 }, null, start, end)).toBe(message);
    expect(tooManyHoursMessage({ hours_worked: most + 0.5 }, null, start, end)).toBeNull();
  });

  it('says plainly when the hours are more than the dates hold, under the 336 floor', () => {
    expect(highHoursMessage({ hours_worked: 200 }, null, '2026-12-21', '2026-12-27')).toBe('200 hours is more than the 168 hours in these 7 days. Only continue if this pays missed hours from before.');
    expect(tooManyHoursMessage({ hours_worked: 200 }, null, '2026-12-21', '2026-12-27')).toBeNull();
  });

  it('asks about the practice payroll\'s 200 + 6, refuses its 400 instead of asking', () => {
    expect(highHoursMessage({ hours_worked: 200, overtime_hours: 6 }, { hours_worked: 80, overtime_hours: 6 }, ...dates)).toBe('206 hours in 14 days is more than 12 hours a day.');
    expect(highHoursMessage({ hours_worked: 400, overtime_hours: 6 }, { hours_worked: 80, overtime_hours: 6 }, ...dates)).toBeNull();
    expect(tooManyHoursMessage({ hours_worked: 400, overtime_hours: 6 }, { hours_worked: 80, overtime_hours: 6 }, ...dates)).toContain('406 hours');
  });

  it('never asks again about hours the paycheck already has, or when the dates are missing', () => {
    expect(highHoursMessage({ hours_worked: 200 }, { hours_worked: 200 }, ...dates)).toBeNull();
    expect(highHoursMessage({ hours_worked: 200 }, null)).toBeNull();
    expect(highHoursMessage({ pto_hours: 400 }, null, ...dates)).toBeNull();
  });
});
