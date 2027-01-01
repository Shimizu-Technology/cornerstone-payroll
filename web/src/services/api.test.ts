import { apiErrorMessage } from './api';
import { registerHoursSourcePrompt } from './hours-source-choice';
import { nativeHoursPreviewApi } from './native-hours-preview';
import { errorRecovery } from '@/lib/error-recovery';
import { afterEach, describe, expect, it, vi } from 'vitest';

vi.hoisted((): void => {
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: {
      getItem: (): null => null,
      setItem: (): void => undefined,
      removeItem: (): void => undefined,
    },
  });
});

import { adminClientDocumentsApi, clientDocumentsApi, apiClient, companyAssignmentsApi, employeesApi, nonEmployeeChecksApi, payPeriodsApi, payrollItemsApi, payrollLiabilityCenterApi, reportsApi, resolveApiUrl, setAuthToken, setAuthTokenProvider, taxStaffAccessGrantsApi, timeTrackingSourcesApi } from './api';

describe('API URL resolution', (): void => {
  it('resolves a same-origin API path against the current origin', (): void => {
    expect(resolveApiUrl('/api/v1', '/auth/me', 'https://payroll-staging-v2.example.com').toString()).toBe(
      'https://payroll-staging-v2.example.com/api/v1/auth/me',
    );
  });

  it('preserves an absolute API base URL', (): void => {
    expect(resolveApiUrl('https://api.example.com/api/v1', '/auth/me', 'https://payroll.example.com').toString()).toBe(
      'https://api.example.com/api/v1/auth/me',
    );
  });
});

