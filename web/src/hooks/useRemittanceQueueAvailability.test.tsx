// @vitest-environment jsdom
import { act, cleanup, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { announceRemittanceQueueChange, useRemittanceQueueAvailability } from './useRemittanceQueueAvailability';

const availability = vi.hoisted(() => vi.fn());
vi.mock('@/services/remittance-queue', () => ({ remittanceQueueApi: { availability } }));

afterEach(() => {
  cleanup();
  availability.mockReset();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe('useRemittanceQueueAvailability', () => {
  it('asks again after a module switch, so turning the queue on shows the link without a reload', async () => {
    availability.mockResolvedValue({ available: false });
    const { result } = renderHook(() => useRemittanceQueueAvailability('1:1', true));
    await waitFor(() => expect(availability).toHaveBeenCalledTimes(1));
    expect(result.current).toBe(false);

    availability.mockResolvedValue({ available: true });
    act(() => announceRemittanceQueueChange());
    await waitFor(() => expect(result.current).toBe(true));
    expect(availability).toHaveBeenCalledTimes(2);
  });

  it('is true only when the server says an eligible client has the queue on, and never asks when not enabled', async () => {
    availability.mockResolvedValue({ available: true });
    const { result } = renderHook(() => useRemittanceQueueAvailability('1:1', true));
    await waitFor(() => expect(result.current).toBe(true));

    availability.mockResolvedValue({ available: false });
    const off = renderHook(() => useRemittanceQueueAvailability('1:2', true));
    await waitFor(() => expect(availability).toHaveBeenCalledTimes(2));
    expect(off.result.current).toBe(false);

    const disabled = renderHook(() => useRemittanceQueueAvailability('1:3', false));
    expect(disabled.result.current).toBe(false);
    expect(availability).toHaveBeenCalledTimes(2);
  });

  it.each([
    ['403 (no payroll access, or another organization)', 403],
    ['404 (a support view)', 404],
    ['401', 401],
    ['422', 422],
  ])('takes %s as the answer: no link, no retry, no focus or online listener', async (_label, status) => {
    vi.useFakeTimers();
    const addListener = vi.spyOn(window, 'addEventListener');
    availability.mockRejectedValue(new ApiError('Refused', status));
    const { result } = renderHook(() => useRemittanceQueueAvailability('1:1', true));
    for (let step = 0; step < 3; step += 1) {
      await act(async () => { await vi.advanceTimersByTimeAsync(20_000); });
    }
    expect(availability).toHaveBeenCalledTimes(1);
    expect(result.current).toBe(false);
    expect(addListener.mock.calls.some(([type]) => type === 'focus' || type === 'online')).toBe(false);
    await act(async () => {
      window.dispatchEvent(new Event('focus'));
      await vi.advanceTimersByTimeAsync(0);
    });
    expect(availability).toHaveBeenCalledTimes(1);
  });

  it.each([
    ['503', new ApiError('Unavailable', 503)],
    ['429', new ApiError('Slow down', 429)],
    ['408', new ApiError('Timed out', 408)],
    ['a dropped connection', new TypeError('Failed to fetch')],
  ])('retries after %s', async (_label, error) => {
    vi.useFakeTimers();
    availability.mockRejectedValueOnce(error).mockResolvedValue({ available: true });
    const { result } = renderHook(() => useRemittanceQueueAvailability('1:1', true));
    await act(async () => { await vi.advanceTimersByTimeAsync(0); });
    expect(result.current).toBe(false);
    await act(async () => { await vi.advanceTimersByTimeAsync(2_000); });
    expect(availability).toHaveBeenCalledTimes(2);
    expect(result.current).toBe(true);
  });

  it('retries a failed check after a pause instead of hiding the link for good', async () => {
    vi.useFakeTimers();
    availability.mockRejectedValueOnce(new Error('offline')).mockResolvedValue({ available: true });
    const { result } = renderHook(() => useRemittanceQueueAvailability('1:1', true));
    await act(async () => { await vi.advanceTimersByTimeAsync(0); });
    expect(result.current).toBe(false);
    expect(availability).toHaveBeenCalledTimes(1);

    await act(async () => { await vi.advanceTimersByTimeAsync(2_000); });
    expect(availability).toHaveBeenCalledTimes(2);
    expect(result.current).toBe(true);
  });

  it('retries when the window regains focus after a failure, and stops retrying on a timer after a few tries', async () => {
    vi.useFakeTimers();
    availability.mockRejectedValue(new Error('offline'));
    const { result } = renderHook(() => useRemittanceQueueAvailability('1:1', true));
    // Each retry re-renders before the next timer starts, so advance one step at a time.
    for (let step = 0; step < 6; step += 1) {
      await act(async () => { await vi.advanceTimersByTimeAsync(20_000); });
    }
    // The first try plus three timed retries, then no more until something changes.
    expect(availability).toHaveBeenCalledTimes(4);

    availability.mockResolvedValue({ available: true });
    await act(async () => {
      window.dispatchEvent(new Event('focus'));
      await vi.advanceTimersByTimeAsync(0);
    });
    expect(availability).toHaveBeenCalledTimes(5);
    expect(result.current).toBe(true);
  });
});
