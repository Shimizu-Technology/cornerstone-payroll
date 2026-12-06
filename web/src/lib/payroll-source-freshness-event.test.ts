import { describe, expect, it } from 'vitest';
import { isPayrollReleaseRefusal } from './payroll-source-freshness-event';

describe('isPayrollReleaseRefusal', () => {
  it.each([
    '/api/v1/admin/pay_periods/4/commit',
    '/api/v1/admin/payroll_items/9/check',
    '/api/v1/admin/payroll_items/9/direct_deposit/confirm_payment',
  ])('treats a 422 on %s as a release refusal', (url) => {
    expect(isPayrollReleaseRefusal(url, 422)).toBe(true);
    expect(isPayrollReleaseRefusal(url, 409)).toBe(true);
  });

  it('ignores other statuses and unrelated paths', () => {
    expect(isPayrollReleaseRefusal('/api/v1/admin/payroll_items/9/direct_deposit/confirm_payment', 500)).toBe(false);
    expect(isPayrollReleaseRefusal('/api/v1/admin/payroll_items/9/direct_deposit/other', 422)).toBe(false);
    expect(isPayrollReleaseRefusal('/api/v1/admin/employees/9', 422)).toBe(false);
  });
});
