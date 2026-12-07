// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { TimekeepingCutoffPanel } from '@/components/timekeeping/TimekeepingCutoffPanel';
import type { CutoffWorkspace, TimekeepingCutoffApi } from '@/services/timekeeping-cutoff';

const TZ = 'Pacific/Guam';

function workspace(overrides: Partial<CutoffWorkspace> = {}): CutoffWorkspace {
  return {
    enabled: true,
    can_manage: true,
    cutoff: {
      period: { id: 143, start_date: '2026-12-01', end_date: '2026-12-15', pay_date: '2026-12-20' },
      cutoff_at: '2026-12-17T17:00:00+10:00',
      policy_cutoff_at: '2026-12-17T17:00:00+10:00',
      source: 'policy',
      state: 'scheduled',
      stage: '24h',
      notice_version: 0,
      time_zone: TZ,
      pending_approval_count: 3,
      window: { earliest_at: '2026-12-17T00:45:00+10:00', latest_at: '2026-12-18T23:59:00+10:00', lock_now_available_at: '2026-12-16T00:00:00+10:00' },
      history: [],
      can_lock_now: true,
      can_change: true,
      can_reset: false,
      unavailable_reason: null,
    },
    notice: {
      notice_id: '143.0.1797490800', stage: '24h', cutoff_at: '2026-12-17T17:00:00+10:00', time_zone: TZ,
      period: { start_date: '2026-12-01', end_date: '2026-12-15' }, acknowledged: false,
    },
    ...overrides,
  };
}

function apiWith(initial: CutoffWorkspace | Error) {
  return {
    get: vi.fn(() => (initial instanceof Error ? Promise.reject(initial) : Promise.resolve(initial))),
    acknowledge: vi.fn(),
    change: vi.fn(),
  } satisfies TimekeepingCutoffApi;
}

afterEach(() => cleanup());

describe('TimekeepingCutoffPanel (#879)', () => {
  it('shows the cutoff, pending count and notice, and acknowledges in place', async () => {
    const api = apiWith(workspace());
    api.acknowledge.mockResolvedValue({ notice: { ...workspace().notice!, acknowledged: true } });
    render(<TimekeepingCutoffPanel cutoffApi={api} />);

    expect(await screen.findByText('Time cutoff')).toBeTruthy();
    expect(screen.getByText(/Dec 1–15 locks/)).toBeTruthy();
    expect(screen.getByText('Thu, Dec 17, 5:00 PM')).toBeTruthy();
    expect(screen.getByTestId('cutoff-pending').textContent).toBe('3 shifts in your review scope still need approval.');
    expect(screen.getByText('Less than a day left')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Acknowledge' }));
    await screen.findByText('Acknowledged on all your devices');
    expect(api.acknowledge).toHaveBeenCalledWith(expect.objectContaining({ notice_id: '143.0.1797490800', stage: '24h' }));
  });

  it('moves the cutoff with the cutoff time zone offset, a reason and the notice version it was based on', async () => {
    const api = apiWith(workspace());
    const moved = workspace({ notice: null });
    moved.cutoff = { ...moved.cutoff!, cutoff_at: '2026-12-18T09:00:00+10:00', source: 'override', notice_version: 1 };
    api.change.mockResolvedValue(moved);
    render(<TimekeepingCutoffPanel cutoffApi={api} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Move cutoff' }));
    const form = screen.getByRole('form', { name: 'Move cutoff' });
    fireEvent.change(within(form).getByLabelText('New cutoff (Pacific/Guam)'), { target: { value: '2026-12-18T09:00' } });
    fireEvent.change(within(form).getByLabelText('Reason'), { target: { value: 'Holiday week' } });
    fireEvent.click(within(form).getByRole('button', { name: 'Save' }));

    await screen.findByText(/Move cutoff saved/);
    expect(api.change).toHaveBeenCalledWith(expect.objectContaining({
      pay_period_id: 143, lock_action: 'change', cutoff_at: '2026-12-18T09:00:00+10:00', reason: 'Holiday week', expected_notice_version: 0,
    }));
    expect(screen.getByText('Moved by an admin')).toBeTruthy();
  });

  it('hides controls from managers and shows nothing while the switch is off', async () => {
    const managerView = workspace({ can_manage: false });
    managerView.cutoff = { ...managerView.cutoff!, window: undefined, history: undefined, can_change: undefined };
    render(<TimekeepingCutoffPanel cutoffApi={apiWith(managerView)} />);
    await screen.findByText('Time cutoff');
    expect(screen.queryByRole('button', { name: 'Move cutoff' })).toBeNull();
    cleanup();

    const off = apiWith(new ApiError('Cutoff notices are switched off for this company.', 404));
    const { container } = render(<TimekeepingCutoffPanel cutoffApi={off} />);
    await waitFor(() => expect(off.get).toHaveBeenCalled());
    expect(container.textContent).toBe('');
  });
});
