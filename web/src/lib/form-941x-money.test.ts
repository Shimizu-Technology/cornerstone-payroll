import { describe, expect, it } from 'vitest';
import { formatForm941xMoney } from './form-941x-money';

describe('formatForm941xMoney', () => {
  it('formats large decimal strings exactly', () => {
    expect(formatForm941xMoney('999999999999.99')).toBe('$999,999,999,999.99');
    expect(formatForm941xMoney('9007199254740993.01')).toBe('$9,007,199,254,740,993.01');
  });

  it('pads cents, keeps the sign, and never shows negative zero', () => {
    expect(formatForm941xMoney('-12.4')).toBe('-$12.40');
    expect(formatForm941xMoney('-0.00')).toBe('$0.00');
    expect(formatForm941xMoney(null)).toBe('$0.00');
  });
});
