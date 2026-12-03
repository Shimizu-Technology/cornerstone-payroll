// @vitest-environment jsdom
import { afterEach, expect, it, vi } from 'vitest';
import { w4AssistedApi } from './w4-assisted';

afterEach(() => {
  vi.unstubAllGlobals();
});

it('keeps handoff cleanup first-party and omits cookies when cancelling by session token', async () => {
  const fetchMock = vi.fn(async () => new Response(null, { status: 204 }));
  vi.stubGlobal('fetch', fetchMock);

  await w4AssistedApi.abortGrant('launch_handle', 'cancelled');
  await w4AssistedApi.redeemGrant('launch_handle');
  await w4AssistedApi.cancelSession('rotated_token', { keepalive: true });

  expect(fetchMock).toHaveBeenNthCalledWith(1, '/api/v1/assisted_w4/sessions/abort', expect.objectContaining({
    credentials: 'same-origin', keepalive: true,
    headers: expect.objectContaining({ 'X-Assisted-W4-Grant': 'launch_handle' }),
  }));
  expect(fetchMock).toHaveBeenNthCalledWith(2, '/api/v1/assisted_w4/sessions/redeem', expect.objectContaining({
    credentials: 'same-origin',
  }));
  expect(fetchMock).toHaveBeenNthCalledWith(3, '/api/v1/assisted_w4/sessions/cancel', expect.objectContaining({
    credentials: 'omit', keepalive: true,
    headers: expect.objectContaining({ 'X-Assisted-W4-Session': 'rotated_token' }),
  }));
});