describe('ApiClient company identity', (): void => {
  afterEach((): void => {
    setAuthTokenProvider(null);
    setAuthToken(null);
    apiClient.setActiveCompanyId(null);
    apiClient.setActiveOrganizationId(null);
    vi.restoreAllMocks();
  });

  it('reads and generates native-hours previews at the versioned payroll endpoint', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => Response.json({}));
    apiClient.setActiveCompanyId(7);

    await nativeHoursPreviewApi.getPreview(42, 9);
    await nativeHoursPreviewApi.generatePreview(42);

    const calls = fetchMock.mock.calls.map(([input, options]) => {
      const url = new URL(String(input));
      return [options?.method, url.pathname, url.search, new Headers(options?.headers).get('X-Company-Id')];
    });
    expect(calls).toEqual([
      ['GET', '/api/v1/admin/pay_periods/42/native_hours_preview', '?employee_id=9', '7'],
      ['POST', '/api/v1/admin/pay_periods/42/native_hours_preview', '', '7'],
    ]);
  });

  it('retries the original write with accumulated source decisions and the same tenant', async () => {
    const makeConflict = (employee_id: number, token: string) => Response.json({
      code: 'hours_source_conflict', hours_source_conflict: { employee_id, token },
    }, { status: 409 });
    const fetchMock = vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(makeConflict(4, 'signed-one'))
      .mockResolvedValueOnce(makeConflict(8, 'signed-two'))
      .mockResolvedValueOnce(Response.json({ ok: true }));
    const prompt = vi.fn().mockResolvedValueOnce('replace').mockResolvedValueOnce('keep');
    const unregister = registerHoursSourcePrompt(prompt);
    apiClient.setActiveCompanyId(7);
    const input = { hours: { '4': { regular: 25 } } };
    try {
      await expect(apiClient.post('/admin/pay_periods/10/run_payroll', input)).resolves.toEqual({ ok: true });
      expect(prompt).toHaveBeenCalledTimes(2);
      const [[url, original], [secondUrl, second], [thirdUrl, third]] = fetchMock.mock.calls;
      expect([secondUrl, thirdUrl]).toEqual([url, url]);
      expect([original, second, third].map(request => new Headers(request?.headers).get('X-Company-Id'))).toEqual(['7', '7', '7']);
      expect(JSON.parse(String(second?.body))).toEqual({ ...input, hours_source_choices: { '4': { token: 'signed-one', choice: 'replace' } } });
      expect(JSON.parse(String(third?.body))).toEqual({ ...input, hours_source_choices: {
        '4': { token: 'signed-one', choice: 'replace' }, '8': { token: 'signed-two', choice: 'keep' },
      } });
    } finally {
      unregister();
    }
  });

  const highHoursQuestion = { employee_id: 4, name: 'Demo Worker', message: '170 hours in 14 days is more than 12 hours a day.',
    hours: { regular: '80.0', overtime: '6.0', holiday: '84.0' } };

  it('keeps the transaction inputs and source decision on the exact high-hours retry', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(Response.json({ code: 'hours_source_conflict',
        hours_source_conflict: { employee_id: 4, token: 'source-token' } }, { status: 409 }))
      .mockResolvedValueOnce(Response.json({ code: 'high_hours_confirmation_required', high_hours_question: highHoursQuestion }, { status: 422 }))
      .mockResolvedValueOnce(Response.json({ payroll_item: { id: 12 } }));
    const unregister = registerHoursSourcePrompt(async () => 'keep');
    const confirmHighHours = vi.fn().mockResolvedValue(true);
    try {
      await payrollItemsApi.update(10, 12, { holiday_hours: 84, auto_calculate: true }, { confirmHighHours });
      expect(confirmHighHours).toHaveBeenCalledWith({ employeeId: 4, name: 'Demo Worker', message: highHoursQuestion.message });
      const [first, , last] = fetchMock.mock.calls;
      expect(JSON.parse(String(last[1]?.body))).toEqual({
        ...JSON.parse(String(first[1]?.body)),
        hours_source_choices: { '4': { token: 'source-token', choice: 'keep' } },
        high_hours_confirmations: { '4': highHoursQuestion.hours },
      });
    } finally {
      unregister();
    }
  });

  it('asks about two imported employees in order and carries both hours confirmations forward', async () => {
    const secondQuestion = { ...highHoursQuestion, employee_id: 8, name: 'Second Worker',
      hours: { regular: '171.0', overtime: '0.0', holiday: '0.0' } };
    const ask = (question: typeof highHoursQuestion) => Response.json({
      code: 'high_hours_confirmation_required', high_hours_question: question,
    }, { status: 422 });
    const fetchMock = vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(ask(highHoursQuestion)).mockResolvedValueOnce(ask(secondQuestion))
      .mockResolvedValueOnce(Response.json({ ok: true }));
    const confirmHighHours = vi.fn().mockResolvedValue(true);
    const input = { employee_ids: [4, 8] };
    await expect(apiClient.post('/admin/pay_periods/10/apply_import', input, { confirmHighHours })).resolves.toEqual({ ok: true });
    expect(confirmHighHours.mock.calls.map(([question]) => question.employeeId)).toEqual([4, 8]);
    const [, firstRetry, secondRetry] = fetchMock.mock.calls;
    expect(JSON.parse(String(firstRetry[1]?.body))).toEqual({ ...input, high_hours_confirmations: { '4': highHoursQuestion.hours } });
    expect(JSON.parse(String(secondRetry[1]?.body))).toEqual({ ...input,
      high_hours_confirmations: { '4': highHoursQuestion.hours, '8': secondQuestion.hours },
    });
  });

  it('keeps an older tab readable without retrying, and reports Go back as cancellation', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => Response.json({
      code: 'high_hours_confirmation_required', high_hours_question: highHoursQuestion,
      error: 'Demo Worker: 170 hours in 14 days. Reload this page, then check the hours. Nothing was saved.',
    }, { status: 422 }));
    await expect(payrollItemsApi.create(10, { employee_id: 4, hours_worked: 170 })).rejects.toThrow(/Demo Worker.*170 hours.*Nothing was saved/);
    await expect(payrollItemsApi.create(10, { employee_id: 4, hours_worked: 170 }, { confirmHighHours: async () => false }))
      .rejects.toMatchObject({ data: { code: 'high_hours_canceled' } });
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it('does not retry a canceled source choice or a choice made after switching companies', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(() => Promise.resolve(Response.json({
      code: 'hours_source_conflict', hours_source_conflict: { employee_id: 4, token: 'signed-one' },
    }, { status: 409 })));
    const prompt = vi.fn().mockResolvedValueOnce(null).mockImplementationOnce(async () => {
      apiClient.setActiveCompanyId(8);
      return 'replace';
    });
    const unregister = registerHoursSourcePrompt(prompt);
    apiClient.setActiveCompanyId(7);
    try {
      for (let attempt = 0; attempt < 2; attempt += 1) {
        await expect(apiClient.post('/admin/pay_periods/10/run_payroll', {})).rejects.toMatchObject({ status: 409 });
      }
      expect(fetchMock).toHaveBeenCalledTimes(2);
    } finally {
      unregister();
    }
  });

  it('looks up public branding without auth or company headers and handles 404 distinctly', async () => {
    const host = 'example-employer.shimizu-technology.com';
    const tokenProvider = vi.fn().mockResolvedValue('staff-token');
    const signal = new AbortController().signal;
    const fetchMock = vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(new Response(null, { status: 404 }))
      .mockResolvedValueOnce(new Response(null, { status: 503 }));
    apiClient.setActiveCompanyId(7);
    setAuthTokenProvider(tokenProvider);

    await expect(apiClient.getTenantBranding(host, signal)).resolves.toBeNull();
    await expect(apiClient.getTenantBranding(host, signal)).rejects.toMatchObject({ status: 503 });
    expect(tokenProvider).not.toHaveBeenCalled();
    expect(fetchMock).toHaveBeenCalledWith(expect.stringContaining(`?host=${host}`), { credentials: 'omit', cache: 'no-store', signal });
  });

  it('asks for tax portal branding as a simple request: no token, cookies, headers or company (#990)', async () => {
    const host = 'sample-firm.portal.portal-base.example.test';
    const tokenProvider = vi.fn().mockResolvedValue('portal-token');
    const signal = new AbortController().signal;
    const fetchMock = vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(new Response(JSON.stringify({ name: 'Sample Tax Firm', portal_host_label: 'sample-firm' }), { status: 200 }))
      .mockResolvedValueOnce(new Response(null, { status: 404 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ code: 'tax_isolation_unavailable' }), { status: 503 }));
    apiClient.setActiveCompanyId(7);
    setAuthTokenProvider(tokenProvider);

    await expect(apiClient.getTaxPortalBranding(host, signal)).resolves.toEqual({ name: 'Sample Tax Firm', portal_host_label: 'sample-firm' });
    await expect(apiClient.getTaxPortalBranding(host, signal)).resolves.toBeNull();
    await expect(apiClient.getTaxPortalBranding(host, signal)).rejects.toMatchObject({ status: 503 });
    expect(tokenProvider).not.toHaveBeenCalled();
    // No headers at all, so no Content-Type: a closed portal host needs no CORS preflight.
    expect(fetchMock).toHaveBeenCalledWith(expect.stringContaining(`/public/tax_portal_branding?host=${host}`), { credentials: 'omit', cache: 'no-store', signal });
  });

  it('keeps the initiating company while auth token resolution is pending', async (): Promise<void> => {
    let markTokenRequested: (() => void) | undefined;
    const tokenRequested = new Promise<void>((resolve): void => {
      markTokenRequested = resolve;
    });
    let releaseToken: (() => void) | undefined;
    const tokenReleased = new Promise<string | null>((resolve): void => {
      releaseToken = (): void => resolve('test-token');
    });
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ ok: true }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    setAuthTokenProvider((): Promise<string | null> => {
      markTokenRequested?.();
      return tokenReleased;
    });
    apiClient.setActiveCompanyId(7);
    const pendingRequest = apiClient.get<{ ok: boolean }>('/test-company-snapshot');
    await tokenRequested;

    apiClient.setActiveCompanyId(12);
    releaseToken?.();
    await expect(pendingRequest).resolves.toEqual({ ok: true });

    const headers = new Headers(fetchMock.mock.calls[0][1]?.headers);
    expect(headers.get('X-Company-Id')).toBe('7');
    expect(headers.get('Authorization')).toBe('Bearer test-token');
  });

  it('sends the explicit upload company after the active company changes', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      new Response(JSON.stringify({ data: [] }), { status: 200, headers: { 'Content-Type': 'application/json' } }));
    apiClient.setActiveCompanyId(12);
    await clientDocumentsApi.upload(new FormData(), 7);
    await adminClientDocumentsApi.upload(new FormData(), 7);
    for (const call of fetchMock.mock.calls) expect(new Headers(call[1]?.headers).get('X-Company-Id')).toBe('7');
  });

  it('sends explicit organization context for finance requests only', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      new Response(JSON.stringify({ ok: true }), { status: 200, headers: { 'Content-Type': 'application/json' } }));

    apiClient.setActiveCompanyId(7);
    apiClient.setActiveOrganizationId(2);
    await apiClient.get('/admin/invoices');
    await apiClient.get('/admin/companies');

    expect(new Headers(fetchMock.mock.calls[0][1]?.headers).get('X-Organization-Id')).toBe('2');
    expect(new Headers(fetchMock.mock.calls[1][1]?.headers).has('X-Organization-Id')).toBe(false);
  });

  it('sends the selected organization, but never the finance book, on Tax Practice requests', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      new Response(JSON.stringify({ ok: true }), { status: 200, headers: { 'Content-Type': 'application/json' } }));
    const sendTaxRequests = async () => {
      await apiClient.get('/tax_practice/context');
      await apiClient.postForm('/tax_practice/imports', new FormData());
      await apiClient.getBlobWithParams('/tax_practice/returns/1/export', { year: 2026 });
    };

    apiClient.setActiveOrganizationId(3);
    apiClient.setActiveFinanceBookId(9);
    await sendTaxRequests();
    expect(fetchMock).toHaveBeenCalledTimes(3);
    for (const call of fetchMock.mock.calls) {
      const headers = new Headers(call[1]?.headers);
      expect(headers.get('X-Organization-Id')).toBe('3');
      expect(headers.has('X-Finance-Book-Id')).toBe(false);
    }

    // A Tax-only login has no organization list, so the server uses its own organization.
    fetchMock.mockClear();
    apiClient.setActiveOrganizationId(null);
    await sendTaxRequests();
    expect(fetchMock).toHaveBeenCalledTimes(3);
    for (const call of fetchMock.mock.calls) {
      const headers = new Headers(call[1]?.headers);
      expect(headers.has('X-Organization-Id')).toBe(false);
      expect(headers.has('X-Finance-Book-Id')).toBe(false);
    }
  });

  it('sends the selected organization, but not the finance book, for client profitability', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      new Response(JSON.stringify({ ok: true }), { status: 200, headers: { 'Content-Type': 'application/json' } }));

    apiClient.setActiveOrganizationId(2);
    apiClient.setActiveFinanceBookId(9);
    await apiClient.get('/admin/client_profitability/report', undefined, { companyId: null });
    await apiClient.getBlobWithParams('/admin/client_profitability/export', undefined, { companyId: null });
    await apiClient.put('/admin/client_profitability/client_links/1', { disposition: 'internal' }, { companyId: null });

    for (const call of fetchMock.mock.calls) {
      const headers = new Headers(call[1]?.headers);
      expect(headers.get('X-Organization-Id')).toBe('2');
      expect(headers.has('X-Finance-Book-Id')).toBe(false);
      expect(headers.has('X-Company-Id')).toBe(false);
    }
  });

  it('sends the selected organization (without company or finance book) on all admin release-note requests', async (): Promise<void> => {
    const { adminReleaseNotesApi, releaseNotesApi } = await import('./release-notes-api');
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = String(input);
      if ((init?.method || 'GET').toUpperCase() === 'GET' && url.endsWith('/screenshots/9')) {
        return new Response(new Blob(['png'], { type: 'image/png' }), { status: 200 });
      }
      return new Response(JSON.stringify({ ok: true }), { status: 200, headers: { 'Content-Type': 'application/json' } });
    });

    apiClient.setActiveCompanyId(77);
    apiClient.setActiveOrganizationId(2);
    apiClient.setActiveFinanceBookId(9);

    const payload = {
      title: 'Org B update',
      what_changed: 'Changed',
      why: 'Why',
      where_label: null,
      where_path: null,
      who_it_affects: null,
      audience: 'firm_staff' as const,
      category: 'new' as const,
      released_on: '2026-12-08',
      module_switch_key: null,
      platform_module_key: null,
      required_capability: null,
      major: false,
    };

    await adminReleaseNotesApi.list();
    await adminReleaseNotesApi.create(payload);
    await adminReleaseNotesApi.update(1, payload, 3);
    await adminReleaseNotesApi.approve(1, 4);
    await adminReleaseNotesApi.publish(1, 5);
    await adminReleaseNotesApi.unpublish(1, 6);
    await adminReleaseNotesApi.uploadScreenshot(1, new File(['png'], 'shot.png', { type: 'image/png' }), 'Demo shot', 7);
    await adminReleaseNotesApi.deleteScreenshot(1, 9, 8);
    await adminReleaseNotesApi.destroy(1, 9);
    await releaseNotesApi.fetchScreenshotBlob('/api/v1/admin/release_notes/1/screenshots/9', null);

    expect(fetchMock).toHaveBeenCalledTimes(10);
    for (const call of fetchMock.mock.calls) {
      const headers = new Headers(call[1]?.headers);
      expect(headers.get('X-Organization-Id')).toBe('2');
      expect(headers.has('X-Finance-Book-Id')).toBe(false);
      expect(headers.has('X-Company-Id')).toBe(false);
    }

    // Confirm lock_version is transmitted on update, approve, publish, unpublish, upload, delete screenshot, and destroy
    expect(JSON.parse(String(fetchMock.mock.calls[2][1]?.body)).lock_version).toBe(3);
    expect(JSON.parse(String(fetchMock.mock.calls[3][1]?.body)).lock_version).toBe(4);
    expect(JSON.parse(String(fetchMock.mock.calls[4][1]?.body)).lock_version).toBe(5);
    expect(JSON.parse(String(fetchMock.mock.calls[5][1]?.body)).lock_version).toBe(6);
    expect((fetchMock.mock.calls[6][1]?.body as FormData).get('lock_version')).toBe('7');
    expect(JSON.parse(String(fetchMock.mock.calls[7][1]?.body)).lock_version).toBe(8);
    expect(JSON.parse(String(fetchMock.mock.calls[8][1]?.body)).lock_version).toBe(9);
  });

  it('keeps the initiating organization on downloads while the auth token is pending', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => new Response('csv', { status: 200 }));
    const releases: Array<() => void> = [];
    setAuthTokenProvider(() => new Promise<string | null>((resolve) => { releases.push(() => resolve('test-token')); }));

    apiClient.setActiveOrganizationId(2);
    apiClient.setActiveFinanceBookId(9);
    const exportA = apiClient.getBlobWithParams('/admin/client_profitability/export', { from: '2026-10' }, { companyId: null });
    const invoicePdf = apiClient.getBlob('/admin/invoices/1/download_artifact');
    const preview = apiClient.postBlob('/admin/invoices/1/preview_pdf', {});
    const upload = apiClient.postFormBlob('/admin/expenses/1/preview', new FormData());
    // The person switches to organization B while the token is still resolving.
    apiClient.setActiveOrganizationId(3);
    apiClient.setActiveFinanceBookId(10);
    releases.forEach((release) => release());
    await Promise.all([exportA, invoicePdf, preview, upload]);

    expect(fetchMock).toHaveBeenCalledTimes(4);
    for (const call of fetchMock.mock.calls) expect(new Headers(call[1]?.headers).get('X-Organization-Id')).toBe('2');
    expect(new Headers(fetchMock.mock.calls[0][1]?.headers).has('X-Finance-Book-Id')).toBe(false);
    for (const call of fetchMock.mock.calls.slice(1)) expect(new Headers(call[1]?.headers).get('X-Finance-Book-Id')).toBe('9');
  });

  it('lets one request name its own financial book without changing the active one', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      new Response(JSON.stringify({ ok: true }), { status: 200, headers: { 'Content-Type': 'application/json' } }));

    apiClient.setActiveOrganizationId(2);
    apiClient.setActiveFinanceBookId(9);
    await apiClient.get('/admin/invoice_recipients', { active: true }, { financeBookId: 10 });
    await apiClient.get('/admin/invoice_recipients', { active: true });

    expect(new Headers(fetchMock.mock.calls[0][1]?.headers).get('X-Finance-Book-Id')).toBe('10');
    expect(new Headers(fetchMock.mock.calls[1][1]?.headers).get('X-Finance-Book-Id')).toBe('9');
  });

  it('sends the selected book on finance JSON, upload, and download requests', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      new Response(JSON.stringify({ ok: true }), { status: 200, headers: { 'Content-Type': 'application/json' } }));

    apiClient.setActiveOrganizationId(2);
    apiClient.setActiveFinanceBookId(9);
    await apiClient.get('/admin/invoices');
    await apiClient.postForm('/admin/expenses/1/upload_artifact', new FormData());
    await apiClient.getBlob('/admin/invoices/1/download_artifact');
    await apiClient.get('/admin/companies');

    for (const call of fetchMock.mock.calls.slice(0, 3)) {
      const headers = new Headers(call[1]?.headers);
      expect(headers.get('X-Organization-Id')).toBe('2');
      expect(headers.get('X-Finance-Book-Id')).toBe('9');
    }
    expect(new Headers(fetchMock.mock.calls[3][1]?.headers).has('X-Finance-Book-Id')).toBe(false);
  });

  it('keeps the initiating finance book while auth token resolution is pending', async (): Promise<void> => {
    let releaseToken: (() => void) | undefined;
    const tokenReleased = new Promise<string | null>((resolve) => {
      releaseToken = () => resolve('test-token');
    });
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ ok: true }), { status: 200, headers: { 'Content-Type': 'application/json' } }),
    );
    setAuthTokenProvider(() => tokenReleased);
    apiClient.setActiveOrganizationId(2);
    apiClient.setActiveFinanceBookId(9);
    const pendingRequest = apiClient.post('/admin/invoices', { invoice: {} });
    apiClient.setActiveFinanceBookId(10);
    releaseToken?.();
    await pendingRequest;

    expect(new Headers(fetchMock.mock.calls[0][1]?.headers).get('X-Finance-Book-Id')).toBe('9');
  });

  it('honors an explicit company override and permits company-neutral requests', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (): Promise<Response> => (
      new Response(JSON.stringify({ ok: true }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    ));

    apiClient.setActiveCompanyId(7);
    await apiClient.get<{ ok: boolean }>('/explicit-company', undefined, { companyId: 12 });
    await apiClient.get<{ ok: boolean }>('/company-neutral', undefined, { companyId: null });

    const overrideHeaders = new Headers(fetchMock.mock.calls[0][1]?.headers);
    const neutralHeaders = new Headers(fetchMock.mock.calls[1][1]?.headers);
    expect(overrideHeaders.get('X-Company-Id')).toBe('12');
    expect(neutralHeaders.has('X-Company-Id')).toBe(false);
  });

  it('asks for a full tax ID by itself, for the worker\'s own company, and never with the rest of the employee', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (): Promise<Response> => (
      new Response(JSON.stringify({ data: {} }), { status: 200, headers: { 'Content-Type': 'application/json' } })
    ));

    await employeesApi.revealTaxId(10, 'ssn', 12);
    await employeesApi.get(10, 12);
    await employeesApi.update(10, { first_name: 'Synthetic' }, 12);

    const [reveal, get, update] = fetchMock.mock.calls;
    expect(String(reveal[0])).toMatch(/\/admin\/employees\/10\/reveal_tax_id$/);
    expect(reveal[1]).toMatchObject({ method: 'POST', body: JSON.stringify({ field: 'ssn' }) });
    expect(new Headers(reveal[1]?.headers).get('X-Company-Id')).toBe('12');
    // The API running while this page deploys still sends the full number unless asked not to.
    expect(String(get[0])).toContain('mask_tax_ids=true');
    expect(JSON.parse(String(update[1]?.body))).toMatchObject({ mask_tax_ids: true });
  });

  it('scopes employee and payroll-item detail wrappers to an explicit or active company', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (): Promise<Response> => (
      new Response(JSON.stringify({ data: {}, payroll_item: {} }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    ));

    apiClient.setActiveCompanyId(7);
    await employeesApi.get(10, 12);
    await payrollItemsApi.get(20, 30, 12);
    await employeesApi.get(10);
    await payrollItemsApi.get(20, 30);

    expect(new Headers(fetchMock.mock.calls[0][1]?.headers).get('X-Company-Id')).toBe('12');
    expect(new Headers(fetchMock.mock.calls[1][1]?.headers).get('X-Company-Id')).toBe('12');
    expect(new Headers(fetchMock.mock.calls[2][1]?.headers).get('X-Company-Id')).toBe('7');
    expect(new Headers(fetchMock.mock.calls[3][1]?.headers).get('X-Company-Id')).toBe('7');
  });

  it('records filing responsibility through the company-scoped review endpoint', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ data: [], filing_gate: {}, permissions: {} }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    apiClient.setActiveCompanyId(7);
    await reportsApi.updatePayrollFilingResponsibility({
      tax_year: 2026,
      quarter: 2,
      filing_types: ['form_941'],
      responsible_party: 'cornerstone',
      imported_payroll_inclusion: 'included',
      notes: 'Reviewed against locked QuickBooks payroll.',
    });

    expect(fetchMock).toHaveBeenCalledOnce();
    const [, options] = fetchMock.mock.calls[0];
    expect(options?.method).toBe('PUT');
    expect(new Headers(options?.headers).get('X-Company-Id')).toBe('7');
    expect(JSON.parse(String(options?.body))).toEqual({
      responsibility: {
        tax_year: 2026,
        quarter: 2,
        filing_types: ['form_941'],
        responsible_party: 'cornerstone',
        imported_payroll_inclusion: 'included',
        notes: 'Reviewed against locked QuickBooks payroll.',
      },
    });
  });

  it('keeps an AIRE time-entry identifier inside one approval path segment', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ command: { id: 'test', replayed: false } }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    await payPeriodsApi.reviewAireTimeEntry(17, '42/../../entries?all=true', {
      command_id: '0f5c1e56-2831-4b3f-b991-3dfaa3c51c24',
      expected_version: 2,
      decision: 'approve',
      reason: 'Verified source entry',
    });

    expect(String(fetchMock.mock.calls[0][0])).toContain(
      '/pay_periods/17/aire_payroll_cockpit/time_entries/42%2F..%2F..%2Fentries%3Fall%3Dtrue/approval',
    );
  });

  it('keeps an AIRE time-entry identifier inside one overtime-approval path segment', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ command: { id: 'test', replayed: false } }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    await payPeriodsApi.reviewAireOvertime(17, '42/../../entries?all=true', {
      command_id: '0f5c1e56-2831-4b3f-b991-3dfaa3c51c24',
      expected_version: 2,
      decision: 'approve',
      reason: 'Confirmed scheduled overtime',
    });

    expect(String(fetchMock.mock.calls[0][0])).toContain(
      '/pay_periods/17/aire_payroll_cockpit/time_entries/42%2F..%2F..%2Fentries%3Fall%3Dtrue/overtime_approval',
    );
  });

  it('sends source settings and delegated AIRE access in one update request', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(
      new Response(JSON.stringify({ time_tracking_source: { id: 4 } }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      }),
    );

    await timeTrackingSourcesApi.update(4, {
      name: 'AIRE',
      base_url: 'https://aire.example.com',
      active: true,
      delegation_token: 'personal-token',
    });

    expect(fetchMock).toHaveBeenCalledOnce();
    expect(JSON.parse(String(fetchMock.mock.calls[0][1]?.body))).toEqual({
      time_tracking_source: {
        name: 'AIRE',
        base_url: 'https://aire.example.com',
        active: true,
        delegation_token: 'personal-token',
      },
    });
  });

  it('uses the expected contracts for AIRE delegation and cockpit requests', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => (
      new Response(JSON.stringify({}), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    ));
    const command = {
      command_id: '0f5c1e56-2831-4b3f-b991-3dfaa3c51c24',
      expected_version: 2,
      reason: 'Cutoff review complete',
    };

    await timeTrackingSourcesApi.saveDelegation(4, 'personal-token');
    await timeTrackingSourcesApi.removeDelegation(4);
    await payPeriodsApi.airePayrollCockpit(17, { employee_page: 2 });
    await payPeriodsApi.airePayrollTimeEntries(17, { employee_id: '91', approval_status: 'pending', page: 3 });
    await payPeriodsApi.airePayrollExceptions(17, { page: 4, leave_page: 5 });
    await payPeriodsApi.airePayrollSettlementCases(17, { page: 6, status: 'open' });
    await payPeriodsApi.correctAireTimeEntry(17, '42', {
      ...command,
      work_date: '2026-10-14',
      start_time: '08:00',
      end_time: '17:00',
      time_category_id: '7',
      description: 'Regular shift',
      breaks: [{ start_time: '12:00', end_time: '13:00' }],
    });
    await payPeriodsApi.routeAireSettlementCase(17, '9a708e48-f04e-47e8-8e0c-7b727def25d4', {
      ...command,
      destination_kind: 'regular',
      target_external_pay_period_id: 'cb55b145-0dbc-4211-96d3-eb63fa7c5278',
    });
    await payPeriodsApi.finalizeAirePayrollPeriod(17, command);

    const calls = fetchMock.mock.calls.map(([input, options]) => ({
      url: new URL(String(input)),
      method: options?.method,
      body: options?.body ? JSON.parse(String(options.body)) : undefined,
    }));
    expect(calls[0]).toMatchObject({
      method: 'PUT',
      body: { delegation_token: 'personal-token' },
    });
    expect(calls[0].url.pathname).toContain('/admin/time_tracking_sources/4/delegation');
    expect(calls[1].method).toBe('DELETE');
    expect(calls[1].url.pathname).toContain('/admin/time_tracking_sources/4/delegation');
    expect(Object.fromEntries(calls[2].url.searchParams)).toEqual({ employee_page: '2', employee_per_page: '100' });
    expect(Object.fromEntries(calls[3].url.searchParams)).toEqual({
      employee_id: '91', approval_status: 'pending', page: '3', per_page: '250',
    });
    expect(Object.fromEntries(calls[4].url.searchParams)).toEqual({
      page: '4', leave_page: '5', per_page: '250', leave_per_page: '100',
    });
    expect(Object.fromEntries(calls[5].url.searchParams)).toEqual({ page: '6', status: 'open', per_page: '250' });
    expect(calls[6]).toMatchObject({
      method: 'POST',
      body: expect.objectContaining({ expected_version: 2, work_date: '2026-10-14', breaks: [{ start_time: '12:00', end_time: '13:00' }] }),
    });
    expect(calls[6].url.pathname).toContain('/admin/pay_periods/17/aire_payroll_cockpit/time_entries/42/correction');
    expect(calls[7]).toMatchObject({
      method: 'POST',
      body: expect.objectContaining({ destination_kind: 'regular', target_external_pay_period_id: 'cb55b145-0dbc-4211-96d3-eb63fa7c5278' }),
    });
    expect(calls[7].url.pathname).toContain('/admin/pay_periods/17/aire_payroll_cockpit/settlement_cases/9a708e48-f04e-47e8-8e0c-7b727def25d4/route');
    expect(calls[8]).toMatchObject({ method: 'POST', body: command });
    expect(calls[8].url.pathname).toContain('/admin/pay_periods/17/aire_payroll_cockpit/finalize');
  });

  it('uses the guided AIRE account-link endpoints', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => (
      new Response(JSON.stringify({ account_link: { connected: false } }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    ));

    await timeTrackingSourcesApi.getAireAccountLink(4);
    await timeTrackingSourcesApi.createAireAccountLink(4);
    await timeTrackingSourcesApi.disconnectAireAccountLink(4);

    const calls = fetchMock.mock.calls.map(([input, options]) => ({
      url: new URL(String(input)),
      method: options?.method,
    }));
    expect(calls.map((call) => call.url.pathname)).toEqual([
      expect.stringContaining('/admin/time_tracking_sources/4/aire_account_link'),
      expect.stringContaining('/admin/time_tracking_sources/4/aire_account_link'),
      expect.stringContaining('/admin/time_tracking_sources/4/aire_account_link'),
    ]);
    expect(calls.map((call) => call.method)).toEqual(['GET', 'POST', 'DELETE']);
  });

  it('prepares and confirms a payroll liability payment through the payment register', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => (
      new Response(JSON.stringify({ non_employee_check: {} }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    ));

    await nonEmployeeChecksApi.create({
      payable_to: 'United States Treasury',
      amount: 124,
      check_type: 'tax_deposit',
      payment_method: 'eftps',
      liability_entry_ids: [11, 12],
    });
    await nonEmployeeChecksApi.markPaid({ id: 9, check_number: null, version: '2026-09-14T00:00:00.000000Z~abc' }, {
      payment_date: '2026-09-14',
      confirmation_number: 'EFTPS-123',
    });

    expect(JSON.parse(String(fetchMock.mock.calls[0][1]?.body))).toEqual({
      non_employee_check: expect.objectContaining({
        payment_method: 'eftps',
        liability_entry_ids: [11, 12],
      }),
    });
    expect(String(fetchMock.mock.calls[1][0])).toContain('/admin/non_employee_checks/9/mark_paid');
    expect(JSON.parse(String(fetchMock.mock.calls[1][1]?.body))).toEqual({
      payment_date: '2026-09-14',
      confirmation_number: 'EFTPS-123',
      expected_check_number: '',
      expected_version: '2026-09-14T00:00:00.000000Z~abc',
    });
  });

  it('loads the liability center and saves reviewed due dates through company-scoped endpoints', async (): Promise<void> => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => (
      new Response(JSON.stringify({ payroll_liability_center: {} }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      })
    ));

    apiClient.setActiveCompanyId(7);
    await payrollLiabilityCenterApi.get();
    await payrollLiabilityCenterApi.updateDueDate({
      pay_period_id: 18,
      authority: 'Guam Department of Revenue and Taxation',
      due_date: '2026-09-20',
    });

    expect(String(fetchMock.mock.calls[0][0])).toContain('/admin/payroll_liability_center');
    expect(new Headers(fetchMock.mock.calls[0][1]?.headers).get('X-Company-Id')).toBe('7');
    expect(String(fetchMock.mock.calls[1][0])).toContain('/admin/payroll_liability_center/due_date');
    expect(fetchMock.mock.calls[1][1]?.method).toBe('POST');
    expect(JSON.parse(String(fetchMock.mock.calls[1][1]?.body))).toEqual({
      payroll_liability_obligation: {
        pay_period_id: 18,
        authority: 'Guam Department of Revenue and Taxation',
        due_date: '2026-09-20',
      },
    });
  });
});

