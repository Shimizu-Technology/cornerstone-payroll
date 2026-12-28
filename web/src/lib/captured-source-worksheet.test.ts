import { describe, expect, it } from 'vitest';
import type { PayrollItem, PayrollItemWageRateHours } from '@/types';
import { capturedSourceContext, capturedSourceHoursLocked, worksheetHoursCheck, worksheetHoursInvalid, worksheetPayBasisHold } from './captured-source-worksheet';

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

  it('leaves correction paychecks and unchanged captured corrections alone', () => {
    expect(worksheetHoursCheck({ regular: 9080, overtime: 0 }, { ...saved, correction_for_payroll_item_id: 9 }, start, end)).toEqual({ problem: null, warning: null });
    expect(worksheetHoursCheck(entry, item, start, end)).toEqual({ problem: null, warning: null });
  });
});
