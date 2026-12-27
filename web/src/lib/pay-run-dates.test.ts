import { describe, expect, it } from 'vitest';
import { payRunDateError } from './pay-run-dates';

describe('payRunDateError', () => {
  it('accepts a one-day bonus, commission or off-cycle tips run', () => {
    expect(payRunDateError('bonus', '2026-12-24', '2026-12-24')).toBeNull();
    expect(payRunDateError('commission', '2026-12-24', '2026-12-24')).toBeNull();
    expect(payRunDateError('off_cycle_tips', '2026-12-24', '2026-12-24')).toBeNull();
  });

  it('still needs more than one day for regular, final and adjustment runs', () => {
    for (const purpose of ['regular', 'final', 'adjustment'] as const) {
      expect(payRunDateError(purpose, '2026-12-24', '2026-12-24')).toMatch(/Only a bonus, commission or off-cycle tips run can be a single day/);
    }
    expect(payRunDateError('regular', '2026-12-14', '2026-12-27')).toBeNull();
  });

  it('leaves a one-day correction to the server, which knows the run it corrects', () => {
    expect(payRunDateError('correction', '2026-12-24', '2026-12-24')).toBeNull();
    expect(payRunDateError('regular', '2026-12-24', '2026-12-24', true)).toBeNull();
  });

  it('never accepts an end before the start', () => {
    expect(payRunDateError('bonus', '2026-12-24', '2026-12-23')).toBe('End date must be on or after the start date.');
  });
});
