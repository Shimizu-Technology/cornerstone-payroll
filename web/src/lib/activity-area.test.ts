import { describe, expect, it } from 'vitest';
import { formatRelativeAge, resolveActivityArea } from './activity-area';

describe('resolveActivityArea', () => {
  it('maps known staff and client routes to privacy-safe area keys without query strings', () => {
    expect(resolveActivityArea('/companies/12/employees?search=123-45-6789#top')).toEqual({
      area: 'employees',
      payPeriodId: null,
    });
    expect(resolveActivityArea('/app', false)).toEqual({ area: 'dashboard', payPeriodId: null });
    expect(resolveActivityArea('/app', true)).toEqual({ area: 'client_portal_home', payPeriodId: null });
    expect(resolveActivityArea('/settings/activity')).toEqual({ area: 'admin_activity', payPeriodId: null });
  });

  it('extracts numeric payPeriodId only for pay-run routes', () => {
    expect(resolveActivityArea('/companies/7/pay-runs/42/review?tab=hours')).toEqual({
      area: 'pay_run_detail',
      payPeriodId: 42,
    });
    expect(resolveActivityArea('/companies/7/pay-runs/42/payroll-items/99')).toEqual({
      area: 'payroll_item_detail',
      payPeriodId: 42,
    });
    expect(resolveActivityArea('/companies/7/employees/42')).toEqual({
      area: 'employee_detail',
      payPeriodId: null,
    });
  });

  it('falls back to other for unknown paths', () => {
    expect(resolveActivityArea('/nonexistent/secret-value')).toEqual({ area: 'other', payPeriodId: null });
  });
});

describe('formatRelativeAge', () => {
  const now = Date.parse('2026-11-30T12:30:00Z');

  it('formats recent ages cleanly', () => {
    expect(formatRelativeAge('2026-11-30T12:29:40Z', now)).toBe('Just now');
    expect(formatRelativeAge('2026-11-30T12:22:00Z', now)).toBe('8m ago');
    expect(formatRelativeAge('2026-11-30T09:30:00Z', now)).toBe('3h ago');
    expect(formatRelativeAge('2026-11-28T12:30:00Z', now)).toBe('2d ago');
    expect(formatRelativeAge(null, now)).toBe('Unknown');
  });
});
