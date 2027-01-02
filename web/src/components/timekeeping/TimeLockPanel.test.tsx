// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TimeLockPanel } from '@/components/timekeeping/TimeLockPanel';
import type { CutoffWorkspace, TimekeepingCutoffApi } from '@/services/timekeeping-cutoff';
import {
  clientTimekeepingPeriodLocksApi,
  timekeepingPeriodLocksApi,
  type TimekeepingPeriodLock,
  type TimekeepingPeriodLocksWorkspace,
} from '@/services/timekeeping-period-locks';

vi.mock('@/services/timekeeping-period-locks', () => ({
  timekeepingPeriodLocksApi: { list: vi.fn(), lock: vi.fn(), unlock: vi.fn() },
  clientTimekeepingPeriodLocksApi: { list: vi.fn(), lock: vi.fn(), unlock: vi.fn() },
}));

const lock = (over: Partial<TimekeepingPeriodLock> = {}): TimekeepingPeriodLock => ({
  id: '15', starts_on: '2026-11-16', ends_on: '2026-11-30', status: 'locked', lock_reason: 'Pay run checked',
  locked_at: '2026-12-01T10:00:00+10:00', locked_by: 'Demo Admin', locked_by_kind: 'cornerstone', unlock_reason: null, unlocked_at: null,
  unlocked_by: null, unlocked_by_kind: null, ...over,
});
const locks = (over: Partial<TimekeepingPeriodLocksWorkspace> = {}): TimekeepingPeriodLocksWorkspace => ({
  timezone: 'Pacific/Guam', can_lock: true, can_unlock: true, can_correct_locked_time: true, locks: [], ...over,
});
const cutoff: CutoffWorkspace = {
  enabled: true, can_manage: false, notice: null,
  cutoff: {
    period: { id: 143, start_date: '2026-12-01', end_date: '2026-12-15', pay_date: '2026-12-20' },
    cutoff_at: '2026-12-17T17:00:00+10:00', policy_cutoff_at: null, source: 'policy', state: 'scheduled', stage: 'none',
    notice_version: 0, time_zone: 'Pacific/Guam', pending_approval_count: 2, pending_approval_scope: 'company',
  },
};
const cutoffApi = (workspace: CutoffWorkspace = cutoff) =>
  ({ get: vi.fn().mockResolvedValue(workspace), acknowledge: vi.fn(), change: vi.fn() }) satisfies TimekeepingCutoffApi;

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['Date'], now: new Date('2026-12-16T10:00:00+10:00') });
  vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue(locks());
});
afterEach(() => { cleanup(); vi.useRealTimers(); vi.resetAllMocks(); });

