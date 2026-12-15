import { describe, expect, it, vi } from 'vitest';
import api from './api';
import { timekeepingPolicySettingsApi } from './timekeeping-policy-settings';

vi.mock('./api', () => ({
  default: {
    get: vi.fn(),
    put: vi.fn(),
    post: vi.fn(),
    patch: vi.fn(),
  },
}));

describe('timekeepingPolicySettingsApi.recordWordingApproval', () => {
  it('sends expected_wording_revision when recording approval and omits it when withdrawing', async () => {
    vi.mocked(api.post).mockResolvedValueOnce({} as never);
    await timekeepingPolicySettingsApi.recordWordingApproval(
      { approved: true, note: 'Confirmed by phone', expectedVersion: 2, expectedWordingRevision: 'revision-6' },
      9,
    );
    expect(api.post).toHaveBeenLastCalledWith(
      '/admin/timekeeping_policy_settings/wording_approval',
      {
        approved: true,
        note: 'Confirmed by phone',
        expected_version: 2,
        expected_wording_revision: 'revision-6',
      },
      { companyId: 9 },
    );

    vi.mocked(api.post).mockResolvedValueOnce({} as never);
    await timekeepingPolicySettingsApi.recordWordingApproval(
      { approved: false, expectedVersion: 3 },
      9,
    );
    expect(api.post).toHaveBeenLastCalledWith(
      '/admin/timekeeping_policy_settings/wording_approval',
      {
        approved: false,
        note: undefined,
        expected_version: 3,
      },
      { companyId: 9 },
    );
  });
});
