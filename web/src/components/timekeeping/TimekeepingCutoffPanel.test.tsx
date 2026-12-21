// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { TimekeepingCutoffPanel } from '@/components/timekeeping/TimekeepingCutoffPanel';
import { zonedLocalToIso, toZonedLocalInput, type CutoffWorkspace, type TimekeepingCutoffApi } from '@/services/timekeeping-cutoff';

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
      pending_approval_scope: 'review_groups',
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
    expect(screen.getByText(/Dec 1–15 cutoff is/)).toBeTruthy();
    expect(screen.getByText('Thu, Dec 17, 5:00 PM')).toBeTruthy();
    expect(screen.getByText(/Dec 1–15 cutoff is/).textContent).toBe('Dec 1–15 cutoff is Thu, Dec 17, 5:00 PM Guam time (ChST)');
    expect(screen.getByTestId('cutoff-pending').textContent).toBe('3 shifts in your review scope still need approval.');
    expect(screen.getByText('Cutoff is coming up — less than a day left')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Acknowledge' }));
    await screen.findByText('Acknowledged on all your devices');
    expect(api.acknowledge).toHaveBeenCalledWith(expect.objectContaining({ notice_id: '143.0.1797490800', stage: '24h' }));
  });

  it('keeps a newer notice that a refresh brought while an acknowledgment was on its way', async () => {
    const api = apiWith(workspace());
    let answer: (value: { notice: NonNullable<CutoffWorkspace['notice']> }) => void = () => {};
    api.acknowledge.mockReturnValue(new Promise((resolve) => { answer = resolve; }));
    const view = render(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={0} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Acknowledge' }));

    const newer = workspace({ notice: { ...workspace().notice!, notice_id: '143.1.1797508800', stage: '4h' } });
    api.get.mockResolvedValue(newer);
    view.rerender(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={1} />);
    await waitFor(() => expect(api.get).toHaveBeenCalledTimes(2));
    await act(async () => { answer({ notice: { ...workspace().notice!, acknowledged: true } }); });

    expect(screen.queryByText('Acknowledged on all your devices')).toBeNull();
    expect(screen.getByRole('button', { name: 'Acknowledge' })).toBeTruthy();
  });

  it('moves the cutoff with the cutoff time zone offset, a reason and the notice version it was based on', async () => {
    const api = apiWith(workspace());
    const moved = workspace({ notice: null });
    moved.cutoff = { ...moved.cutoff!, cutoff_at: '2026-12-18T09:00:00+10:00', source: 'override', notice_version: 1 };
    api.change.mockResolvedValue(moved);
    render(<TimekeepingCutoffPanel cutoffApi={api} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Move cutoff' }));
    const form = screen.getByRole('form', { name: 'Move cutoff' });
    fireEvent.change(within(form).getByLabelText('New cutoff · Guam time (ChST)'), { target: { value: '2026-12-18T09:00' } });
    fireEvent.change(within(form).getByLabelText('Reason'), { target: { value: 'Holiday week' } });
    fireEvent.click(within(form).getByRole('button', { name: 'Save' }));

    await screen.findByText(/Move cutoff saved/);
    expect(api.change).toHaveBeenCalledWith(expect.objectContaining({
      pay_period_id: 143, lock_action: 'change', cutoff_at: '2026-12-18T09:00:00+10:00', reason: 'Holiday week', expected_notice_version: 0,
    }), expect.any(Function));
    expect(screen.getByText('Moved')).toBeTruthy();
  });

  it('hides controls from managers, skips fetching while the switch is off, and shows a real 404 error when on', async () => {
    const managerView = workspace({ can_manage: false });
    managerView.cutoff = { ...managerView.cutoff!, window: undefined, history: undefined, can_change: undefined };
    render(<TimekeepingCutoffPanel cutoffApi={apiWith(managerView)} />);
    await screen.findByText('Time cutoff');
    expect(screen.queryByRole('button', { name: 'Move cutoff' })).toBeNull();
    cleanup();

    const off = apiWith(new ApiError('Cutoff notices are switched off for this company.', 404));
    const { container, rerender } = render(<TimekeepingCutoffPanel cutoffApi={off} enabled={false} refreshToken={0} />);
    rerender(<TimekeepingCutoffPanel cutoffApi={off} enabled={false} refreshToken={1} />);
    expect(off.get).not.toHaveBeenCalled();
    expect(container.textContent).toBe('');
    cleanup();

    const real404 = apiWith(new ApiError('Cutoff notices are switched off for this company.', 404));
    render(<TimekeepingCutoffPanel cutoffApi={real404} enabled />);
    expect(await screen.findByText('Cutoff notices are switched off for this company.')).toBeTruthy();
    expect(real404.get).toHaveBeenCalledTimes(1);
    cleanup();

    const legacy404 = apiWith(new ApiError('Cutoff notices are switched off for this company.', 404));
    const legacyView = render(<TimekeepingCutoffPanel cutoffApi={legacy404} />);
    await waitFor(() => expect(legacy404.get).toHaveBeenCalledTimes(1));
    expect(legacyView.container.textContent).toBe('');
  });

  it('counts the whole company for operators and the review scope for everyone else', async () => {
    const company = workspace();
    company.cutoff = { ...company.cutoff!, pending_approval_scope: 'company', pending_approval_count: 1 };
    render(<TimekeepingCutoffPanel cutoffApi={apiWith(company)} />);
    expect((await screen.findByTestId('cutoff-pending')).textContent).toBe('1 shift in this company still needs approval.');
    cleanup();

    const none = workspace();
    none.cutoff = { ...none.cutoff!, pending_approval_scope: 'company', pending_approval_count: 0 };
    render(<TimekeepingCutoffPanel cutoffApi={apiWith(none)} />);
    expect((await screen.findByTestId('cutoff-pending')).textContent).toBe('No shifts in this company are waiting for approval.');
  });

  async function openMove(api: ReturnType<typeof apiWith>) {
    render(<TimekeepingCutoffPanel cutoffApi={api} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Move cutoff' }));
    const form = screen.getByRole('form', { name: 'Move cutoff' });
    fireEvent.change(within(form).getByLabelText('New cutoff · Guam time (ChST)'), { target: { value: '2026-12-18T09:00' } });
    fireEvent.change(within(form).getByLabelText('Reason'), { target: { value: 'Holiday week' } });
    return form;
  }

  it('resends the same request id when a failed save is retried, and a new one once the draft is edited', async () => {
    const api = apiWith(workspace());
    api.change.mockRejectedValueOnce(new ApiError('Network down', 0)).mockRejectedValueOnce(new ApiError('Network down', 0)).mockResolvedValue(workspace());
    const form = await openMove(api);

    fireEvent.click(within(form).getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(api.change).toHaveBeenCalledTimes(1));
    await screen.findByText('Network down');
    fireEvent.click(within(form).getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(api.change).toHaveBeenCalledTimes(2));
    await screen.findByText('Network down');
    const [first, second] = api.change.mock.calls.map(([payload]) => payload.request_id);
    expect(second).toBe(first);

    fireEvent.change(within(form).getByLabelText('Reason'), { target: { value: 'Holiday week, moved again' } });
    fireEvent.click(within(form).getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(api.change).toHaveBeenCalledTimes(3));
    expect(api.change.mock.calls[2][0].request_id).not.toBe(first);
  });

  it('shows save results in space held below the buttons, so a tap never moves them', async () => {
    const api = apiWith(workspace());
    api.change.mockRejectedValue(new ApiError('Someone else changed this cutoff.', 500));
    const form = await openMove(api);
    const buttons = screen.getByRole('button', { name: 'End cutoff now' }).parentElement!;
    const status = screen.getByTestId('cutoff-status');
    expect(status.className).toContain('min-h-');
    expect(buttons.compareDocumentPosition(status) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

    fireEvent.click(within(form).getByRole('button', { name: 'Save' }));
    await within(status).findByText('Someone else changed this cutoff.');
    expect(screen.getByTestId('cutoff-status')).toBe(status);
  });

  it('sends the zone offset in force on the chosen date, not the offset of the current cutoff', async () => {
    const api = apiWith(workspace());
    // Winter cutoff in New York (-05:00), moved to a summer date (-04:00).
    const base = workspace();
    base.cutoff = {
      ...base.cutoff!, time_zone: 'America/New_York', cutoff_at: '2027-03-09T17:00:00-05:00',
      window: { earliest_at: '2027-03-08T00:00:00-05:00', latest_at: '2027-03-20T23:59:00-04:00', lock_now_available_at: '2027-03-08T00:00:00-05:00' },
    };
    api.get.mockResolvedValue(base);
    api.change.mockResolvedValue(base);
    render(<TimekeepingCutoffPanel cutoffApi={api} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Move cutoff' }));
    // The current cutoff names the zone as it is on that date; the picker, which can cross the change, names it generically.
    expect(screen.getByText('Eastern Standard Time')).toBeTruthy();
    const form = screen.getByRole('form', { name: 'Move cutoff' });
    fireEvent.change(within(form).getByLabelText('New cutoff · Eastern Time'), { target: { value: '2027-03-15T09:00' } });
    fireEvent.change(within(form).getByLabelText('Reason'), { target: { value: 'After the clocks change' } });
    fireEvent.click(within(form).getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(api.change).toHaveBeenCalled());
    expect(api.change.mock.calls[0][0].cutoff_at).toBe('2027-03-15T09:00:00-04:00');
  });

  it('lists history rows by event id, so repeated actions in the same minute all show', async () => {
    const base = workspace();
    const item = { action: 'change' as const, cutoff_at: '2026-12-18T09:00:00+10:00', previous_cutoff_at: '2026-12-17T17:00:00+10:00', reason: 'Holiday', actor_name: 'Ana', created_at: '2026-12-16T10:00:00+10:00' };
    base.cutoff = { ...base.cutoff!, history: [ { ...item, id: 2 }, { ...item, id: 1 } ] };
    render(<TimekeepingCutoffPanel cutoffApi={apiWith(base)} />);
    expect((await screen.findAllByText(/Move cutoff: Fri, Dec 18, 9:00 AM by Ana/)).length).toBe(2);
  });

  it('shows a client manager what changed and when, with no one named', async () => {
    const base = workspace();
    const item = { action: 'change' as const, cutoff_at: '2026-12-18T09:00:00+10:00', previous_cutoff_at: '2026-12-17T17:00:00+10:00', created_at: '2026-12-16T10:00:00+10:00' };
    base.cutoff = { ...base.cutoff!, history: [item, item] };
    render(<TimekeepingCutoffPanel cutoffApi={apiWith(base)} />);
    expect((await screen.findAllByText('Move cutoff: Fri, Dec 18, 9:00 AM, changed Wed, Dec 16, 10:00 AM.')).length).toBe(2);
    expect(screen.queryByText(/someone|an admin|undefined/)).toBeNull();
  });

  it('shows a client manager Cornerstone for the firm\'s changes and who and why for their own team\'s', async () => {
    const base = workspace();
    const at = { cutoff_at: '2026-12-18T09:00:00+10:00', previous_cutoff_at: '2026-12-17T17:00:00+10:00', created_at: '2026-12-16T10:00:00+10:00' };
    base.cutoff = { ...base.cutoff!, history: [
      { action: 'change', actor_kind: 'cornerstone', ...at },
      { action: 'change', actor_kind: 'your_team', actor_name: 'Tomas Teamlead', reason: 'Our team asked for more time', ...at },
    ] };
    render(<TimekeepingCutoffPanel cutoffApi={apiWith(base)} />);
    expect(await screen.findByText('Move cutoff: Fri, Dec 18, 9:00 AM, changed Wed, Dec 16, 10:00 AM by Cornerstone.')).toBeTruthy();
    expect(screen.getByText('Move cutoff: Fri, Dec 18, 9:00 AM by Tomas Teamlead. Our team asked for more time')).toBeTruthy();
  });

  it('refreshes after a 409 acknowledgment and never updates after unmount', async () => {
    let resolveFirst: (value: CutoffWorkspace) => void = () => undefined;
    const api = apiWith(workspace());
    const newer = workspace();
    newer.cutoff = { ...newer.cutoff!, pending_approval_count: 7 };
    api.get.mockReturnValueOnce(new Promise<CutoffWorkspace>((resolve) => { resolveFirst = resolve; })).mockResolvedValue(newer);
    api.acknowledge.mockRejectedValue(new ApiError('Notice changed', 409));
    const { unmount } = render(<TimekeepingCutoffPanel cutoffApi={api} />);
    resolveFirst(workspace());
    expect(await screen.findByTestId('cutoff-pending')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Acknowledge' }));
    await waitFor(() => expect(screen.getByTestId('cutoff-pending').textContent).toContain('7 shifts'));

    const late = workspace();
    let resolveLate: (value: CutoffWorkspace) => void = () => undefined;
    api.get.mockReturnValueOnce(new Promise<CutoffWorkspace>((resolve) => { resolveLate = resolve; }));
    const error = vi.spyOn(console, 'error').mockImplementation(() => undefined);
    unmount();
    resolveLate(late);
    await Promise.resolve();
    expect(error).not.toHaveBeenCalled();
  });

  it('distinguishes soft cutoff passed from a hard period lock', async () => {
    const passed = workspace();
    passed.cutoff = { ...passed.cutoff!, state: 'locked', stage: 'locked', can_lock_now: false, can_change: false, can_reset: false };
    passed.notice = { ...passed.notice!, stage: 'locked' };
    render(<TimekeepingCutoffPanel cutoffApi={apiWith(passed)} />);

    expect(await screen.findByText('Cutoff passed')).toBeTruthy();
    expect(screen.getByText(/Dec 1–15 cutoff passed/)).toBeTruthy();
    expect(screen.getByText('Cutoff passed — payroll review in progress')).toBeTruthy();
    expect(screen.getByTestId('cutoff-review-note').textContent).toBe(
      'Supervisors can still review, edit, and approve shifts until payroll locks this period.'
    );
    expect(screen.queryByText('Time for this period is locked')).toBeNull();
    expect(screen.queryByText('Locked')).toBeNull();
  });

  function withCount(pending_approval_count: number): CutoffWorkspace {
    const next = workspace();
    return { ...next, cutoff: { ...next.cutoff!, pending_approval_count } };
  }
  const pendingText = () => screen.getByTestId('cutoff-pending').textContent;

  it('recounts in place when the refresh token changes, and only then', async () => {
    const api = apiWith(withCount(3));
    const { rerender } = render(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={4} />);
    await screen.findByText('Time cutoff');
    expect(api.get).toHaveBeenCalledTimes(1);

    api.get.mockResolvedValue(withCount(2));
    rerender(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={4} />);
    expect(api.get).toHaveBeenCalledTimes(1);
    rerender(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={5} />);
    expect(pendingText()).toContain('3 shifts');
    await waitFor(() => expect(pendingText()).toContain('2 shifts'));
    expect(api.get).toHaveBeenCalledTimes(2);
  });

  it('keeps the card and shows no error when a background refresh fails', async () => {
    const api = apiWith(withCount(3));
    const { rerender } = render(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={0} />);
    await screen.findByText('Time cutoff');
    api.get.mockRejectedValue(new Error('Network down'));
    rerender(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={1} />);
    await waitFor(() => expect(api.get).toHaveBeenCalledTimes(2));
    await act(async () => {});
    expect(pendingText()).toContain('3 shifts');
    expect(screen.queryByText('Network down')).toBeNull();
  });

  it('clears the stale card and shows an error when a silent refresh returns 404', async () => {
    const api = apiWith(withCount(3));
    const { rerender } = render(<TimekeepingCutoffPanel cutoffApi={api} enabled refreshToken={0} />);
    await screen.findByText('Time cutoff');
    api.get.mockRejectedValueOnce(new ApiError('Cutoff notices are switched off for this company.', 404));
    rerender(<TimekeepingCutoffPanel cutoffApi={api} enabled refreshToken={1} />);
    expect(await screen.findByText('Cutoff notices are switched off for this company.')).toBeTruthy();
    expect(screen.queryByText('Time cutoff')).toBeNull();
  });

  it('does not reload after disabling the panel even when in-flight acknowledge or change hits 409', async () => {
    let rejectAck!: (error: Error) => void;
    const api = apiWith(workspace());
    api.acknowledge.mockReturnValueOnce(new Promise((_, reject) => { rejectAck = reject; }));
    const { rerender } = render(<TimekeepingCutoffPanel cutoffApi={api} enabled />);
    await screen.findByText('Time cutoff');
    expect(api.get).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: 'Acknowledge' }));
    rerender(<TimekeepingCutoffPanel cutoffApi={api} enabled={false} />);
    await act(async () => { rejectAck(new ApiError('Notice changed', 409)); });
    expect(api.get).toHaveBeenCalledTimes(1);
    cleanup();

    let rejectChange!: (error: Error) => void;
    const api2 = apiWith(workspace());
    api2.change.mockReturnValueOnce(new Promise((_, reject) => { rejectChange = reject; }));
    const view = render(<TimekeepingCutoffPanel cutoffApi={api2} enabled />);
    fireEvent.click(await screen.findByRole('button', { name: 'Move cutoff' }));
    const form = screen.getByRole('form', { name: 'Move cutoff' });
    fireEvent.change(within(form).getByLabelText('New cutoff · Guam time (ChST)'), { target: { value: '2026-12-18T09:00' } });
    fireEvent.change(within(form).getByLabelText('Reason'), { target: { value: 'Holiday week' } });
    fireEvent.click(within(form).getByRole('button', { name: 'Save' }));
    view.rerender(<TimekeepingCutoffPanel cutoffApi={api2} enabled={false} />);
    await act(async () => { rejectChange(new ApiError('Cutoff changed', 409)); });
    expect(api2.get).toHaveBeenCalledTimes(1);
  });

  it('waits for an open cutoff form to close before it refreshes', async () => {
    const api = apiWith(withCount(3));
    const { rerender } = render(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={0} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Move cutoff' }));
    api.get.mockResolvedValue(withCount(2));
    rerender(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={1} />);
    expect(api.get).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(pendingText()).toContain('2 shifts'));
  });

  it('does not let a refresh that started first undo an acknowledgment', async () => {
    const api = apiWith(withCount(3));
    const { rerender } = render(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={0} />);
    await screen.findByText('Time cutoff');
    let finishOld: (value: CutoffWorkspace) => void = () => {};
    const acknowledged = { ...workspace().notice!, acknowledged: true };
    api.get.mockImplementationOnce(() => new Promise((resolve) => { finishOld = resolve; }));
    api.get.mockResolvedValue({ ...withCount(2), notice: acknowledged });
    api.acknowledge.mockResolvedValue({ notice: acknowledged });
    rerender(<TimekeepingCutoffPanel cutoffApi={api} refreshToken={1} />);
    fireEvent.click(screen.getByRole('button', { name: 'Acknowledge' }));
    await screen.findByText('Acknowledged on all your devices');
    await waitFor(() => expect(pendingText()).toContain('2 shifts'));
    await act(async () => finishOld(withCount(3)));
    expect(screen.getByText('Acknowledged on all your devices')).toBeTruthy();
    expect(pendingText()).toContain('2 shifts');
  });
});

describe('cutoff time zone helpers (#879)', () => {
  it('reads a wall time in the zone with the offset in force on that date', () => {
    expect(zonedLocalToIso('2026-12-18T09:00', 'Pacific/Guam')).toBe('2026-12-18T09:00:00+10:00');
    expect(zonedLocalToIso('2027-01-15T09:00', 'America/New_York')).toBe('2027-01-15T09:00:00-05:00');
    expect(zonedLocalToIso('2027-07-15T09:00', 'America/New_York')).toBe('2027-07-15T09:00:00-04:00');
    expect(zonedLocalToIso('2026-12-18T09:00', 'UTC')).toBe('2026-12-18T09:00:00+00:00');
    expect(zonedLocalToIso('2026-12-18T09:00', 'Asia/Kolkata')).toBe('2026-12-18T09:00:00+05:30');
  });

  it('refuses a wall time that does not exist in the zone and picks the first of an ambiguous one', () => {
    expect(zonedLocalToIso('2027-03-14T02:30', 'America/New_York')).toBeNull();
    expect(zonedLocalToIso('2027-11-07T01:30', 'America/New_York')).toBe('2027-11-07T01:30:00-04:00');
    expect(zonedLocalToIso('not a time', 'UTC')).toBeNull();
  });

  it('shows the instant as the zone clock reads it, whatever offset the string carries', () => {
    expect(toZonedLocalInput('2026-12-18T09:00:00+10:00', 'Pacific/Guam')).toBe('2026-12-18T09:00');
    expect(toZonedLocalInput('2026-12-17T23:00:00Z', 'Pacific/Guam')).toBe('2026-12-18T09:00');
    expect(toZonedLocalInput('2026-12-18T09:00:00Z', 'UTC')).toBe('2026-12-18T09:00');
  });
});
