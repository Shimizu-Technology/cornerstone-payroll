// @vitest-environment jsdom
import { act, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { timekeepingKiosksApi, type CheckWorkerPinResponse } from '@/services/timekeeping-kiosks';
import { useStaffPinCheck } from './useStaffPinCheck';

vi.mock('@/services/timekeeping-kiosks', () => ({ timekeepingKiosksApi: { checkWorkerPin: vi.fn() } }));

const IN_USE = 'That PIN is already in use at this company. Pick a different one.';

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((res) => { resolve = res; });
  return { promise, resolve };
}

function renderCheck(initial: { employeeId: string | null; pin: string }) {
  return renderHook(({ employeeId, pin }) => useStaffPinCheck(employeeId, pin, 6), { initialProps: initial });
}

afterEach(() => { vi.clearAllMocks(); });

describe('useStaffPinCheck', () => {
  it('waits for a fresh answer when the same PIN is typed again', async () => {
    const check = vi.mocked(timekeepingKiosksApi.checkWorkerPin);
    check.mockResolvedValueOnce({ available: true });
    const hook = renderCheck({ employeeId: '21', pin: '123456' });
    await waitFor(() => expect(hook.result.current.check).toEqual({ state: 'ok' }));

    hook.rerender({ employeeId: '21', pin: '12345' });
    expect(hook.result.current.check).toEqual({ state: 'idle' });

    const second = deferred<CheckWorkerPinResponse>();
    check.mockReturnValueOnce(second.promise);
    hook.rerender({ employeeId: '21', pin: '123456' });
    expect(hook.result.current.check).toEqual({ state: 'checking' });
    await act(async () => { second.resolve({ available: false, code: 'pin_in_use', error: IN_USE }); });
    expect(hook.result.current.check).toEqual({ state: 'problem', message: IN_USE });
    expect(check).toHaveBeenCalledTimes(2);
  });

  it('rechecks after the check is turned off and on, as when the dialog closes or the choice changes', async () => {
    const check = vi.mocked(timekeepingKiosksApi.checkWorkerPin);
    check.mockResolvedValueOnce({ available: false, code: 'pin_in_use', error: IN_USE });
    const hook = renderCheck({ employeeId: '21', pin: '482917' });
    await waitFor(() => expect(hook.result.current.check.state).toBe('problem'));

    hook.rerender({ employeeId: null, pin: '482917' });
    expect(hook.result.current.check).toEqual({ state: 'idle' });
    const second = deferred<CheckWorkerPinResponse>();
    check.mockReturnValueOnce(second.promise);
    hook.rerender({ employeeId: '21', pin: '482917' });
    // No stale red error while the new check runs.
    expect(hook.result.current.check).toEqual({ state: 'checking' });
    await act(async () => { second.resolve({ available: true }); });
    expect(hook.result.current.check).toEqual({ state: 'ok' });
  });

  it('drops a save refusal for a PIN that is no longer in the box', async () => {
    vi.mocked(timekeepingKiosksApi.checkWorkerPin).mockResolvedValue({ available: true });
    const hook = renderCheck({ employeeId: '21', pin: '111111' });
    await waitFor(() => expect(hook.result.current.check).toEqual({ state: 'ok' }));

    act(() => { hook.result.current.refuse('21', '739184', IN_USE); });
    act(() => { hook.result.current.refuse('22', '111111', IN_USE); });
    expect(hook.result.current.check).toEqual({ state: 'ok' });

    act(() => { hook.result.current.refuse('21', '111111', IN_USE); });
    expect(hook.result.current.check).toEqual({ state: 'problem', message: IN_USE });
  });

  it('keeps Save off with the reason when checks are rate limited, and allows Save when a check just fails', async () => {
    const limited = 'Too many PIN checks. Wait a minute, then try again.';
    vi.mocked(timekeepingKiosksApi.checkWorkerPin)
      .mockRejectedValueOnce(new ApiError(limited, 429, undefined, { code: 'pin_check_rate_limited', error: limited }))
      .mockRejectedValueOnce(new Error('offline'));
    const hook = renderCheck({ employeeId: '21', pin: '246810' });
    await waitFor(() => expect(hook.result.current.check).toEqual({ state: 'problem', message: limited }));

    hook.rerender({ employeeId: '21', pin: '246811' });
    await waitFor(() => expect(hook.result.current.check).toEqual({ state: 'ok' }));
  });
});
