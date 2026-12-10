// @vitest-environment jsdom
import { act, cleanup, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { useRemittanceQueueAvailability } from './useRemittanceQueueAvailability';

const availability = vi.hoisted(() => vi.fn());
vi.mock('@/services/remittance-queue', () => ({ remittanceQueueApi: { availability } }));

afterEach(() => {
  cleanup();
  availability.mockReset();
  vi.useRealTimers();
});

describe('useRemittanceQueueAvailability', () => {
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
