import { describe, expect, it } from 'vitest';
import { w4ReviewFlags } from './w4-display';

describe('w4ReviewFlags', () => {
  it('keeps the server flags when no payroll is selected', () => {
    expect(w4ReviewFlags(['Locked by tax agency', 'Exempt'])).toEqual(['Locked by tax agency', 'Exempt']);
  });

  it('drops the lock-in badge when the selected payroll is after a release', () => {
    expect(w4ReviewFlags(['Locked by tax agency', 'Exempt'], false)).toEqual(['Exempt']);
  });

  it('adds the lock-in badge when the selected payroll is inside a lock-in', () => {
    expect(w4ReviewFlags(['Exempt'], true)).toEqual(['Locked by tax agency', 'Exempt']);
  });
});
