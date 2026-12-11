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

import { apiClient, payPeriodsApi, prefetchReads, PREFETCH_TTL_MS, setAuthToken } from './api';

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
    apiClient.setActiveCompanyId(null);
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  const urls = (): string[] => fetchMock.mock.calls.map(([input, options]) => `${options?.method} ${new URL(String(input)).pathname}`);

  it('hands a prefetched read to the next identical read once, then asks the server again', async () => {
    prefetchReads(() => { void payPeriodsApi.liabilities(42); });
    await vi.waitFor(() => expect(urls()).toEqual(['GET /api/v1/admin/pay_periods/42/payroll_liabilities']));

    await expect(payPeriodsApi.liabilities(42)).resolves.toEqual({ served: 1 });
    expect(fetchMock).toHaveBeenCalledTimes(1);
    await expect(payPeriodsApi.liabilities(42)).resolves.toEqual({ served: 2 });
    expect(fetchMock).toHaveBeenCalledTimes(2);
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

  it('forgets prefetched reads after any write, so a save is never followed by older data', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await payPeriodsApi.approve(42);
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 3 });
  });

  it('keeps prefetched reads across the session-only posts every navigation sends', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await apiClient.post('/cable_ticket');
    await apiClient.post('/activity/heartbeat', {});
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 1 });
  });

  it('forgets prefetched reads at sign-out', async () => {
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    setAuthToken(null);
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 2 });
  });

  it('passes a failed prefetch to the screen that reads it, without an unhandled rejection', async () => {
    fetchMock.mockImplementationOnce(async () => Response.json({ error: 'Not allowed' }, { status: 403 }));
    prefetchReads(() => { void payPeriodsApi.comparison(42); });
    await expect(payPeriodsApi.comparison(42)).rejects.toThrow('Not allowed');
    await expect(payPeriodsApi.comparison(42)).resolves.toEqual({ served: 1 });
  });
});
