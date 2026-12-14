// @vitest-environment jsdom
import { cleanup, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { useAccountingHandoffAvailability } from './useAccountingHandoffAvailability';

const availability = vi.hoisted(() => vi.fn());
vi.mock('@/services/accounting-handoff', () => ({ accountingHandoffApi: { availability } }));

afterEach(() => {
  cleanup();
  availability.mockReset();
});

describe('useAccountingHandoffAvailability', () => {
  it('is true only when the server says the log is available', async () => {
    availability.mockResolvedValue({ available: true });
    const { result } = renderHook(() => useAccountingHandoffAvailability(1, true));

    await waitFor(() => expect(result.current).toBe(true));
  });

  it('stays false when unavailable, on failure, or when not enabled', async () => {
    availability.mockResolvedValue({ available: false });
    const off = renderHook(() => useAccountingHandoffAvailability(1, true));
    await waitFor(() => expect(availability).toHaveBeenCalledTimes(1));
    expect(off.result.current).toBe(false);

    availability.mockRejectedValue(new Error('offline'));
    const failed = renderHook(() => useAccountingHandoffAvailability(2, true));
    await waitFor(() => expect(availability).toHaveBeenCalledTimes(2));
    expect(failed.result.current).toBe(false);

    const disabled = renderHook(() => useAccountingHandoffAvailability(3, false));
    expect(disabled.result.current).toBe(false);
    expect(availability).toHaveBeenCalledTimes(2);
  });
});
