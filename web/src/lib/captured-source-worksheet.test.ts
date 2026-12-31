import { readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';
import type { PayrollItem, PayrollItemWageRateHours } from '@/types';
import { capturedSourceContext, capturedSourceHoursLocked, worksheetHoursCheck, worksheetHoursInvalid, worksheetHoursKey, worksheetPayBasisHold } from './captured-source-worksheet';

const bucket = (hours: number, kind: string): PayrollItemWageRateHours => ({
  source_bucket_key: kind, employee_wage_rate_id: 1, label: 'Regular', rate: 25,
  regular_hours: hours, overtime_hours: 0, holiday_hours: 0, pto_hours: 0,
  source_lines: [{ source_time_entry_id: kind, line_key: 'REG', source_time_entry_version: 1,
    source_kind: kind, original_work_date: '2026-10-10', total_hours: hours, regular_hours: hours, overtime_hours: 0 }],
});
const rates = [bucket(6, 'current'), bucket(-1, 'correction')];
const item = { import_source: 'time_tracking:custom:1:BATCH', hours_worked: 5, overtime_hours: 0, wage_rate_hours: rates } as PayrollItem;
const entry = { regular: 5, overtime: 0, wage_rates: rates };

describe('captured Source worksheet validation', () => {
  it('allows only unchanged captured signed buckets with bounded nonnegative net hours', () => {
    expect(worksheetHoursInvalid(entry, item)).toBe(false);
    expect(capturedSourceHoursLocked(item)).toBe(true);
    expect(worksheetHoursInvalid(entry, { ...item, import_source: null } as unknown as PayrollItem)).toBe(true);
    expect(worksheetHoursInvalid(entry, { ...item, timekeeping_source: 'correction_reference', import_source: undefined })).toBe(true);
  });

  it.each(['rate', 'hours', 'line', 'key', 'missing proof'])('does not exempt changed or incomplete %s evidence', change => {
    const changed = structuredClone(rates);
    if (change === 'rate') changed[1].rate = 99;
    if (change === 'hours') changed[1].regular_hours = -2;
    if (change === 'line') changed[1].source_lines![0].source_time_entry_version = 2;
    if (change === 'key') changed[1].source_bucket_key = 'other';
    if (change === 'missing proof') changed[1].source_lines = [];
    expect(worksheetHoursInvalid({ ...entry, wage_rates: changed }, item)).toBe(true);
  });

  it('rejects negative typed hours and leaves the size of the hours to the period check', () => {
    expect(worksheetHoursInvalid({ regular: -1, overtime: 0 }, undefined)).toBe(true);
    expect(worksheetHoursInvalid({ regular: 1, overtime: 0, wage_rates: [bucket(-201, 'correction')] }, undefined)).toBe(true);
    expect(worksheetHoursInvalid({ regular: 400, overtime: 0 }, undefined)).toBe(false);
  });

  it('labels only recorded work kind/date context, without inventing missing context', () => {
    expect(capturedSourceContext(rates[1])).toBe('Correction · Oct 10, 2026');
    expect(capturedSourceContext({ ...rates[0], source_lines: undefined })).toBeNull();
  });

  it('holds recorded imported basis mismatch and legacy missing earning evidence without inventing current rates', () => {
    const retained = { ...item, employment_type: 'hourly' } as PayrollItem;
    expect(worksheetPayBasisHold(retained, { employment_type: 'salary' } as import('@/types').Employee)?.reason).toContain('differs');
    expect(worksheetPayBasisHold({ ...retained, wage_rate_hours: [] })?.reason).toContain('evidence is unavailable');
    expect(worksheetPayBasisHold(retained, { employment_type: 'hourly' } as import('@/types').Employee)).toBeNull();
    const serverHold = { reason: 'Retained frequency requires review.' };
    expect(worksheetPayBasisHold({ ...retained, correction_pay_basis_hold: serverHold })).toBe(serverHold);
  });
});

describe('worksheet hours check (the rule the server refuses with)', () => {
  const start = '2026-12-14';
  const end = '2026-12-27';
  const saved = { employee_id: 30, hours_worked: 80, overtime_hours: 6, holiday_hours: 0, pto_hours: 0 } as PayrollItem;
  const job = (label: string, regular: number, overtime = 0): PayrollItemWageRateHours => ({ employee_wage_rate_id: label.length, label, rate: 15,
    regular_hours: regular, overtime_hours: overtime, holiday_hours: 0, pto_hours: 0, is_primary: label === 'Kitchen', active: true });

  it('refuses 400 regular hours, never treating it as 200', () => {
    expect(worksheetHoursCheck({ regular: 400, overtime: 6 }, saved, start, end))
      .toEqual({ problem: '406 hours is too many for one paycheck. Check the regular, overtime and holiday hours.', warning: null });
  });

  it('refuses regular and overtime that are each possible but add up to too many', () => {
    expect(worksheetHoursCheck({ regular: 200, overtime: 140 }, saved, start, end).problem).toBe('340 hours is too many for one paycheck. Check the regular, overtime and holiday hours.');
  });

  it('refuses too many hours in one job\'s rate bucket, adding up every job', () => {
    const rates = [job('Kitchen', 300), job('Bar', 100)];
    expect(worksheetHoursCheck({ regular: 400, overtime: 0, wage_rates: rates }, saved, start, end).problem).toBe('400 hours is too many for one paycheck. Check the regular, overtime and holiday hours.');
  });

  it('counts the paycheck\'s saved holiday hours with the typed hours', () => {
    expect(worksheetHoursCheck({ regular: 300, overtime: 0 }, { ...saved, holiday_hours: 40 }, start, end).problem).toContain('340 hours');
  });

  it('asks about high but possible hours and lets usual hours through untouched', () => {
    expect(worksheetHoursCheck({ regular: 200, overtime: 6 }, saved, start, end)).toEqual({ problem: null, warning: '206 hours in 14 days is more than 12 hours a day.' });
    expect(worksheetHoursCheck({ regular: 81, overtime: 6 }, saved, start, end)).toEqual({ problem: null, warning: null });
  });

  it('asks before hours on a time-off job join the client’s paid time off, and only when they go up', () => {
    const rates = (vacation: number) => [{ ...job('Kitchen', 40), pto_hours: 8 }, job('Vacation', vacation)];
    const client = { ...saved, hours_worked: 40, overtime_hours: 0, pto_hours: 8, wage_rate_hours: rates(0),
      client_paid_time_off: { hours: '8', jobs: [{ employee_wage_rate_id: 'Vacation'.length, label: 'Vacation' }] } };
    const check = (vacation: number, item: PayrollItem = client) => worksheetHoursCheck({ regular: 40 + vacation, overtime: 0, wage_rates: rates(vacation) }, item, start, end);
    expect(check(30)).toEqual({ problem: null, warning: 'This paycheck already has 8 hours of paid time off from the client. 30 hours on the Vacation job would be paid too. Only continue if both are owed.', timeOff: 8 });
    const named = (label: string, hours: number) => [...rates(0), { ...job(label, hours), employee_wage_rate_id: null }] as typeof client.wage_rate_hours;
    const old = { ...client, wage_rate_hours: named('Holiday', 0), client_paid_time_off: { hours: '8', jobs: [{ employee_wage_rate_id: null, label: 'Holiday' }] } } as PayrollItem;
    expect(worksheetHoursCheck({ regular: 44, overtime: 0, wage_rates: named('Holiday', 4) }, old, start, end).warning).toContain('4 hours on the Holiday job would be paid too.');
    expect(worksheetHoursCheck({ regular: 44, overtime: 0, wage_rates: named('Catering', 4) }, old, start, end).warning).toBeNull();
    expect(check(0).warning).toBeNull();
    expect(check(30, { ...client, wage_rate_hours: rates(30) }).warning).toBeNull();
    expect(check(30, { ...client, client_paid_time_off: null }).warning).toBeNull();
  });

  it('refuses hours typed as text, never reading them as 0 or as 400', () => {
    const text = { regular: 0, overtime: 0, wage_rates: [{ ...job('Kitchen', 0), regular_hours: '400 hours' as unknown as number }] };
    expect(worksheetHoursCheck(text, saved, start, end)).toEqual({ problem: '\u201C400 hours\u201D isn\'t a number of hours. Type only the number, like 40.', warning: null });
  });

  it('refuses hours below zero', () => {
    expect(worksheetHoursCheck({ regular: -5, overtime: 0 }, saved, start, end).problem).toBe('Hours can\'t be below zero. Enter 0 or more.');
  });

  it('says plainly when the hours are more than the dates hold', () => {
    expect(worksheetHoursCheck({ regular: 200, overtime: 0 }, saved, '2026-12-21', '2026-12-27').warning)
      .toBe('200 hours is more than the 168 hours in these 7 days. Only continue if this pays missed hours from before.');
  });

  it('keys a confirmation to the exact hours and split, job by job', () => {
    expect(worksheetHoursKey({ regular: 200, overtime: 6 })).toBe(worksheetHoursKey({ regular: 200.00001, overtime: 6 }));
    expect(worksheetHoursKey({ regular: 200, overtime: 6 })).not.toBe(worksheetHoursKey({ regular: 199, overtime: 7 }));
    const split = (kitchen: number, bar: number) => ({ regular: 200, overtime: 0, wage_rates: [job('Kitchen', kitchen), job('Bar', bar)] });
    expect(worksheetHoursKey(split(150, 50))).not.toBe(worksheetHoursKey(split(50, 150)));
    expect(worksheetHoursKey(split(150, 50), 8)).not.toBe(worksheetHoursKey(split(150, 50)));
  });

  it('leaves correction paychecks and unchanged captured corrections alone', () => {
    expect(worksheetHoursCheck({ regular: 9080, overtime: 0 }, { ...saved, correction_for_payroll_item_id: 9 }, start, end)).toEqual({ problem: null, warning: null });
    expect(worksheetHoursCheck(entry, item, start, end)).toEqual({ problem: null, warning: null });
  });

  it('lets a correction paycheck take hours back, but still refuses text there', () => {
    const correction = { ...saved, correction_for_payroll_item_id: 9 };
    expect(worksheetHoursCheck({ regular: -8, overtime: 0 }, correction, start, end)).toEqual({ problem: null, warning: null });
    expect(worksheetHoursCheck({ regular: 0, overtime: 0, wage_rates: [{ ...job('Kitchen', 0), regular_hours: -8 }] }, correction, start, end)).toEqual({ problem: null, warning: null });
    expect(worksheetHoursCheck({ regular: '8 hours' as unknown as number, overtime: 0 }, correction, start, end).problem).toBe('\u201C8 hours\u201D isn\'t a number of hours. Type only the number, like 40.');
  });
});

describe('a confirmation covers the same hours as on the server (docs/contracts/fixtures/period_hours_limit.v1.json)', () => {
  const contract = JSON.parse(readFileSync(path.resolve(__dirname, '../../../docs/contracts/fixtures/period_hours_limit.v1.json'), 'utf8')) as {
    confirmations: { name: string; confirmed: Parameters<typeof worksheetHoursKey>[0]; sent: Parameters<typeof worksheetHoursKey>[0]; covers: boolean }[];
  };

  it.each(contract.confirmations.map(row => [row.name, row] as const))('%s', (_name, row) => {
    expect(worksheetHoursKey(row.confirmed) === worksheetHoursKey(row.sent)).toBe(row.covers);
  });
});
