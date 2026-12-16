import { afterEach, describe, expect, it, vi } from 'vitest';
import { kioskApi, KioskApiError, KioskNetworkError } from '../kiosk-api';

describe('kiosk-api transport and error parsing', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.useRealTimers();
  });

  it('keeps response details without code/error and falls back to the Retry-After header', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(
      JSON.stringify({ code: 'pin_retry_delay', error: 'Wait before trying again', failures: 4, extra: 'kept' }),
      { status: 429, headers: { 'Content-Type': 'application/json', 'Retry-After': '10' } },
    )));

    await expect(kioskApi.startSession('dev-tok', null, '123456')).rejects.toMatchObject({
      name: 'KioskApiError',
      status: 429,
      code: 'pin_retry_delay',
      retryAfterSeconds: 10,
      details: { failures: 4, extra: 'kept' },
    });
  });

  it('normalizes non-object JSON error payloads instead of throwing TypeError', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(
      'null',
      { status: 500, headers: { 'Content-Type': 'application/json' } },
    )));

    await expect(kioskApi.status('dev-tok')).rejects.toSatisfy(
      (err: unknown) => err instanceof KioskApiError && err.status === 500 && err.code === 'kiosk_error' && Object.keys(err.details).length === 0,
    );
  });

  it('throws KioskNetworkError when a 2xx response body is not valid JSON', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(
      '<html>captive portal</html>',
      { status: 200, headers: { 'Content-Type': 'text/html' } },
    )));

    await expect(kioskApi.status('dev-tok')).rejects.toBeInstanceOf(KioskNetworkError);
  });

  it('aborts after the 10-second timeout and throws KioskNetworkError with timedOut=true', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('fetch', vi.fn((_url: string, init?: RequestInit) => new Promise((_resolve, reject) => {
      init?.signal?.addEventListener('abort', () => {
        reject(new DOMException('The operation was aborted.', 'AbortError'));
      });
    })));

    const pending = kioskApi.status('dev-tok');
    const assertion = expect(pending).rejects.toMatchObject({
      name: 'KioskNetworkError',
      timedOut: true,
    });
    await vi.advanceTimersByTimeAsync(10_000);
    await assertion;
  });

  it('sends sessions/end with keepalive so a page change cannot cancel it, and other calls without', async () => {
    const fetchMock = vi.fn().mockImplementation(() => Promise.resolve(new Response('{}', { status: 202, headers: { 'Content-Type': 'application/json' } })));
    vi.stubGlobal('fetch', fetchMock);

    await kioskApi.endSession('dev-tok', 'sess-tok');
    await kioskApi.extendSession('dev-tok', 'sess-tok');

    expect(fetchMock.mock.calls[0][0]).toMatch(/\/kiosk\/sessions\/end$/);
    expect(fetchMock.mock.calls[0][1]).toMatchObject({ method: 'POST', keepalive: true });
    expect(fetchMock.mock.calls[1][1]).not.toHaveProperty('keepalive');
  });
});
