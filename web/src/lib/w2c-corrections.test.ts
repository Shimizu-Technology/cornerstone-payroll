import { describe, expect, it } from 'vitest';
import { deltaRows, duplicateBox12Codes, emptyValues, formatCents, formatMoney, isValidSsnInput, parseCents, redactSsnText } from './w2c-corrections';

describe('w2c-corrections helpers', () => {
  it('parses dollars into integer cents without float drift', () => {
    expect(parseCents('0.10')).toBe(10);
    expect(parseCents('1,250.5')).toBe(125050);
    expect(parseCents('$3')).toBe(300);
    expect(parseCents('')).toBe(0);
    expect(parseCents('1.005')).toBeNull();
    expect(parseCents('-1.00')).toBeNull();
    expect(parseCents('abc')).toBeNull();
    expect(parseCents('100,00')).toBeNull();
    expect(parseCents('1,0000')).toBeNull();
    expect(parseCents('1,000.00')).toBe(100000);
  });

  it('redacts SSN-shaped digits in unvalidated text but keeps longer numbers', () => {
    expect(redactSsnText('123-45-6789.pdf')).toBe('[REDACTED].pdf');
    expect(redactSsnText('Original 123 45 6789 copy')).toBe('Original [REDACTED] copy');
    expect(redactSsnText('ACK123456789')).toBe('ACK[REDACTED]');
    expect(redactSsnText('GT-1234567890')).toBe('GT-1234567890');
    expect(redactSsnText(null)).toBe('');
  });

  it('finds duplicate normalized Box 12 codes', () => {
    expect(duplicateBox12Codes(['d', 'D ', 'w', ''])).toEqual(['D']);
    expect(duplicateBox12Codes(['D', 'DD'])).toEqual([]);
  });

  it('formats signed differences and API money strings', () => {
    expect(formatCents(125050)).toBe('$1,250.50');
    expect(formatCents(-500, { signed: true })).toBe('-$5.00');
    expect(formatCents(20, { signed: true })).toBe('+$0.20');
    expect(formatMoney('-100.00', { signed: true })).toBe('-$100.00');
    expect(formatMoney('51000.00')).toBe('$51,000.00');
  });

  it('builds Previously Reported / Correct / Difference rows for changed fields only', () => {
    const before = { ...emptyValues(), first_name: 'Ana', last_name: 'Reyes', social_security_wages: '0.10', box12: { D: '0.20' } };
    const after = {
      ...before,
      last_name: 'Reyes-Cruz',
      social_security_wages: '0.30',
      box12: { D: '0.10', W: '1.00' },
      box13: { ...before.box13, retirement_plan: true },
      box14b: ['101'],
    };
    const rows = deltaRows(before, after);
    expect(rows.map((row) => row.key)).toEqual(['last_name', 'social_security_wages', 'box12:D', 'box12:W', 'box13:retirement_plan', 'box14b']);
    expect(rows.find((row) => row.key === 'social_security_wages')?.difference).toBe('+$0.20');
    expect(rows.find((row) => row.key === 'box12:D')?.difference).toBe('-$0.10');
    expect(deltaRows(before, { ...before, medicare_wages_tips: '1.234' })[0]).toMatchObject({ key: 'medicare_wages_tips', invalid: true });
    expect(deltaRows(before, before)).toEqual([]);
  });

  it('accepts only 9-digit SSN input', () => {
    expect(isValidSsnInput('123-45-6789')).toBe(true);
    expect(isValidSsnInput('123456789')).toBe(true);
    expect(isValidSsnInput('12345678')).toBe(false);
  });
});