describe('API failure feedback across request types', () => {
  afterEach(() => vi.restoreAllMocks());
  it.each(['json', 'upload', 'download', 'post-download', 'parameter-download'])('retains field guidance for %s failures', async (kind) => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => new Response(JSON.stringify({ error: 'Validation failed', details: { effective_on: ['is required'] } }), { status: 422 }));
    const request = kind === 'json' ? apiClient.post('/test', {})
      : kind === 'upload' ? apiClient.postForm('/test', new FormData())
      : kind === 'download' ? apiClient.getBlob('/test')
      : kind === 'post-download' ? apiClient.postBlob('/test', {})
      : apiClient.getBlobWithParams('/test');
    await expect(request).rejects.toMatchObject({ status: 422, message: 'Validation failed; First pay date: is required', details: { effective_on: ['is required'] } });
  });
  it('handles a non-JSON server failure without exposing proxy HTML', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response('<html>Private proxy details</html>', { status: 503 }));
    await expect(apiClient.get('/test')).rejects.toMatchObject({ status: 503, message: expect.stringContaining('Check whether your changes were saved') });
  });
  it('reports uncertain network outcomes and leaves intentional cancellation untouched', async () => {
    vi.spyOn(globalThis, 'fetch').mockRejectedValueOnce(new TypeError('Failed to fetch'));
    await expect(apiClient.post('/test', {})).rejects.toMatchObject({ status: 0, message: expect.stringContaining('whether your changes were saved') });
    const aborted = new DOMException('Cancelled', 'AbortError');
    vi.mocked(fetch).mockRejectedValueOnce(aborted);
    await expect(apiClient.get('/test')).rejects.toBe(aborted);
  });
  it('shows the server explanation when a PDF download cannot be built', async () => {
    const message = "We couldn't create this PDF. Try again.";
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(JSON.stringify({ error: message, code: 'pdf_generation_failed' }), { status: 500 }));
    await expect(apiClient.getBlobWithParams('/client/reports/payroll_register_pdf', { pay_period_id: 4 }))
      .rejects.toMatchObject({ status: 500, message });
  });
  it('does not ask about saved changes when a download fails', async () => {
    vi.spyOn(globalThis, 'fetch').mockRejectedValueOnce(new TypeError('Failed to fetch'));
    const offline = apiClient.getBlobWithParams('/client/reports/payroll_register_pdf');
    await expect(offline).rejects.toMatchObject({ status: 0, message: expect.stringContaining('could not be reached') });
    await expect(offline).rejects.not.toMatchObject({ message: expect.stringContaining('changes were saved') });

    vi.mocked(fetch).mockResolvedValueOnce(new Response('<html>proxy</html>', { status: 502 }));
    const proxy = apiClient.getBlob('/client/reports/ytd_summary_pdf');
    await expect(proxy).rejects.toMatchObject({ status: 502, message: expect.stringContaining('Nothing was changed') });
  });
});

