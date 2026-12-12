import { describe, expect, it } from 'vitest';
import { addRates, dollars, fileSize } from './labels';

describe('certified payroll labels', () => {
  it('adds a basic and a fringe rate to at least cents without floating-point drift', () => {
    expect(addRates('17.48', '1.25')).toBe('18.73');
    expect(addRates('11.45', '0.00')).toBe('11.45');
    expect(addRates('11.1', '0.2')).toBe('11.30');
    expect(addRates('17.4825', '1.25')).toBe('18.7325');
    expect(addRates('17.485', '1.25')).toBe('18.735');
    expect(addRates('16', '1')).toBe('17.00');
    expect(addRates('0.07', '0.01')).toBe('0.08');
  });

  it('shows dollars and file sizes plainly', () => {
    expect(dollars('11.45')).toBe('$11.45');
    expect(dollars(null)).toBe('—');
    expect(fileSize(512)).toBe('512 B');
    expect(fileSize(20480)).toBe('20 KB');
    expect(fileSize(3 * 1024 * 1024)).toBe('3.0 MB');
  });
});
