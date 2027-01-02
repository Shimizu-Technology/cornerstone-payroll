// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';

vi.mock('@/support/practice', async (original) => ({
  ...await original<typeof import('@/support/practice')>(), practicePass: `practice_${'a'.repeat(43)}`,
}));
import { fetchWithFeedback, getApiBaseUrl } from './api';

describe('requests from a practice tab', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('go to the API with no cookies, cache or redirects, and may change things', async () => {
    const fetchMock = vi.fn<typeof fetch>(async () => Response.json({}));
    vi.stubGlobal('fetch', fetchMock);
    await fetchWithFeedback(`${getApiBaseUrl()}/client/departments`, {
      method: 'POST', cache: 'default', credentials: 'include', redirect: 'follow', headers: { Authorization: 'Bearer pass' },
    });
    expect(fetchMock.mock.calls[0][1]).toMatchObject({
      method: 'POST', cache: 'no-store', credentials: 'omit', redirect: 'error', headers: { Authorization: 'Bearer pass' },
    });
  });

  it('never carry the pass to another address', async () => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    for (const address of ['https://files.example.test/report.pdf', `${new URL(getApiBaseUrl(), window.location.origin).origin}/elsewhere`]) {
      await expect(fetchWithFeedback(address, { headers: { Authorization: 'Bearer pass' } })).rejects.toMatchObject({ status: 403 });
    }
    expect(fetchMock).not.toHaveBeenCalled();
  });
});
