// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import api from './api';
import { organizationModuleSwitchesApi } from './organization-module-switches';

describe('organizationModuleSwitchesApi', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    api.setActiveCompanyId(null);
  });

  // Rails' contained-company safety checks read the selected client from X-Company-Id; the target organization must match X-Organization-Id.
  it('sends the selected client and the organization on both switch writes, with the key in the path', async () => {
    const fetchMock = vi.fn(async () => Response.json({}));
    vi.stubGlobal('fetch', fetchMock);
    api.setActiveCompanyId(9);

    await organizationModuleSwitchesApi.update(3, 'org.firm_ops.enabled', { on: false, expected_id: 41, reason: 'Pause' });
    await organizationModuleSwitchesApi.sendWithToken('token', 3, 'org.tax_staff_shared_login', { on: true, expected_id: null, checks: {} });

    const calls = fetchMock.mock.calls as unknown as [string, RequestInit][];
    expect(calls.map(([url]) => new URL(url).pathname)).toEqual([
      '/api/v1/admin/organizations/3/module_switches/org.firm_ops.enabled',
      '/api/v1/admin/organizations/3/module_switches/org.tax_staff_shared_login',
    ]);
    for (const [, init] of calls) {
      const headers = new Headers(init.headers);
      expect(init.method).toBe('PATCH');
      expect(headers.get('X-Company-Id')).toBe('9');
      expect(headers.get('X-Organization-Id')).toBe('3');
    }
    expect(new Headers(calls[1][1].headers).get('Authorization')).toBe('Bearer token');
    expect(JSON.parse(String(calls[0][1].body))).toEqual({ on: false, expected_id: 41, reason: 'Pause' });
  });
});