describe('TimeLockPanel (W-D)', () => {
  it('shows the cutoff and locked dates in one card, and starts the lock form with the finished pay period', async () => {
    vi.mocked(timekeepingPeriodLocksApi.lock).mockResolvedValue({ lock: lock() });
    const onLocksChanged = vi.fn();
    render(<TimeLockPanel audience="staff" cutoffApi={cutoffApi()} cutoffEnabled showLocks onLocksChanged={onLocksChanged} />);

    const card = screen.getByTestId('time-lock-panel');
    expect(await within(card).findByRole('heading', { name: 'Time cutoff' })).toBeTruthy();
    expect(await within(card).findByRole('heading', { name: 'Locked dates' })).toBeTruthy();
    expect(screen.queryByLabelText('Lock from')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Lock dates' }));
    expect((screen.getByLabelText('Lock from') as HTMLInputElement).value).toBe('2026-12-01');
    expect((screen.getByLabelText('Lock through') as HTMLInputElement).value).toBe('2026-12-15');
    fireEvent.change(screen.getByLabelText('Lock reason'), { target: { value: ' Checked ' } });
    fireEvent.click(screen.getByRole('button', { name: 'Lock these dates' }));

    expect(await screen.findByText('Dec 1 – 15, 2026 is locked.')).toBeTruthy();
    expect(timekeepingPeriodLocksApi.lock).toHaveBeenCalledWith(
      expect.objectContaining({ starts_on: '2026-12-01', ends_on: '2026-12-15', reason: 'Checked' }), expect.any(Function),
    );
    expect(onLocksChanged).toHaveBeenCalledTimes(1);
    expect(screen.queryByLabelText('Lock from')).toBeNull();
  });

  it.each([
    { scenario: 'prefills untouched dates', edits: [], from: '2026-12-01', through: '2026-12-15' },
    { scenario: 'preserves a custom start', edits: ['2026-12-03'], from: '2026-12-03', through: '' },
    { scenario: 'respects a cleared start', edits: ['2026-12-03', ''], from: '', through: '' },
  ])('$scenario when the cutoff loads after opening Lock dates', async ({ edits, from, through }) => {
    const api = cutoffApi();
    let resolveCutoff!: (workspace: CutoffWorkspace) => void;
    api.get.mockReturnValueOnce(new Promise<CutoffWorkspace>((resolve) => { resolveCutoff = resolve; }));
    render(<TimeLockPanel audience="staff" cutoffApi={api} cutoffEnabled showLocks onLocksChanged={vi.fn()} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Lock dates' }));
    const start = screen.getByLabelText<HTMLInputElement>('Lock from');
    const end = screen.getByLabelText<HTMLInputElement>('Lock through');
    expect(start.value).toBe('');
    expect(end.value).toBe('');
    for (const value of edits) fireEvent.change(start, { target: { value } });

    await act(async () => { resolveCutoff(cutoff); });
    expect(screen.getByRole('heading', { name: 'Time cutoff' })).toBeTruthy();
    expect(start.value).toBe(from);
    expect(end.value).toBe(through);
  });

  it('leaves the dates blank while the pay period is still running or is already locked', async () => {
    vi.setSystemTime(new Date('2026-12-15T10:00:00+10:00'));
    const view = render(<TimeLockPanel audience="staff" cutoffApi={cutoffApi()} cutoffEnabled showLocks onLocksChanged={vi.fn()} />);
    await screen.findByRole('heading', { name: 'Time cutoff' });
    fireEvent.click(await screen.findByRole('button', { name: 'Lock dates' }));
    expect((screen.getByLabelText('Lock from') as HTMLInputElement).value).toBe('');
    view.unmount();

    vi.setSystemTime(new Date('2026-12-16T10:00:00+10:00'));
    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue(locks({ locks: [lock({ starts_on: '2026-12-01', ends_on: '2026-12-15' })] }));
    render(<TimeLockPanel audience="staff" cutoffApi={cutoffApi()} cutoffEnabled showLocks onLocksChanged={vi.fn()} />);
    await screen.findByRole('heading', { name: 'Time cutoff' });
    fireEvent.click(await screen.findByRole('button', { name: 'Lock dates' }));
    expect((screen.getByLabelText('Lock from') as HTMLInputElement).value).toBe('');
  });

  it('unlocks with a reason and keeps past locks under History', async () => {
    const history = lock({ id: '9', starts_on: '2026-11-01', ends_on: '2026-11-15', status: 'unlocked', unlock_reason: 'Missed punch', unlocked_at: '2026-11-20T09:00:00+10:00', unlocked_by: 'Demo Lead' });
    vi.mocked(timekeepingPeriodLocksApi.list)
      .mockResolvedValueOnce(locks({ locks: [lock(), history] }))
      .mockResolvedValue(locks({ locks: [lock({ status: 'unlocked', unlock_reason: 'Late correction', unlocked_by: 'Demo Admin' }), history] }));
    vi.mocked(timekeepingPeriodLocksApi.unlock).mockResolvedValue({ lock: lock({ status: 'unlocked' }) });
    render(<TimeLockPanel audience="staff" showLocks onLocksChanged={vi.fn()} />);

    expect((await screen.findByText(/Unlocked by Demo Lead on Nov 20, 2026: Missed punch/))).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Unlock Nov 16 – 30, 2026' }));
    const dialog = await screen.findByRole('dialog', { name: 'Unlock Nov 16 – 30, 2026' });
    const confirm = within(dialog).getByRole('button', { name: 'Unlock' }) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);
    fireEvent.change(within(dialog).getByLabelText('Unlock reason'), { target: { value: 'Late correction' } });
    fireEvent.click(confirm);
    expect(await screen.findByText('Nov 16 – 30, 2026 is open for changes again.')).toBeTruthy();
    expect(timekeepingPeriodLocksApi.unlock).toHaveBeenCalledWith('15', expect.objectContaining({ reason: 'Late correction' }), expect.any(Function));
  });

  it('says when a retried lock comes back already unlocked, instead of calling the dates locked', async () => {
    const unlocked = lock({ id: '21', starts_on: '2026-12-01', ends_on: '2026-12-15', status: 'unlocked', unlocked_by: 'Demo Lead', unlock_reason: 'Late punch' });
    vi.mocked(timekeepingPeriodLocksApi.lock).mockResolvedValue({ lock: unlocked });
    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValueOnce(locks()).mockResolvedValue(locks({ locks: [unlocked] }));
    render(<TimeLockPanel audience="staff" cutoffApi={cutoffApi()} cutoffEnabled showLocks onLocksChanged={vi.fn()} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Lock dates' }));
    fireEvent.change(screen.getByLabelText('Lock from'), { target: { value: '2026-12-01' } });
    fireEvent.change(screen.getByLabelText('Lock through'), { target: { value: '2026-12-15' } });
    fireEvent.change(screen.getByLabelText('Lock reason'), { target: { value: 'Checked' } });
    fireEvent.click(screen.getByRole('button', { name: 'Lock these dates' }));

    expect(await screen.findByText('Dec 1 – 15, 2026 was locked, but someone has unlocked it since.')).toBeTruthy();
    expect(screen.queryByText('Dec 1 – 15, 2026 is locked.')).toBeNull();
    expect(timekeepingPeriodLocksApi.lock).toHaveBeenCalledTimes(1);
  });

  it('says another lock still covers the dates after an unlock, when one does', async () => {
    const successor = lock({ id: '22', starts_on: '2026-11-20', ends_on: '2026-11-30' });
    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValueOnce(locks({ locks: [lock()] }))
      .mockResolvedValue(locks({ locks: [successor, lock({ status: 'unlocked', unlock_reason: 'Fix', unlocked_by: 'Demo Admin' })] }));
    vi.mocked(timekeepingPeriodLocksApi.unlock).mockResolvedValue({ lock: lock({ status: 'unlocked' }) });
    render(<TimeLockPanel audience="staff" showLocks onLocksChanged={vi.fn()} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Unlock Nov 16 – 30, 2026' }));
    const dialog = await screen.findByRole('dialog', { name: 'Unlock Nov 16 – 30, 2026' });
    fireEvent.change(within(dialog).getByLabelText('Unlock reason'), { target: { value: 'Fix' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Unlock' }));
    expect(await screen.findByText('The lock on Nov 16 – 30, 2026 was removed, but another lock now covers some of these dates.')).toBeTruthy();
  });

  it('keeps the list and offers a retry when the reload after a lock fails', async () => {
    vi.mocked(timekeepingPeriodLocksApi.lock).mockResolvedValue({ lock: lock({ id: '30', starts_on: '2026-12-01', ends_on: '2026-12-15' }) });
    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValueOnce(locks({ locks: [lock()] })).mockRejectedValueOnce(new Error('offline'))
      .mockResolvedValue(locks({ locks: [lock(), lock({ id: '30', starts_on: '2026-12-01', ends_on: '2026-12-15' })] }));
    render(<TimeLockPanel audience="staff" cutoffApi={cutoffApi()} cutoffEnabled showLocks onLocksChanged={vi.fn()} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Lock dates' }));
    fireEvent.change(screen.getByLabelText('Lock from'), { target: { value: '2026-12-01' } });
    fireEvent.change(screen.getByLabelText('Lock through'), { target: { value: '2026-12-15' } });
    fireEvent.change(screen.getByLabelText('Lock reason'), { target: { value: 'Checked' } });
    fireEvent.click(screen.getByRole('button', { name: 'Lock these dates' }));

    expect(await screen.findByText('Locked dates couldn’t be refreshed, so this list may be out of date.')).toBeTruthy();
    expect(screen.getByText('Dec 1 – 15, 2026 is locked.')).toBeTruthy();
    expect(screen.getByText('Nov 16 – 30, 2026')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('Dec 1 – 15, 2026')).toBeTruthy();
    expect(screen.queryByText(/couldn’t be refreshed/)).toBeNull();
  });

  it('says when locked dates could not be loaded, and loads them on a retry', async () => {
    vi.mocked(timekeepingPeriodLocksApi.list).mockRejectedValueOnce(new Error('offline')).mockResolvedValueOnce(locks({ locks: [lock()] }));
    render(<TimeLockPanel audience="staff" showLocks onLocksChanged={vi.fn()} />);
    expect(await screen.findByText('Locked dates couldn’t be loaded.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('Nov 16 – 30, 2026')).toBeTruthy();
    expect(screen.queryByText('Locked dates couldn’t be loaded.')).toBeNull();
  });

  it('shows a client manager Cornerstone for the firm and names and reasons for their own team', async () => {
    vi.mocked(clientTimekeepingPeriodLocksApi.list).mockResolvedValue(locks({ locks: [
      lock({ locked_by: 'Cornerstone', lock_reason: null }),
      lock({ id: '16', starts_on: '2026-11-01', ends_on: '2026-11-15', locked_by: 'Tomas Teamlead', locked_by_kind: 'your_team',
        lock_reason: 'Our timesheets are checked', status: 'unlocked', unlocked_by: 'Cornerstone', unlocked_by_kind: 'cornerstone',
        unlock_reason: null, unlocked_at: '2026-11-20T09:00:00+10:00' }),
    ] }));
    render(<TimeLockPanel audience="client" showLocks onLocksChanged={vi.fn()} />);

    const active = await screen.findByRole('list', { name: 'Locked dates' });
    expect(within(active).getByText('Locked by Cornerstone').textContent).toBe('Locked by Cornerstone');
    expect(screen.getByText('Locked by Tomas Teamlead: Our timesheets are checked')).toBeTruthy();
    expect(screen.getByText('Unlocked by Cornerstone on Nov 20, 2026')).toBeTruthy();
    expect(screen.queryByText(/null|undefined|someone|·/)).toBeNull();
  });

  it('a client manager without permission sees what is locked but no controls', async () => {
    vi.mocked(clientTimekeepingPeriodLocksApi.list).mockResolvedValue(locks({ can_lock: false, can_unlock: false, can_correct_locked_time: false, locks: [lock()] }));
    render(<TimeLockPanel audience="client" cutoffApi={cutoffApi()} cutoffEnabled showLocks onLocksChanged={vi.fn()} />);
    expect(await screen.findByText('Nov 16 – 30, 2026')).toBeTruthy();
    expect(screen.getByText(/Only people allowed to lock time/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /lock/i })).toBeNull();
    expect(timekeepingPeriodLocksApi.list).not.toHaveBeenCalled();
  });

  it('a supervisor gets the cutoff only', async () => {
    render(<TimeLockPanel audience="supervisor" cutoffApi={cutoffApi()} cutoffEnabled showLocks={false} onLocksChanged={vi.fn()} />);
    expect(await screen.findByRole('heading', { name: 'Time cutoff' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Locked dates' })).toBeNull();
    expect(timekeepingPeriodLocksApi.list).not.toHaveBeenCalled();
  });

  it('has no visible part when the cutoff is off and locks are not shown', async () => {
    const api = cutoffApi();
    render(<TimeLockPanel audience="supervisor" cutoffApi={api} cutoffEnabled={false} showLocks={false} onLocksChanged={vi.fn()} />);
    const card = screen.getByTestId('time-lock-panel');
    await waitFor(() => expect(card.querySelector('[data-time-lock-part]')).toBeNull());
    expect(api.get).not.toHaveBeenCalled();
  });

  // Round 3 testers: an accountant couldn't tell what unlocking opens.
  it('says what changing one shift, one person and everyone’s hours takes, only while dates are locked and to someone who can unlock', async () => {
    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue(locks({ locks: [lock()] }));
    const { rerender } = render(<TimeLockPanel key="a" audience="staff" showLocks onLocksChanged={vi.fn()} />);
    const text = (await screen.findByTestId('tk-locks-what-opens')).textContent;
    expect(text).toContain('To change one shiftDon’t unlock. Fix it in Review shifts and give a reason. Everyone else’s hours stay locked.');
    expect(text).toContain('Dates can’t be unlocked for just one person.');
    expect(text).toContain('Unlock opens those dates for all staff until they’re locked again.');

    rerender(<TimeLockPanel key="b" audience="staff" showLocks canFixShifts={false} onLocksChanged={vi.fn()} />);
    expect((await screen.findByTestId('tk-locks-what-opens')).textContent).toContain('Someone with time-lock rights who reviews this client’s shifts can fix it');

    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue(locks({ locks: [lock()], can_unlock: false }));
    rerender(<TimeLockPanel key="c" audience="staff" showLocks onLocksChanged={vi.fn()} />);
    await screen.findByText(/Only people allowed to lock time/);
    expect(screen.queryByTestId('tk-locks-what-opens')).toBeNull();
  });
});
