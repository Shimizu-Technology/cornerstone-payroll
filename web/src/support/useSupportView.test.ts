// @vitest-environment jsdom
import { act, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { useSupportView } from './useSupportView';

afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

describe('useSupportView', () => {
  it('still leaves to the staff site after the grant expires', async () => {
    // The test moves the clock, so a busy machine can't expire the grant before it shows.
    vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout'] });
    const expiresAt = new Date(Date.now() + 30 * 60_000).toISOString();
    vi.stubGlobal('fetch', vi.fn(async () => Response.json({ name: 'Worker', company_id: 1, expires_at: expiresAt, employee_url: null, staff_url: 'https://payroll.example.com' })));
    const replace = vi.fn();
    vi.spyOn(window, 'location', 'get').mockReturnValue({ ...window.location, origin: 'https://emp.example.com', replace } as Location);
    const getToken = async () => 'token';
    const { result } = renderHook(() => useSupportView('https://api.example.com/api/v1', getToken, '/'));

    await act(async () => { await vi.advanceTimersByTimeAsync(0); });
    expect(result.current.grant?.name).toBe('Worker');
    await act(async () => { await vi.advanceTimersByTimeAsync(30 * 60_000); });
    expect(result.current.loadError).toBe('This support view has ended.');
    expect(result.current.grant).toBeNull();

    act(() => { result.current.leave(); });
    expect(replace).toHaveBeenCalledWith('https://payroll.example.com/app');
  });

  it('shows a calm temporary-unavailability message on 403 employee_app_unavailable', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => Response.json(
      { error: 'Employee access is temporarily unavailable. Please try again later.', code: 'employee_app_unavailable' },
      { status: 403 },
    )));
    const getToken = async () => 'token';
    const { result } = renderHook(() => useSupportView('https://api.example.com/api/v1', getToken, '/'));

    await waitFor(() => expect(result.current.loadError).toBe('Employee access is temporarily unavailable. Please try again in a moment.'));
    expect(result.current.grant).toBeNull();
  });
});
