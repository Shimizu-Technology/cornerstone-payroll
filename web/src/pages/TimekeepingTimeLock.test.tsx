// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { staffCutoffApi } from '@/services/timekeeping-cutoff';
import { timekeepingPeriodLocksApi } from '@/services/timekeeping-period-locks';
import TimekeepingTimeLock from './TimekeepingTimeLock';

const state = vi.hoisted(() => ({ canLock: true as boolean | undefined, capabilities: [] as string[], activeId: 7 }));
vi.mock('@/contexts/AuthContext', () => {
  const auth = () => ({ isLoading: false, isClient: false, user: { id: 5, role: 'accountant' }, hasCapability: () => false });
  return { useAuth: auth, useOptionalAuth: auth };
});
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: state.activeId, loading: false,
    activeCompany: { id: 7, name: 'Demo Bakery Co', can_lock_time: state.canLock, client_capabilities: state.capabilities },
  }),
}));
vi.mock('@/services/timekeeping-cutoff', async (original) => ({
  ...await original<typeof import('@/services/timekeeping-cutoff')>(),
  staffCutoffApi: { get: vi.fn(), acknowledge: vi.fn(), change: vi.fn() },
}));
vi.mock('@/services/timekeeping-period-locks', () => ({
  timekeepingPeriodLocksApi: { list: vi.fn(), lock: vi.fn(), unlock: vi.fn() },
  clientTimekeepingPeriodLocksApi: { list: vi.fn(), lock: vi.fn(), unlock: vi.fn() },
}));

const renderPage = () => render(
  <MemoryRouter initialEntries={['/companies/7/timekeeping-lock']}>
    <Routes>
      <Route path="/companies/:companyId/timekeeping-lock" element={<TimekeepingTimeLock />} />
      <Route path="/companies/:companyId/timekeeping-review" element={<p>Review page</p>} />
      <Route path="/app" element={<p>Home page</p>} />
    </Routes>
  </MemoryRouter>,
);

beforeEach(() => {
  state.canLock = true;
  state.capabilities = [];
  state.activeId = 7;
  // The cutoff's own answer while a company doesn't use one.
  vi.mocked(staffCutoffApi.get).mockRejectedValue(new ApiError('Not found', 404));
  vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue({ timezone: 'Pacific/Guam', can_lock: true, can_unlock: true, can_correct_locked_time: true, locks: [] });
});
afterEach(() => { cleanup(); vi.resetAllMocks(); });

describe('Time lock page (W-D)', () => {
  it('lets an accountant given the right lock dates, and says nothing about a cutoff that is off', async () => {
    vi.mocked(timekeepingPeriodLocksApi.lock).mockResolvedValue({ lock: {
      id: '31', starts_on: '2026-12-01', ends_on: '2026-12-15', status: 'locked', lock_reason: 'Checked', locked_at: '2026-12-16T10:00:00+10:00',
      locked_by: 'Demo Accountant', locked_by_kind: 'cornerstone', unlock_reason: null, unlocked_at: null, unlocked_by: null, unlocked_by_kind: null,
    } });
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: 'Lock dates' }));
    fireEvent.change(screen.getByLabelText('Lock from'), { target: { value: '2026-12-01' } });
    fireEvent.change(screen.getByLabelText('Lock through'), { target: { value: '2026-12-15' } });
    fireEvent.change(screen.getByLabelText('Lock reason'), { target: { value: 'Checked' } });
    fireEvent.click(screen.getByRole('button', { name: 'Lock these dates' }));
    expect(await screen.findByText('Dec 1 – 15, 2026 is locked.')).toBeTruthy();
    expect(timekeepingPeriodLocksApi.lock).toHaveBeenCalledWith(expect.objectContaining({ starts_on: '2026-12-01', reason: 'Checked' }), expect.any(Function));
    // The cutoff reloads beside the locks.
    await waitFor(() => expect(staffCutoffApi.get).toHaveBeenCalledTimes(2));
    expect(screen.queryByText('Not found')).toBeNull();
  });

  it.each([false, undefined])('sends an accountant without the right home, and asks the API nothing (%s)', (canLock) => {
    state.canLock = canLock;
    renderPage();
    expect(screen.getByText('Home page')).toBeTruthy();
    expect(timekeepingPeriodLocksApi.list).not.toHaveBeenCalled();
    expect(staffCutoffApi.get).not.toHaveBeenCalled();
  });

  it('leaves when another client is selected, and sends people who review shifts to Review shifts', () => {
    state.activeId = 8;
    const view = renderPage();
    expect(screen.getByText('Home page')).toBeTruthy();
    view.unmount();
    state.activeId = 7;
    state.capabilities = ['manage_client_configuration'];
    renderPage();
    expect(screen.getByText('Review page')).toBeTruthy();
  });

  it('says so when the right ended since the page was opened', async () => {
    vi.mocked(timekeepingPeriodLocksApi.list).mockRejectedValue(new ApiError('Forbidden', 403));
    vi.mocked(staffCutoffApi.get).mockRejectedValue(new ApiError('Forbidden', 403));
    renderPage();
    expect(await screen.findByText(/You can’t lock time for this client right now/)).toBeTruthy();
    expect(screen.queryByTestId('time-lock-panel')).toBeNull();
  });
});
