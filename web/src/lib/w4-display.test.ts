import { describe, expect, it } from 'vitest';
import { w4ReviewFlags, w4ReviewUrgency } from './w4-display';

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

describe('w4ReviewUrgency', () => {
  const row = (pay_date: string | null, attention = true) => ({ attention, due_on: '2027-01-02', apply_by: pay_date ? { pay_date } : null });

  it('reads as information 13 days before the apply-by payroll', () => {
    expect(w4ReviewUrgency(row('2027-01-05'), '2026-12-23')).toEqual({ label: 'Due with the next payroll', variant: 'info' });
  });

  it('turns red within 7 days of the apply-by date, and says overdue after it', () => {
    expect(w4ReviewUrgency(row('2027-01-05'), '2026-12-28')).toEqual({ label: 'Due with the next payroll', variant: 'info' });
    expect(w4ReviewUrgency(row('2027-01-05'), '2026-12-29')).toEqual({ label: 'Review due', variant: 'danger' });
    expect(w4ReviewUrgency(row('2027-01-05'), '2027-01-05')).toEqual({ label: 'Review due', variant: 'danger' });
    expect(w4ReviewUrgency(row('2027-01-05'), '2027-01-06')).toEqual({ label: 'Review overdue', variant: 'danger' });
  });

  it('uses the due date when no payroll is known, and shows nothing without attention', () => {
    expect(w4ReviewUrgency(row(null), '2026-12-30')).toEqual({ label: 'Review due', variant: 'danger' });
    expect(w4ReviewUrgency(row('2027-01-05', false), '2027-01-06')).toBeNull();
  });
});
