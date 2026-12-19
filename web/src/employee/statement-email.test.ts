import { describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, type EmployeeApi } from './api';
import { emailOwnStatement, statementEmailProblem } from './statement-email';

describe('email a pay stub to yourself (#880)', () => {
  it('posts only the statement id and reads the blind link facts', async () => {
    const request = vi.fn().mockResolvedValue({ link: { pay_date: '2026-11-27', max_uses: 3, expires_at: '2026-12-10T23:00:00Z' } });
    const sent = await emailOwnStatement({ request } as unknown as EmployeeApi, '11', '501');
    expect(request).toHaveBeenCalledWith('/employee/statement_email', { linkId: '11', method: 'POST', body: { statement_id: '501' } });
    expect(sent).toEqual({ payDate: '2026-11-27', maxUses: 3, expiresAt: '2026-12-10T23:00:00Z' });
    await expect(emailOwnStatement({ request: vi.fn().mockResolvedValue({}) } as unknown as EmployeeApi, '11', '501')).rejects.toThrow();
  });

  it('turns each refusal into one plain line', () => {
    expect(statementEmailProblem(new EmployeeApiError('invalid', 422))).toBe('Add and confirm your email in My info first.');
    expect(statementEmailProblem(new EmployeeApiError('rate_limited', 429))).toMatch(/Try again tomorrow/);
    expect(statementEmailProblem(new EmployeeApiError('resource_not_found', 404))).toMatch(/Download it instead/);
    expect(statementEmailProblem(new Error('boom'))).toBe("Couldn't send the email. Try again.");
  });
});