describe('actionable API errors', () => {
  it('keeps changed-employee-time conflicts free of the generic reload advice', () => {
    const client = 'Employee time changed after this payroll was prepared. Cornerstone needs to recheck the updated time before you can approve it.';
    expect(apiErrorMessage({ code: 'payroll_time_changed', error: client }, 409)).toBe(client);
    expect(apiErrorMessage({ code: 'payroll_source_changed', error: 'Time changed after Cornerstone approval.' }, 409)).toBe('Time changed after Cornerstone approval.');
    expect(apiErrorMessage({ error: 'Record changed.' }, 409)).toContain('Reload the record');
  });
  it('keeps Payroll time apply conflicts free of the generic reload advice', () => {
    for (const code of ['stale_manifest', 'already_on_another_run', 'projection_pending', 'payroll_approved', 'payroll_committed']) {
      expect(apiErrorMessage({ code, error: 'Specific next step.' }, 409)).toBe('Specific next step.');
    }
  });
  it('keeps W-F payment hold and time confirmation conflicts free of the generic reload advice', () => {
    for (const code of ['payroll_source_unconfirmed', 'payroll_source_missing_seal',
      'payroll_time_already_confirmed', 'payroll_source_time_after_approval']) {
      expect(apiErrorMessage({ code, error: 'Specific next step.' }, 409)).toBe('Specific next step.');
    }
  });
  it('keeps the existing 409 recovery advice for late correction and Apply Payroll time', () => {
    for (const code of ['payroll_source_changed_again', 'idempotency_key_reused']) {
      expect(apiErrorMessage({ code, error: 'The record changed.' }, 409)).toBe(
        'The record changed. Reload the record and review the latest values before trying again.',
      );
    }
  });
  it('retains validation details with readable field labels and deduplicates messages', () => {
    expect(apiErrorMessage({ error: 'Validation failed', errors: ['Validation failed'], details: { prior_year_fica_wages: ['must be verified'], plan_source_reference: ['is required'] } }, 422))
      .toBe('Validation failed; Prior-year Social Security wages: must be verified; Plan document or administrator reference: is required');
  });
  it('handles string arrays, object errors and field errors without object stringification', () => {
    expect(apiErrorMessage({ errors: [{ error: 'Record changed' }, { message: 'Choose a pay date' }, null] }, 422)).toBe('Record changed; Choose a pay date');
    expect(apiErrorMessage({ errors: { pay_date: ['must be after the period'] } }, 422)).toBe('pay date: must be after the period');
    expect(apiErrorMessage('proxy returned HTML', 503)).toContain('Check whether your changes were saved');
  });
  it('names the employee on each failed import row', () => {
    expect(apiErrorMessage({ error: 'Nothing was imported.', details: { row_errors: [{ name: 'Sample Person', error: 'Duplicate hours.' }] } }, 422))
      .toBe('Nothing was imported.; Sample Person: Duplicate hours.');
  });
  it('lists the failed import rows instead of dropping them', () => {
    expect(apiErrorMessage({
      error: 'Nothing was imported because one or more payroll rows failed. Correct the listed rows and retry.',
      details: { row_errors: [{ employee_id: 7, error: 'Sample Person: Open Employees → Pay setup → Set up retirement.' }] },
    }, 422)).toBe('Nothing was imported because one or more payroll rows failed. Correct the listed rows and retry.; Sample Person: Open Employees → Pay setup → Set up retirement.');
  });
  it('offers recovery for expired sessions and concurrent edits while preserving server context', () => {
    expect(apiErrorMessage({ error: 'Token expired' }, 401)).toBe('Token expired Sign in again, then retry.');
    expect(apiErrorMessage({ error: 'Payroll revision changed' }, 409)).toContain('Reload the record');
    const now = new Date(2026, 10, 24, 21, 27, 0);
    const cooldown = apiErrorMessage({
      error: "Too many blocked email attempts, so this save didn't apply. You can still save phone and address changes on their own.",
      code: 'contact_email_rate_limited',
    }, 429, { retryAfterSeconds: 900, now });
    expect(cooldown).toBe("Too many blocked email attempts, so this save didn't apply. You can still save phone and address changes on their own. Try again after 9:42 PM.");
    expect(cooldown).not.toMatch(/wait a moment/i);
    expect(apiErrorMessage({}, 429, { retryAfterSeconds: 60, now })).toBe('Too many requests were sent. Try again after 9:28 PM.');
    expect(apiErrorMessage({ error: 'Slow down' }, 429)).toBe('Slow down Wait a moment before trying again.');
  });
  it('preserves MFA 403 error messages without generic permission text', () => {
    expect(apiErrorMessage({ code: 'mfa_required', error: 'Multi-factor authentication is required before accessing payroll.' }, 403))
      .toBe('Multi-factor authentication is required before accessing payroll.');
    expect(apiErrorMessage({ code: 'mfa_enrollment_required', error: 'Set up two-step sign-in to make this change.' }, 403))
      .toBe('Set up two-step sign-in to make this change.');
  });
  it('gives specific recovery for lifecycle 403s without suggesting a permissions change', () => {
    expect(apiErrorMessage({ code: 'self_lifecycle_forbidden', error: 'You cannot terminate your own employee record.' }, 403))
      .toBe('Ask another manager or Cornerstone to make this change to your employee record.');
    expect(apiErrorMessage({ code: 'client_lifecycle_disabled', error: 'Lifecycle disabled.' }, 403))
      .toBe('Cornerstone handles this change for your company.');
  });

  it('preserves contained company 403 refusals without suggesting an access problem', () => {
    const demoMessage = 'A demo company is selected, so this option is turned off. Switch to a live client to use it.';
    expect(apiErrorMessage({ code: 'contained_company_restricted', error: demoMessage }, 403)).toBe(demoMessage);
    const practiceMessage = 'A practice company (test workspace) is selected, so this option is turned off.';
    expect(apiErrorMessage({ code: 'contained_company_restricted', error: practiceMessage }, 403)).toBe(practiceMessage);
  });
  it.each([
    'This person already created their account. Ask them to sign in to finish.',
    'This person already created their account, but that sign-up can no longer finish. Reset their sign-up to send a new invite.',
    'This person already created their account, but that sign-up can no longer finish. Ask Cornerstone to reset it.',
  ])('preserves the accepted sign-up next step: %s', (message) => {
    expect(apiErrorMessage({ code: 'sign_up_accepted', error: message }, 409)).toBe(message);
  });
  it('keeps non-stale shift-review 409 refusals plain without appending a reload hint', () => {
    const overlap = 'This overlaps their 7:15 PM shift.';
    expect(apiErrorMessage({ code: 'overlapping_shift', error: overlap }, 409)).toBe(overlap);
    expect(apiErrorMessage({ code: 'period_locked', error: 'This shift is in a locked period.' }, 409)).toBe(
      'This shift is in a locked period.',
    );
    expect(apiErrorMessage({ code: 'stale_review_revision', error: 'This shift was updated.' }, 409)).toContain(
      'Reload the record',
    );
  });
  it('gives specific payroll next steps without treating unknown wages as zero', () => {
    expect(errorRecovery('Verify prior-year employer wages before catch-up payroll')).toContain('Do not enter zero');
    expect(errorRecovery('Review the applied historical 401(k) classification')).toContain('Yearly retirement checks');
    expect(errorRecovery('Resolve required new-hire documents')).toContain('Manage documents');
    expect(errorRecovery('Choose the first pay date.')).toBeNull();
  });
});


