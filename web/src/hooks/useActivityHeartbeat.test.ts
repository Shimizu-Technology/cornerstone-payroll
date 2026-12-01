// @vitest-environment jsdom
import { cleanup, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { HEARTBEAT_STORAGE_KEY, useActivityHeartbeat } from './useActivityHeartbeat';

const mocks = vi.hoisted(() => ({
  heartbeat: vi.fn(),
  pathname: '/employees',
  user: { id: 42, role: 'manager' },
  activeCompanyId: 10 as number | null,
}));

vi.mock('react-router', async (importOriginal) => {
  const actual = await importOriginal<typeof import('react-router')>();
  return {
    ...actual,
    useLocation: () => ({ pathname: mocks.pathname }),
  };
});

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: mocks.user, isAuthenticated: true }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: mocks.activeCompanyId }),
}));

vi.mock('@/services/activity', () => ({
  activityApi: {
    heartbeat: mocks.heartbeat,
  },
}));

vi.mock('@/support/grant', () => ({
  supportToken: null,
}));

describe('useActivityHeartbeat', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-11-30T10:00:00Z'));
    mocks.heartbeat.mockReset().mockResolvedValue(undefined);
    mocks.pathname = '/employees';
    mocks.user = { id: 42, role: 'manager' };
    mocks.activeCompanyId = 10;
    window.localStorage.clear();
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it('coalesces heartbeats across tabs using localStorage timestamp', () => {
    const tab1 = renderHook(() => useActivityHeartbeat());
    const tab2 = renderHook(() => useActivityHeartbeat());

    // Advance past route debounce (1500ms); tab 1 writes to localStorage so tab 2 skips.
    vi.advanceTimersByTime(1600);
    expect(mocks.heartbeat).toHaveBeenCalledTimes(1);
    expect(mocks.heartbeat).toHaveBeenCalledWith({
      area: 'employees',
      company_id: 10,
      pay_period_id: null,
    });

    const stored = JSON.parse(window.localStorage.getItem(HEARTBEAT_STORAGE_KEY) || '{}');
    expect(stored.key).toBe('42:employees:10:none');

    // Advance to the next 2-minute interval: only one of the two tabs should send.
    vi.advanceTimersByTime(120_000);
    expect(mocks.heartbeat).toHaveBeenCalledTimes(2);

    tab1.unmount();
    tab2.unmount();
  });

  it('continues sending heartbeats gracefully when localStorage throws', () => {
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => {
      throw new Error('SecurityError');
    });
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new Error('QuotaExceededError');
    });

    const { unmount } = renderHook(() => useActivityHeartbeat());
    vi.advanceTimersByTime(1600);
    expect(mocks.heartbeat).toHaveBeenCalledTimes(1);
    unmount();
  });
});
