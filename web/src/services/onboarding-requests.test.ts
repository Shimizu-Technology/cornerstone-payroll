// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import api from '@/services/api';
import { loadOnboardingPermissions, NO_ONBOARDING_PERMISSIONS } from './onboarding-requests';

afterEach(() => vi.restoreAllMocks());

describe('loadOnboardingPermissions', () => {
  it('reads "not available" from a 200 answer while the company has W-9 requests off', async () => {
    const get = vi.spyOn(api, 'get').mockResolvedValue({ data: { ...NO_ONBOARDING_PERMISSIONS }, available: false });
    await expect(loadOnboardingPermissions(7, 'staff')).resolves.toBeNull();
    expect(get).toHaveBeenCalledWith('/admin/onboarding_permissions', undefined, { companyId: 7, signal: undefined });
  });

  it('returns the permissions while W-9 requests are on', async () => {
    vi.spyOn(api, 'get').mockResolvedValue({ data: { ...NO_ONBOARDING_PERMISSIONS, add_contractor: true }, available: true });
    await expect(loadOnboardingPermissions(7, 'client')).resolves.toEqual({ ...NO_ONBOARDING_PERMISSIONS, add_contractor: true });
  });

  it('still treats a failed call as not available', async () => {
    vi.spyOn(api, 'get').mockRejectedValue(new Error('Not found'));
    await expect(loadOnboardingPermissions(7, 'client')).resolves.toBeNull();
  });
});
