import { afterEach, describe, expect, it, vi } from 'vitest';

vi.mock('@/support/grant', () => ({ SUPPORT_HEADER: 'X-View-As-Grant', supportToken: 'a'.repeat(43) }));

import { ApiError } from '@/services/api';
import { sendPayrollApprovalRequest } from './payroll-approval-api';

describe('sendPayrollApprovalRequest in a support view', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('refuses the write without sending it', async () => {
    const fetchSpy = vi.fn();
    vi.stubGlobal('fetch', fetchSpy);

    const request = sendPayrollApprovalRequest('token', 7, '/admin/companies/7/module_switches', 'PATCH', { key: 'hr.w4_digital' });

    await expect(request).rejects.toBeInstanceOf(ApiError);
    await expect(request).rejects.toMatchObject({ status: 403, message: 'This support session is view only.' });
    expect(fetchSpy).not.toHaveBeenCalled();
  });
});
