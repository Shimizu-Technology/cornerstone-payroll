// @vitest-environment jsdom

import { afterEach, describe, expect, it, vi } from 'vitest';
import api, { ApiError } from '@/services/api';
import { getRemittanceEstimates, type RemittanceEstimates } from '@/services/remittance-estimates';

afterEach(() => {
  vi.restoreAllMocks();
});

describe('getRemittanceEstimates', () => {
  const payload: RemittanceEstimates = {
    schema_version: 'remittance_estimate.v1',
    rows: [],
    coverage: { total: 0, covered: 0, reversed_only: 0, no_liability_expected: 0, missing: 0 },
    uncovered_deductions: [],
    pagination: { page: 1, next_page: null },
  };

  it('returns remittance estimates from the endpoint', async () => {
    const getSpy = vi.spyOn(api, 'get').mockResolvedValue({ remittance_estimates: payload });
    const controller = new AbortController();

    const result = await getRemittanceEstimates(7, controller.signal, 1);

    expect(result).toEqual(payload);
    expect(getSpy).toHaveBeenCalledWith(
      '/admin/payroll_liability_center/estimates',
      { page: 1 },
      { companyId: 7, signal: controller.signal, notifyMaintenance: false },
    );
  });

  it('rethrows a real 404 error instead of swallowing it', async () => {
    vi.spyOn(api, 'get').mockRejectedValue(new ApiError('Not found', 404));
    const controller = new AbortController();

    await expect(getRemittanceEstimates(7, controller.signal, 1)).rejects.toMatchObject({
      name: 'ApiError',
      status: 404,
    });
  });
});
