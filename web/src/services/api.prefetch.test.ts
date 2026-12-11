import { readdirSync, readFileSync, statSync } from 'node:fs';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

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

import { apiClient, authApi, forgetPrefetch, payPeriodsApi, prefetchReads, PREFETCH_TTL_MS, setAuthToken } from './api';
import { sendPayrollApprovalRequest } from './payroll-approval-api';

// Every test here runs the real cache and the real write tracking; only the
// network is replaced. Each answer carries a serial number, so a test can tell
// a shared (prefetched) response from a fresh one.
const spyOnFetch = () => vi.spyOn(globalThis, 'fetch');

describe('prefetched reads', (): void => {
  let fetchMock: ReturnType<typeof spyOnFetch>;
  let served = 0;

  beforeEach((): void => {
    served = 0;
    fetchMock = spyOnFetch().mockImplementation(async () => Response.json({ served: ++served }));
    apiClient.setActiveCompanyId(7);
  });

  afterEach((): void => {
    setAuthToken(null);
    apiClient.setUserId(null);
    apiClient.setActiveCompanyId(null);
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  const reads = (): string[] => fetchMock.mock.calls
    .filter(([, options]) => (options?.method ?? 'GET') === 'GET')
    .map(([input]) => new URL(String(input)).pathname);
  const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

  it('hands a prefetched read to the next identical read once, then asks the server again', async () => {
    prefetchReads(() => { void payPeriodsApi.liabilities(42); });
    await vi.waitFor(() => expect(reads()).toEqual(['/api/v1/admin/pay_periods/42/payroll_liabilities']));

    await expect(payPeriodsApi.liabilities(42)).resolves.toEqual({ served: 1 });
    await expect(payPeriodsApi.liabilities(42)).resolves.toEqual({ served: 2 });
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it('never stores or reuses a silent read, so a later read keeps its second-step prompt', async () => {
    prefetchReads(() => { void apiClient.get('/admin/pay_periods/42/payroll_liabilities', undefined, { notifyMfa: false }); });
    await vi.waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(1));

    await expect(payPeriodsApi.liabilities(42)).resolves.toEqual({ served: 2 });
    prefetchReads(() => { void payPeriodsApi.liabilities(42); });
    await vi.waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(3));
    await expect(apiClient.get('/admin/pay_periods/42/payroll_liabilities', undefined, { notifyMfa: false })).resolves.toEqual({ served: 4 });
    await expect(payPeriodsApi.liabilities(42)).resolves.toEqual({ served: 3 });
  });

  it('does not ask twice when the same read is prefetched again while it is fresh', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await payPeriodsApi.comparison(42);
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it('asks again once the prefetched read is older than the window', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    vi.setSystemTime(Date.now() + PREFETCH_TTL_MS + 1);
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
  });

  it('keeps reads for another client or another URL separate', async () => {
    prefetchReads(() => { void payPeriodsApi.get(42, 8); });
    await payPeriodsApi.get(42);
    await payPeriodsApi.get(43, 8);
    expect(fetchMock).toHaveBeenCalledTimes(3);
    expect(fetchMock.mock.calls.map(([, options]) => new Headers(options?.headers).get('X-Company-Id'))).toEqual(['8', '7', '8']);
  });

  it('never serves a read from before a write sent through the shared API client', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await payPeriodsApi.approve(42);
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 3 });
  });

  it('never serves a read from before a write sent with raw fetch by another service', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await settle();
    await sendPayrollApprovalRequest('token', 7, '/admin/pay_periods/42/client_approval', 'POST', {});
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 3 });
  });

  it('keeps reads across only the two session posts every navigation sends', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await apiClient.post('/cable_ticket');
    await apiClient.post('/activity/heartbeat', {});
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 1 });
  });

  it('treats any other post as a write, including look-alike paths and other methods', async () => {
    for (const write of [
      () => apiClient.post('/cable_ticket/revoke'),
      () => apiClient.post('/admin/activity/heartbeat'),
      () => apiClient.delete('/cable_ticket'),
    ]) {
      prefetchReads(() => { void payPeriodsApi.comparison(42); });
      await settle();
      const before = served;
      await write();
      await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: before + 2 });
    }
  });

  it('sends no prefetch while a write is still in flight; the screen reads after it', async () => {
    let finishWrite: (response: Response) => void = () => {};
    fetchMock.mockImplementationOnce(() => new Promise((resolve) => { finishWrite = resolve; }));
    const write = payPeriodsApi.approve(42);
    await vi.waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(1));

    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await settle();
    expect(reads()).toEqual([]);
    finishWrite(Response.json({ served: 'write' }));
    await write;

    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 1 });
    expect(reads()).toEqual(['/api/v1/admin/pay_periods/42/comparison']);
  });

  it('counts a Request object passed without init by its own method', async () => {
    const { trackedFetch, currentReadGeneration } = await import('@/lib/tracked-fetch');
    const before = currentReadGeneration();
    await trackedFetch(new Request('http://api.test/api/v1/admin/pay_periods/42'));
    expect(currentReadGeneration()).toBe(before);
    await trackedFetch(new Request('http://api.test/api/v1/admin/pay_periods/42/approve', { method: 'POST' }));
    expect(currentReadGeneration()).toBe(before + 2);
    await trackedFetch(new Request('http://api.test/api/v1/cable_ticket', { method: 'POST' }));
    expect(currentReadGeneration()).toBe(before + 2);
  });

  it('forgets a read without sending it, handing back a promise that never settles', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await settle();
    const chained = vi.fn();
    const failed = vi.fn();
    forgetPrefetch(() => { authApi.me().then(chained, failed); void payPeriodsApi.comparison(42); });
    await settle();
    expect(chained).not.toHaveBeenCalled();
    expect(failed).not.toHaveBeenCalled();
    expect(reads()).toEqual(['/api/v1/admin/pay_periods/42/comparison']);
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
  });

  it('does not serve a read prefetched before a write that is still in flight', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await settle();
    let finishWrite: (response: Response) => void = () => {};
    fetchMock.mockImplementationOnce(() => new Promise((resolve) => { finishWrite = resolve; }));
    const write = payPeriodsApi.approve(42);
    await vi.waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(2));
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
    finishWrite(Response.json({}));
    await write;
  });

  it('forgets reads when the client changes, even back to the same client (A → B → A)', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    apiClient.setActiveCompanyId(8);
    apiClient.setActiveCompanyId(7);
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
  });

  it('forgets reads when the organization or finance book changes', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    apiClient.setActiveOrganizationId(3);
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    apiClient.setActiveFinanceBookId(5);
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 4 });
    apiClient.setActiveOrganizationId(null);
  });

  it('forgets reads when the session token changes, not only at sign-out', async () => {
    setAuthToken('token-a');
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    setAuthToken('token-b');
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
  });

  it('forgets reads when /auth/me names a different user', async () => {
    fetchMock.mockImplementationOnce(async () => Response.json({ user: { id: 1 } }));
    await authApi.me();
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await settle();
    fetchMock.mockImplementationOnce(async () => Response.json({ user: { id: 2 } }));
    await authApi.me();
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
  });

  it('forgets reads when the server asks for a second factor', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await settle();
    fetchMock.mockImplementationOnce(async () => Response.json({ code: 'mfa_required', error: 'Confirm it is you' }, { status: 403 }));
    await expect(payPeriodsApi.receipt(42)).rejects.toThrow();
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
  });

  it('drops a failed prefetch, so the screen retries and gets the answer', async () => {
    fetchMock.mockImplementationOnce(async () => Response.json({ error: 'Busy' }, { status: 503 }));
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await settle();
    await settle();
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 1 });
    expect(reads()).toHaveLength(2);
  });

  it('passes a prefetch that fails while the screen waits on it to that screen, then asks fresh', async () => {
    fetchMock.mockImplementationOnce(async () => Response.json({ error: 'Not allowed' }, { status: 403 }));
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await expect(payPeriodsApi.comparison(42)).rejects.toThrow('Not allowed');
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 1 });
  });
});

// Writes outside the shared client would skip the read generation, so staff
// code must not call fetch() directly. The employee and kiosk app is a
// separate site that never loads the staff API client or its prefetched reads.
describe('every staff request goes through trackedFetch', () => {
  const src = path.resolve(__dirname, '..');
  const allowed = new Set(['lib/tracked-fetch.ts']);
  const separateSite = /^employee\//;

  function files(dir: string): string[] {
    return readdirSync(dir).flatMap((name) => {
      const full = path.join(dir, name);
      return statSync(full).isDirectory() ? files(full) : [full];
    });
  }

  it('has no bare fetch() call in staff code', () => {
    const offenders = files(src)
      .map((file) => path.relative(src, file).split(path.sep).join('/'))
      .filter((file) => /\.(ts|tsx)$/.test(file) && !/\.test\.tsx?$/.test(file) && !file.startsWith('test-support/'))
      .filter((file) => !allowed.has(file) && !separateSite.test(file))
      .filter((file) => /(^|[^\w.])fetch\(|(globalThis|window)\.fetch\b/.test(readFileSync(path.join(src, file), 'utf8')));
    expect(offenders).toEqual([]);
  });
});
