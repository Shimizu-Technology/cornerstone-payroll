/** @vitest-environment node */
import { createHmac } from 'node:crypto';
import { afterEach, describe, expect, it, vi } from 'vitest';
import handler, { config } from '../../netlify/edge-functions/assisted-w4-proxy-ip.js';

const siteId = '1b8a6258-1c42-4257-aed5-84616b44b504';
const secret = 'synthetic assisted W-4 proxy key';
const ip = '2001:db8::42';
const assertionHeader = 'X-Assisted-W4-Proxy-Assertion';

function request() {
  return new Request('https://payroll.shimizu-technology.com/api/v1/assisted_w4/sessions/redeem?test=1', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Cookie: '__Host-test-handoff=synthetic',
      [assertionHeader]: 'unverified client input',
      'X-Nf-Client-Connection-Ip': '198.51.100.80',
    },
    body: '{"handoff":"synthetic"}',
  });
}

function edgeContext({ id = siteId, context = 'production' } = {}) {
  return { site: { id }, deploy: { context }, ip, next: vi.fn() };
}

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe('staff assisted W-4 edge middleware', () => {
  it('registers exactly the five handoff writes', () => {
    expect(config).toEqual({
      method: 'POST',
      path: [
        '/api/v1/admin/employees/:employee_id/w4_assisted_sessions',
        '/api/v1/client/employees/:employee_id/w4_assisted_sessions',
        '/api/v1/assisted_w4/sessions/redeem',
        '/api/v1/assisted_w4/sessions/abort',
        '/api/v1/assisted_w4/sessions/cancel',
      ],
    });
  });

  it('replaces an inbound assertion with the signed connection IP and passes the handoff through', async () => {
    vi.spyOn(Date, 'now').mockReturnValue(1_800_000_000_000);
    const get = vi.fn().mockReturnValue(secret);
    vi.stubGlobal('Netlify', { env: { get } });
    const context = edgeContext();
    const upstream = new Response('{}', { headers: { 'Set-Cookie': '__Host-test-handoff=; Path=/; Secure' } });
    context.next.mockResolvedValue(upstream);
    const incoming = request();

    expect(await handler(incoming, context)).toBe(upstream);
    expect(get).toHaveBeenCalledWith('ASSISTED_W4_PROXY_SIGNING_SECRET');
    expect(context.next).toHaveBeenCalledTimes(1);
    const [forwarded] = context.next.mock.calls[0];
    expect(forwarded.url).toBe(incoming.url);
    expect(forwarded.method).toBe('POST');
    expect(forwarded.headers.get('Cookie')).toBe('__Host-test-handoff=synthetic');
    expect(await forwarded.json()).toEqual({ handoff: 'synthetic' });

    const [header, claims, signature] = forwarded.headers.get(assertionHeader).split('.');
    expect(JSON.parse(Buffer.from(header, 'base64url'))).toEqual({ alg: 'HS256' });
    expect(JSON.parse(Buffer.from(claims, 'base64url'))).toEqual({
      iss: 'netlify', netlify_id: siteId, deploy_context: 'production', exp: 1_800_000_030, ip,
    });
    expect(signature).toBe(createHmac('sha256', secret).update(`${header}.${claims}`).digest('base64url'));
  });

  it('continues the existing rewrite when the secret is absent', async () => {
    vi.stubGlobal('Netlify', { env: { get: vi.fn() } });
    const context = edgeContext();
    expect(await handler(request(), context)).toBeUndefined();
    expect(context.next).not.toHaveBeenCalled();
  });

  it.each([{ id: 'employee-site' }, { context: 'deploy-preview' }])('skips signing on %j', async (options) => {
    const get = vi.fn().mockReturnValue(secret);
    vi.stubGlobal('Netlify', { env: { get } });
    const context = edgeContext(options);
    expect(await handler(request(), context)).toBeUndefined();
    expect(get).not.toHaveBeenCalled();
    expect(context.next).not.toHaveBeenCalled();
  });
});
