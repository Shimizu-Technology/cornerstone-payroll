// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { trackedFetch } from '@/lib/tracked-fetch';
import { sendDownloadRequest } from '@/services/step-up-download';

vi.mock('@/lib/tracked-fetch', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/lib/tracked-fetch')>(),
  trackedFetch: vi.fn(),
}));

describe('sendDownloadRequest', () => {
  afterEach(() => vi.mocked(trackedFetch).mockReset());

  it('sends a full-copy reason in the POST body, never in the URL', async () => {
    vi.mocked(trackedFetch).mockResolvedValue(new Response('%PDF'));
    const path = '/client/employees/6/signed_form_uploads/91/download';

    await sendDownloadRequest('token', 7, path, { method: 'POST', body: { reason: 'Checking the signature' } });

    const [url, init] = vi.mocked(trackedFetch).mock.calls[0];
    expect(String(url)).toMatch(new RegExp(`${path}$`));
    expect(String(url)).not.toContain('reason');
    expect(init).toMatchObject({
      method: 'POST',
      body: JSON.stringify({ reason: 'Checking the signature' }),
      headers: { Authorization: 'Bearer token', 'X-Company-Id': '7', 'Content-Type': 'application/json' },
    });
  });

  it('sends a plain GET with no body or query string', async () => {
    vi.mocked(trackedFetch).mockResolvedValue(new Response('%PDF'));
    const path = '/client/employees/6/signed_form_uploads/91/download';

    await sendDownloadRequest('', 7, path, { method: 'GET' });

    const [url, init] = vi.mocked(trackedFetch).mock.calls[0];
    expect(String(url)).toMatch(new RegExp(`${path}$`));
    expect(init).toMatchObject({ method: 'GET', body: undefined });
  });
});
