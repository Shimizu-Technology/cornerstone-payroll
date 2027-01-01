// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import api, { ApiError } from '@/services/api';
import TimekeepingShiftReview from '@/pages/TimekeepingShiftReview';
import TimekeepingTimeLock from '@/pages/TimekeepingTimeLock';
import { staffCutoffApi } from '@/services/timekeeping-cutoff';
import { timekeepingPeriodLocksApi, type TimekeepingPeriodLock } from '@/services/timekeeping-period-locks';
import { timekeepingReviewsApi } from '@/services/timekeeping-reviews';

// WG-Fix-2: an organization admin who isn't in any review group still reaches Time lock on Review
// shifts (Timekeeping::LockAuthority lets organization admins always lock), while shifts stay hidden.
const state = vi.hoisted(() => ({ canLock: false as boolean | undefined, capabilities: [] as string[] }));
vi.mock('@/contexts/AuthContext', () => {
  const auth = () => ({ isLoading: false, isClient: false, user: { id: 5, role: 'org_admin' }, hasCapability: () => false });
  return { useAuth: auth, useOptionalAuth: auth };
});
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: 7, loading: false,
    activeCompany: { id: 7, name: 'Demo Bakery Co', can_lock_time: state.canLock, client_capabilities: state.capabilities },
  }),
}));
vi.mock('@/services/timekeeping-reviews', async (original) => ({
  ...await original<typeof import('@/services/timekeeping-reviews')>(),
  timekeepingReviewsApi: {
    getWorkspace: vi.fn(), getShiftDetail: vi.fn(), bulkDecide: vi.fn(), createDecision: vi.fn(),
    createCorrection: vi.fn(), attestException: vi.fn(), listBatches: vi.fn(), undoBatch: vi.fn(),
  },
}));
vi.mock('@/services/timekeeping-cutoff', async (original) => ({
  ...await original<typeof import('@/services/timekeeping-cutoff')>(),
  staffCutoffApi: { get: vi.fn(), acknowledge: vi.fn(), change: vi.fn() },
}));
vi.mock('@/services/timekeeping-period-locks', () => ({
  timekeepingPeriodLocksApi: { list: vi.fn(), lock: vi.fn(), unlock: vi.fn() },
  clientTimekeepingPeriodLocksApi: { list: vi.fn(), lock: vi.fn(), unlock: vi.fn() },
}));

const NOT_IN_GROUP = 'You are not assigned to any timekeeping review group for this company.';
const lockRow = (status: 'locked' | 'unlocked'): TimekeepingPeriodLock => ({
  id: '31', starts_on: '2026-12-01', ends_on: '2026-12-15', status, lock_reason: 'Checked', locked_at: '2026-12-16T10:00:00+10:00',
  locked_by: 'Demo Admin', locked_by_kind: 'cornerstone',
  unlock_reason: status === 'unlocked' ? 'Late fix' : null, unlocked_at: status === 'unlocked' ? '2026-12-16T11:00:00+10:00' : null,
  unlocked_by: status === 'unlocked' ? 'Demo Admin' : null, unlocked_by_kind: status === 'unlocked' ? 'cornerstone' : null,
});
const locksList = (locks: TimekeepingPeriodLock[]) => ({ timezone: 'Pacific/Guam', can_lock: true, can_unlock: true, can_correct_locked_time: true, locks });

function TabLinks() {
  const navigate = useNavigate();
  return (
    <>
      <button type="button" onClick={() => navigate('/companies/7/timekeeping-review?tab=report')}>To report</button>
      <button type="button" onClick={() => navigate('/companies/7/timekeeping-review')}>To review</button>
    </>
  );
}

const renderAt = (path: string) => render(
  <MemoryRouter initialEntries={[path]}>
    <TabLinks />
    <Routes>
      <Route path="/companies/:companyId/timekeeping-lock" element={<TimekeepingTimeLock />} />
      <Route path="/companies/:companyId/timekeeping-review" element={<TimekeepingShiftReview />} />
      <Route path="/app" element={<p>Home page</p>} />
    </Routes>
  </MemoryRouter>,
);

beforeEach(() => {
  state.canLock = false;
  state.capabilities = ['manage_client_configuration', 'manage_time_tracking_lock'];
  vi.spyOn(api, 'getActiveCompanyId').mockReturnValue(7);
  vi.mocked(timekeepingReviewsApi.getWorkspace).mockRejectedValue(
    new ApiError(NOT_IN_GROUP, 403, undefined, { code: 'reviewer_scope_required' }),
  );
  vi.mocked(staffCutoffApi.get).mockRejectedValue(new ApiError('Not found', 404));
  vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue(locksList([]));
});
afterEach(() => { cleanup(); vi.restoreAllMocks(); vi.resetAllMocks(); });