describe('explicit client management transport', () => {
  afterEach(() => { vi.restoreAllMocks(); });
  it.each([true, false])('patches only the selected assignment and client_management=%s', async enabled => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(JSON.stringify({ data: { id: 42, client_management: enabled } }), { status: 200, headers: { 'Content-Type': 'application/json' } }));
    await companyAssignmentsApi.updateClientManagement(42, enabled);
    const [url, options] = fetchMock.mock.calls[0];
    expect(String(url)).toContain('/admin/company_assignments/42');
    expect(options?.method).toBe('PATCH');
    expect(JSON.parse(String(options?.body))).toEqual({ company_assignment: { client_management: enabled } });
  });
});

describe('MoSa import upload', () => {
  afterEach(() => vi.restoreAllMocks());
  const sentFields = async (tips: boolean | undefined) => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(JSON.stringify({}), { status: 200 }));
    await payPeriodsApi.previewImport(9, undefined, new File(['xlsx'], 'changes.xlsx'), tips);
    return [...(fetchMock.mock.lastCall?.[1]?.body as FormData).keys()];
  };

  it('sends the tip fallback only when the upload step offered it', async () => {
    expect(await sentFields(false)).toContain('tips_paid_out_from_tips');
    expect(await sentFields(undefined)).not.toContain('tips_paid_out_from_tips');
  });
});

