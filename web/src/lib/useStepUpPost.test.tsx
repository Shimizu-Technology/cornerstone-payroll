// @vitest-environment jsdom
import { renderHook } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { STEP_UP_INCOMPLETE_MESSAGE } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';
import { STEP_UP_CANCELLED_MESSAGE, useStepUpPost, useStepUpPut } from './useStepUpPost';

const mocks = vi.hoisted(() => ({ fetch: vi.fn(), cancelled: false }));
vi.mock('@/lib/tracked-fetch', async (original) => ({ ...(await original<object>()), trackedFetch: mocks.fetch }));
vi.mock('@clerk/react/errors', () => ({ isReverificationCancelledError: () => mocks.cancelled }));

const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });

describe('useStepUpPost', () => {
  beforeEach(() => { mocks.fetch.mockReset(); mocks.cancelled = false; });

  it('posts JSON and returns the answer', async () => {
    mocks.fetch.mockResolvedValue(reply(201, { lock: { id: '4' } }));
    const { result } = renderHook(() => useStepUpPost());
    await expect(result.current('/admin/timekeeping_period_locks', { reason: 'Checked' })).resolves.toEqual({ lock: { id: '4' } });
    const [url, init] = mocks.fetch.mock.calls[0];
    expect(url).toMatch(/\/admin\/timekeeping_period_locks$/);
    expect(init).toMatchObject({ method: 'POST', body: JSON.stringify({ reason: 'Checked' }) });
  });

  it('puts JSON the same way', async () => {
    mocks.fetch.mockResolvedValue(reply(200, { ok: true }));
    const { result } = renderHook(() => useStepUpPut());
    await expect(result.current('/admin/pay_schedule_settings', { days: 2 })).resolves.toEqual({ ok: true });
    expect(mocks.fetch.mock.calls[0][1]).toMatchObject({ method: 'PUT', body: JSON.stringify({ days: 2 }) });
  });

  it('throws the server message with its status and body, so callers can read the code', async () => {
    mocks.fetch.mockResolvedValue(reply(409, { code: 'cutoff_changed', error: 'Someone else changed this cutoff.' }));
    const { result } = renderHook(() => useStepUpPost());
    const error = await result.current('/x', {}).catch((problem: unknown) => problem);
    expect(error).toBeInstanceOf(ApiError);
    expect(error).toMatchObject({ status: 409, message: expect.stringContaining('Someone else changed this cutoff'), data: { code: 'cutoff_changed' } });
  });

  it.each([['POST', useStepUpPost], ['PUT', useStepUpPut]] as const)('warns that a %s may have saved when the connection drops', async (_method, useSend) => {
    mocks.fetch.mockRejectedValue(new TypeError('Failed to fetch'));
    const { result } = renderHook(() => useSend());
    const error = await result.current('/x', {}).catch((problem: unknown) => problem);
    expect(error).toBeInstanceOf(ApiError);
    expect(error).toMatchObject({ status: 0, message: expect.stringContaining('whether your changes were saved before trying again') });
  });

  it('says in plain words when the sign-in check was not finished or was cancelled', async () => {
    mocks.fetch.mockResolvedValueOnce(reply(403, { clerk_error: { reason: 'reverification-error' } }));
    const { result } = renderHook(() => useStepUpPost());
    await expect(result.current('/x', {})).rejects.toMatchObject({ status: 403, message: STEP_UP_INCOMPLETE_MESSAGE });

    mocks.cancelled = true;
    mocks.fetch.mockRejectedValueOnce(new Error('cancelled'));
    await expect(result.current('/x', {})).rejects.toMatchObject({ status: 403, message: STEP_UP_CANCELLED_MESSAGE });
  });
});
