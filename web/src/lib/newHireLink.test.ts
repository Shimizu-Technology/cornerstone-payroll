import { describe, expect, it } from 'vitest';
import { findByName, nameMatch, newHireLinkAfterSave } from './newHireLink';

describe('nameMatch', () => {
  it('calls names the same when only spacing, capitals or punctuation differ', () => {
    expect(nameMatch(' paul  sample ', 'Paul Sample')).toBe('same');
    expect(nameMatch('Paul Sample.', 'paul sample')).toBe('same');
  });
  it('calls a middle name or initial apart a maybe, and different people neither', () => {
    expect(nameMatch('Alex M. Cruz', 'Alex Cruz')).toBe('maybe');
    expect(nameMatch('Alex Cruz', 'Alex Maria Cruz')).toBe('maybe');
    expect(nameMatch('Alex Cruz', 'Alex Santos')).toBeNull();
    expect(nameMatch('Alex', 'Alex Cruz')).toBeNull();
    expect(nameMatch('', 'Alex Cruz')).toBeNull();
  });
  it('prefers the exact row over a maybe', () => {
    const rows = [{ name: 'Alex M. Cruz' }, { name: 'alex cruz' }];
    expect(findByName(rows, 'Alex Cruz')).toBe(rows[1]);
    expect(findByName([rows[0]], 'Alex Cruz')).toBe(rows[0]);
  });
});

describe('newHireLinkAfterSave', () => {
  const form = { first_name: ' Paul ', last_name: 'Sample', hire_date: '2026-12-20', employment_type: 'hourly', salary_type: 'annual', pay_rate: 15.5 };
  it('carries a hire waiting for the firm’s approval, with name, hire date and the pay just saved', () => {
    expect(newHireLinkAfterSave({ request_kind: 'create', status: 'pending' }, form))
      .toEqual({ name: 'Paul Sample', hireDate: '2026-12-20', wageUnit: 'hourly', wage: '15.50' });
  });
  it('carries nothing for a W-4 request, an approved hire, or no request', () => {
    expect(newHireLinkAfterSave({ request_kind: 'w4', status: 'pending' }, form)).toBeNull();
    expect(newHireLinkAfterSave({ request_kind: 'create', status: 'approved' }, form)).toBeNull();
    expect(newHireLinkAfterSave(null, form)).toBeNull();
  });
  it('carries a yearly salary, but no wage for a per-paycheck salary or a contractor', () => {
    expect(newHireLinkAfterSave({ request_kind: 'create', status: 'pending' }, { ...form, employment_type: 'salary', pay_rate: 52000 }))
      .toMatchObject({ wageUnit: 'salary', wage: '52000.00' });
    expect(newHireLinkAfterSave({ request_kind: 'create', status: 'pending' }, { ...form, employment_type: 'salary', salary_type: 'per_period', pay_rate: 2000 }))
      .toMatchObject({ wageUnit: 'salary', wage: null });
    expect(newHireLinkAfterSave({ request_kind: 'create', status: 'pending' }, { ...form, employment_type: 'contractor' }))
      .toEqual({ name: 'Paul Sample', hireDate: '2026-12-20' });
  });
});
