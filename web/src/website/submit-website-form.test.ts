// @vitest-environment node
import { afterEach, describe, expect, it, vi } from 'vitest';
import { submitWebsiteForm } from './submit-website-form';

const values = { form_kind: 'contact' as const, name: 'Dana Synthetic', email: 'dana@example.test', message: 'Hello' };

describe('submitWebsiteForm', () => {
  afterEach(() => vi.restoreAllMocks());

  it('posts JSON to the public form endpoint without cookies and reports a stored message', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({ status: 'received', sensitive_data_removed: true }, { status: 201 }));

    await expect(submitWebsiteForm(values, 'https://api.example.test/api/v1')).resolves.toEqual({ kind: 'received', sensitiveDataRemoved: true });
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe('https://api.example.test/api/v1/public/website_forms');
    expect(init).toMatchObject({ method: 'POST', credentials: 'omit' });
    expect(new Headers(init?.headers).get('Authorization')).toBeNull();
    expect(JSON.parse(String(init?.body))).toEqual(values);
  });

  it('returns field errors from a 422', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({ errors: { email: 'Enter an email address like name@example.com.', bad: 3 } }, { status: 422 }));
    await expect(submitWebsiteForm(values)).resolves.toEqual({ kind: 'invalid', errors: { email: 'Enter an email address like name@example.com.' } });
  });

  it('reports a 413 as a message that is too long, not an outage', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({ code: 'website_form_too_large' }, { status: 413 }));
    await expect(submitWebsiteForm(values)).resolves.toEqual({ kind: 'too_large' });
  });

  it('treats network failures, outages, unknown sites, and rate limits as unavailable', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch');
    fetchMock.mockRejectedValueOnce(new TypeError('Failed to fetch'));
    await expect(submitWebsiteForm(values)).resolves.toEqual({ kind: 'unavailable' });
    for (const status of [404, 429, 500, 503]) {
      fetchMock.mockResolvedValueOnce(Response.json({ code: 'x' }, { status }));
      await expect(submitWebsiteForm(values)).resolves.toEqual({ kind: 'unavailable' });
    }
    fetchMock.mockResolvedValueOnce(new Response('<html>bad gateway</html>', { status: 502 }));
    await expect(submitWebsiteForm(values)).resolves.toEqual({ kind: 'unavailable' });
  });
});