describe('Review shifts for someone outside every review group (WG-Fix-2)', () => {
  it('takes an organization admin from Time lock to a working Time lock card that locks and unlocks dates, with shifts hidden', async () => {
    vi.mocked(timekeepingPeriodLocksApi.lock).mockResolvedValue({ lock: lockRow('locked') });
    vi.mocked(timekeepingPeriodLocksApi.unlock).mockResolvedValue({ lock: lockRow('unlocked') });
    renderAt('/companies/7/timekeeping-lock');

    expect(await screen.findByRole('heading', { level: 1, name: 'Review shifts' })).toBeTruthy();
    const notice = await screen.findByText(/You aren’t assigned to review this client’s teams, so its shifts don’t show here/);
    expect(notice.textContent).toContain('You can still lock its time below.');
    expect(notice.closest('[role="alert"]')).toBeNull();
    const card = await screen.findByTestId('time-lock-panel');

    fireEvent.click(await within(card).findByRole('button', { name: 'Lock dates' }));
    fireEvent.change(within(card).getByLabelText('Lock from'), { target: { value: '2026-12-01' } });
    fireEvent.change(within(card).getByLabelText('Lock through'), { target: { value: '2026-12-15' } });
    fireEvent.change(within(card).getByLabelText('Lock reason'), { target: { value: 'Checked' } });
    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue(locksList([lockRow('locked')]));
    fireEvent.click(within(card).getByRole('button', { name: 'Lock these dates' }));
    expect(await within(card).findByText('Dec 1 – 15, 2026 is locked.')).toBeTruthy();
    expect(timekeepingPeriodLocksApi.lock).toHaveBeenCalledWith(expect.objectContaining({ starts_on: '2026-12-01', ends_on: '2026-12-15' }), expect.any(Function));

    fireEvent.click(await within(card).findByRole('button', { name: 'Unlock Dec 1 – 15, 2026' }));
    fireEvent.change(await screen.findByLabelText('Unlock reason'), { target: { value: 'Late fix' } });
    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue(locksList([lockRow('unlocked')]));
    fireEvent.click(screen.getByRole('button', { name: 'Unlock' }));
    await waitFor(() => expect(timekeepingPeriodLocksApi.unlock).toHaveBeenCalledWith('31', expect.objectContaining({ reason: 'Late fix' }), expect.any(Function)));

    // Shifts stay hidden: no queue, no shift opened.
    expect(screen.queryByRole('region', { name: 'Shift summary' })).toBeNull();
    expect(timekeepingReviewsApi.getShiftDetail).not.toHaveBeenCalled();
  });

  it('shows the card to staff given time-lock rights for the client (can_lock_time)', async () => {
    state.capabilities = ['manage_client_configuration'];
    state.canLock = true;
    renderAt('/companies/7/timekeeping-review');
    expect(await screen.findByTestId('time-lock-panel')).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Lock dates' })).toBeTruthy();
  });

  it('keeps the plain refusal for someone who may not lock time, and asks the locks API nothing', async () => {
    state.capabilities = ['manage_client_configuration'];
    renderAt('/companies/7/timekeeping-review');
    expect(await screen.findByText(NOT_IN_GROUP)).toBeTruthy();
    expect(screen.queryByTestId('time-lock-panel')).toBeNull();
    expect(timekeepingPeriodLocksApi.list).not.toHaveBeenCalled();
  });

  it('keeps the plain refusal for any other 403', async () => {
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockRejectedValue(new ApiError('Not allowed here.', 403, undefined, { code: 'forbidden' }));
    renderAt('/companies/7/timekeeping-review');
    expect(await screen.findByText('Not allowed here.')).toBeTruthy();
    expect(screen.queryByTestId('time-lock-panel')).toBeNull();
  });

  it('falls back to the plain refusal when the server says this person may not see locked dates', async () => {
    vi.mocked(timekeepingPeriodLocksApi.list).mockRejectedValue(new ApiError('Forbidden', 403));
    vi.mocked(staffCutoffApi.get).mockRejectedValue(new ApiError('Forbidden', 403));
    renderAt('/companies/7/timekeeping-review');
    await waitFor(() => expect(screen.queryByText(/You can still lock its time below/)).toBeNull());
    expect(await screen.findByText(NOT_IN_GROUP)).toBeTruthy();
    expect(screen.queryByTestId('time-lock-panel')).toBeNull();
  });

  it('offers the card again on the next load after the server once said no (tab switch)', async () => {
    vi.mocked(timekeepingPeriodLocksApi.list).mockRejectedValueOnce(new ApiError('Forbidden', 403));
    renderAt('/companies/7/timekeeping-review');
    await waitFor(() => expect(screen.queryByTestId('time-lock-panel')).toBeNull());
    expect(await screen.findByText(NOT_IN_GROUP)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'To report' }));
    fireEvent.click(screen.getByRole('button', { name: 'To review' }));
    expect(await screen.findByTestId('time-lock-panel')).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Lock dates' })).toBeTruthy();
  });
});
