import { afterEach, describe, expect, it, vi } from 'vitest';
import api from '@/services/api';
import { selfApprovalApi } from '@/services/timekeeping-self-approval';

vi.mock('@/services/api', () => ({ default: { get: vi.fn() } }));

afterEach(() => vi.resetAllMocks());

describe('selfApprovalApi.workspace', () => {
  it('returns a well-formed workspace', async () => {
    vi.mocked(api.get).mockResolvedValue({ enabled: false, grants: [], candidates: [] });
    await expect(selfApprovalApi.workspace()).resolves.toEqual({ enabled: false, grants: [], candidates: [] });
  });

  it('rejects any other shape, so the card shows a load failure instead of crashing the page', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: [], meta: { current_page: 1 } });
    await expect(selfApprovalApi.workspace()).rejects.toThrow(/unexpected shape/);
  });
});