describe('taxStaffAccessGrantsApi.update organization scoping', () => {
  afterEach(() => { vi.restoreAllMocks(); });

  it('sends X-Organization-Id header when organizationId is provided and omits it otherwise', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async () =>
      new Response(JSON.stringify({ data: { id: 41 } }), { status: 200, headers: { 'Content-Type': 'application/json' } }),
    );

    await taxStaffAccessGrantsApi.update(41, { tax_role: 'admin', tax_user_id: 901, expected_updated_at: '2026-12-06T00:00:00.123456Z' }, 77);
    await taxStaffAccessGrantsApi.update(41, { tax_role: 'employee' });

    const [firstUrl, firstOptions] = fetchMock.mock.calls[0];
    expect(String(firstUrl)).toContain('/admin/tax_staff_access_grants/41');
    expect(firstOptions?.method).toBe('PATCH');
    expect(new Headers(firstOptions?.headers).get('X-Organization-Id')).toBe('77');
    expect(JSON.parse(String(firstOptions?.body))).toEqual({
      tax_staff_access_grant: {
        tax_role: 'admin',
        tax_user_id: 901,
        expected_updated_at: '2026-12-06T00:00:00.123456Z',
      },
    });

    const [, secondOptions] = fetchMock.mock.calls[1];
    expect(new Headers(secondOptions?.headers).has('X-Organization-Id')).toBe(false);
  });
});
