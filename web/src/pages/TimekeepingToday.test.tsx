// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import TimekeepingToday from './TimekeepingToday';
import { notifyTimekeepingLiveChange } from '@/lib/timekeeping-live-refresh';
import { ApiError } from '@/services/api';
import { formatStaleReason, type TimekeepingTodayApi, type TimekeepingTodayPayload } from '@/services/timekeeping-today';

function makePayload(overrides: Partial<TimekeepingTodayPayload> = {}): TimekeepingTodayPayload {
  const scope = overrides.scope ?? 'staff';
  const prefix = scope === 'supervisor' ? '/supervisor' : '/companies/14';
  const defaultItems: TimekeepingTodayPayload['attention_items'] = [
    {
      category: 'cutoff_problems',
      title: 'Cutoff problems',
      count: 2,
      severity: 'critical',
      summary: 'Cutoff approaching (within 4 hours) · 2 shifts pending approval · notice unacknowledged',
      review_path: scope === 'supervisor' ? '/supervisor?status=pending' : '/companies/14/timekeeping-review?status=pending',
      review_label: 'Review cutoff',
      details: { stage: '4h', pending_approval_count: 2, unacknowledged_notice: true },
    },
    {
      category: 'open_clocks',
      title: 'Open clocks',
      count: 2,
      severity: 'critical',
      summary: '2 open clocks (1 stale or nearing auto-clock-out)',
      review_path: scope === 'supervisor' ? '/supervisor?flag=stuck' : '/companies/14/timekeeping-review?flag=stuck',
      review_label: 'Review stuck clocks',
      details: { open_count: 2, stale_count: 1, overdue_count: 1 },
    },
    {
      category: 'pending_time_and_overtime',
      title: 'Pending time and overtime',
      count: 3,
      severity: 'critical',
      summary: '3 shifts awaiting approval · 1 overtime item pending',
      review_path: scope === 'supervisor' ? '/supervisor?status=pending' : '/companies/14/timekeeping-review?status=pending',
      review_label: 'Review shifts',
      details: { pending_approval_count: 3, overtime_pending_count: 1 },
    },
    {
      category: 'missing_work_categories',
      title: 'Missing work categories',
      count: 1,
      severity: 'warning',
      summary: '1 shift missing a work category',
      review_path: scope === 'supervisor' ? '/supervisor?status=pending' : '/companies/14/timekeeping-work-details',
      review_label: scope === 'supervisor' ? 'Review shifts' : 'Review work details',
      details: { shift_category_missing_count: 1 },
    },
    {
      category: 'locked_pins',
      title: 'Locked PINs',
      count: 1,
      severity: 'critical',
      summary: '1 worker with a locked kiosk PIN',
      review_path: scope === 'supervisor' ? '/supervisor/kiosk-pins' : '/companies/14/timekeeping-kiosks',
      review_label: 'Unlock PINs',
      details: { locked_worker_count: 1, paused_kiosk_count: 0 },
    },
    {
      category: 'leave',
      title: 'Leave requests',
      count: 2,
      severity: 'warning',
      summary: '2 leave requests waiting (1 starting within 7 days)',
      review_path: `${prefix}${scope === 'supervisor' ? '/leave' : '/timekeeping-leave'}`,
      review_label: 'Review leave',
      details: { pending_count: 2, upcoming_soon_count: 1 },
    },
    {
      category: 'statement_requests',
      title: 'Pay stub requests',
      count: 1,
      severity: 'warning',
      summary: '1 pay stub request from the kiosk waiting to be sent',
      review_path: `${prefix}${scope === 'supervisor' ? '/pay-stubs' : '/timekeeping-pay-stubs'}`,
      review_label: 'Review requests',
      details: { open_request_count: 1 },
    },
  ];

  return {
    company_id: 14,
    scope,
    timezone: 'Pacific/Guam',
    as_of: '2026-12-17T10:00:00+10:00',
    work_date: '2026-12-17',
    review_groups_assigned: true,
    attention_count: 12,
    attention_items: defaultItems,
    categories: defaultItems,
    whos_working: {
      company_id: 14,
      timezone: 'Pacific/Guam',
      as_of: '2026-12-17T10:00:00+10:00',
      work_date: '2026-12-17',
      review_groups_assigned: true,
      working: [
        {
          employee_id: 101,
          full_name: 'Ana Cruz',
          shift_id: '501',
          status: 'working',
          clocked_in_at: '2026-12-17T08:00:00+10:00',
          elapsed_seconds: 7200,
          worked_seconds_so_far: 7200,
          on_break_since: null,
          break_elapsed_seconds: null,
          break_type: null,
          work_category_id: '10',
          work_category_name: 'Line Cook',
          site_name: 'Harbor Kitchen',
          stale: false,
          stale_reason: null,
          attendance: null,
        },
        {
          employee_id: 102,
          full_name: 'Ben Santos',
          shift_id: '502',
          status: 'on_break',
          clocked_in_at: '2026-12-16T21:00:00+10:00',
          elapsed_seconds: 46800,
          worked_seconds_so_far: 45900,
          on_break_since: '2026-12-17T09:45:00+10:00',
          break_elapsed_seconds: 900,
          break_type: 'unpaid_meal',
          work_category_id: '11',
          work_category_name: 'Prep',
          site_name: 'Harbor Kitchen',
          stale: true,
          stale_reason: 'overdue_auto_close',
          attendance: null,
        },
      ],
      scheduled_not_clocked_in: [],
      summary: {
        total_clocked_in: 2,
        working_count: 1,
        on_break_count: 1,
        stale_count: 1,
        starting_count: 0,
        late_count: 0,
        missed_count: 0,
        upcoming_count: 0,
      },
    },
    ...overrides,
  };
}

function setVisibility(state: 'visible' | 'hidden') {
  Object.defineProperty(document, 'visibilityState', {
    configurable: true,
    value: state,
  });
}

describe('TimekeepingToday', () => {
  beforeEach(() => {
    setVisibility('visible');
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it.each([
    ['overdue_auto_close', 'May have forgotten to clock out'],
    ['approaching_auto_close', 'Automatic clock-out due soon'],
    ['schedule', 'Still clocked in past scheduled end'],
    ['long_unscheduled', 'Long shift with no set schedule'],
    ['elapsed', 'Clocked in for a long time'],
    [null, 'Check clock-out time'],
  ])('explains the %s clock-out warning in plain words', (reason, label) => {
    expect(formatStaleReason(reason)).toBe(label);
  });

  it('renders all 7 attention categories with authorized staff links and live Who’s Working details', async () => {
    const apiMock: TimekeepingTodayApi = {
      getToday: vi.fn().mockResolvedValue(makePayload({ scope: 'staff' })),
      getWhosWorking: vi.fn(),
    };

    render(
      <MemoryRouter>
        <TimekeepingToday audience="staff" todayApi={apiMock} />
      </MemoryRouter>,
    );

    const list = await screen.findByRole('list', { name: 'Today attention items' });
    expect(within(list).getByText('Cutoff problems')).toBeTruthy();
    expect(within(list).getByText('Open clocks')).toBeTruthy();
    expect(within(list).getByText('Pending time and overtime')).toBeTruthy();
    expect(within(list).getByText('Missing work categories')).toBeTruthy();
    expect(within(list).getByText('Locked PINs')).toBeTruthy();
    expect(within(list).getByText('Leave requests')).toBeTruthy();
    expect(within(list).getByText('Pay stub requests')).toBeTruthy();

    expect(within(list).getByRole('link', { name: /Review work details/ }).getAttribute('href')).toBe('/companies/14/timekeeping-work-details');
    expect(within(list).getByRole('link', { name: /Unlock PINs/ }).getAttribute('href')).toBe('/companies/14/timekeeping-kiosks');
    expect(within(list).getByRole('link', { name: /Review leave/ }).getAttribute('href')).toBe('/companies/14/timekeeping-leave');
    expect(within(list).getByRole('link', { name: /Review requests/ }).getAttribute('href')).toBe('/companies/14/timekeeping-pay-stubs');

    // Who's Working board shows status, site/category, elapsed time, break elapsed time, and stale highlight
    const workingList = screen.getByRole('list', { name: 'Working now' });
    expect(within(workingList).getByText('Ana Cruz')).toBeTruthy();
    expect(within(workingList).getByText('2h')).toBeTruthy();
    expect(within(workingList).getByText(/Harbor Kitchen · Line Cook/)).toBeTruthy();
    expect(within(workingList).queryByText('Ben Santos')).toBeNull();
    const breakList = screen.getByRole('list', { name: 'On break' });
    expect(within(breakList).getByText('Ben Santos')).toBeTruthy();
    expect(within(breakList).getByText(/May have forgotten to clock out\./)).toBeTruthy();
    expect(within(breakList).getByText('15m')).toBeTruthy();
    // The worker's Phone and Kiosk say Lunch, so Today does too (WG-Fix-2).
    expect(within(breakList).getByText(/^Lunch since /)).toBeTruthy();
    expect(within(breakList).queryByText(/Meal break/)).toBeNull();
  });

  it.each([
    ['a firm owner', true, "To approve hours here, ask another owner or admin at your firm to add you."],
    ['other staff', false, "To see who's working and approve hours here, ask a firm owner or admin to add you as a reviewer."],
  ])('tells %s in no review group what they can see and who can add them', async (_who, wholeTeam, says) => {
    const payload = makePayload({ scope: 'staff', review_groups_assigned: false });
    payload.whos_working = { ...payload.whos_working, review_groups_assigned: false, whole_team: wholeTeam,
      working: wholeTeam ? payload.whos_working.working.map((row) => ({ ...row, view_only: true })) : [] };
    render(<MemoryRouter><TimekeepingToday audience="staff" todayApi={{ getToday: vi.fn().mockResolvedValue(payload), getWhosWorking: vi.fn() }} /></MemoryRouter>);
    expect(await screen.findByText((text) => text.trim() === says)).toBeTruthy();
    expect(Boolean(screen.queryByRole('link', { name: 'See where reviewers are added' }))).toBe(wholeTeam);
    expect(Boolean(screen.queryByText('Ana Cruz'))).toBe(wholeTeam);
    expect(screen.queryByRole('button', { name: /clock out/i })).toBeNull();
  });

  it("names a break the company configured by its own name on Who's working (WG-Fix-2)", async () => {
    const payload = makePayload({ scope: 'supervisor' });
    payload.whos_working.working[1] = { ...payload.whos_working.working[1], break_type_label: 'Dinner' };
    const apiMock: TimekeepingTodayApi = { getToday: vi.fn().mockResolvedValue(payload), getWhosWorking: vi.fn() };
    render(
      <MemoryRouter>
        <TimekeepingToday audience="supervisor" todayApi={apiMock} />
      </MemoryRouter>,
    );
    const breakList = await screen.findByRole('list', { name: 'On break' });
    expect(within(breakList).getByText(/^Dinner since /)).toBeTruthy();
  });

  it('puts who’s working first, then needs your attention, then what else was checked', async () => {
    const payload = makePayload({ scope: 'supervisor' });
    // People simply being clocked in is the board's news: it stays out of "Needs your attention".
    const openClocks = { ...payload.categories[1], severity: 'info' as const, summary: '2 workers currently clocked in' };
    payload.attention_items = [...payload.attention_items.filter((item) => item.category !== 'open_clocks'), openClocks];
    payload.categories = payload.attention_items;
    render(
      <MemoryRouter>
        <TimekeepingToday audience="supervisor" todayApi={{ getToday: vi.fn().mockResolvedValue(payload), getWhosWorking: vi.fn() }} />
      </MemoryRouter>,
    );
    const board = await screen.findByTestId('whos-working-board');
    const attention = screen.getByTestId('today-attention');
    const areas = screen.getByRole('region', { name: 'Also checked' });
    expect(board.compareDocumentPosition(attention) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(attention.compareDocumentPosition(areas) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(within(attention).queryByText('Open clocks')).toBeNull();
    expect(within(attention).getByText('6 areas')).toBeTruthy();
    expect(within(areas).getByText('Open clocks')).toBeTruthy();
    // Nothing listed above is listed again.
    expect(within(areas).queryByText('Cutoff problems')).toBeNull();
  });

  it('counts late and missing people apart from later shifts, and shows a long group five at a time', async () => {
    const payload = makePayload();
    const [ana] = payload.whos_working.working;
    payload.whos_working.working = Array.from({ length: 9 }, (_, index) => ({ ...ana, employee_id: index, shift_id: `w${index}`, full_name: `Worker ${index + 1}` }));
    const scheduled = (id: string, full_name: string, state: 'late' | 'upcoming') => ({
      employee_id: 900, full_name, state,
      scheduled_shift: { id, work_date: '2026-12-17', starts_at: '2026-12-17T09:00:00+10:00', ends_at: '2026-12-17T17:00:00+10:00', duration_seconds: 28800 },
    });
    payload.whos_working.scheduled_not_clocked_in = [scheduled('1', 'Lena Late', 'late'), scheduled('2', 'Uri Upcoming', 'upcoming')];
    render(
      <MemoryRouter>
        <TimekeepingToday todayApi={{ getToday: vi.fn().mockResolvedValue(payload), getWhosWorking: vi.fn() }} />
      </MemoryRouter>,
    );
    const working = await screen.findByRole('list', { name: 'Working now' });
    expect(within(working).getAllByRole('listitem')).toHaveLength(5);
    fireEvent.click(screen.getByRole('button', { name: 'Show all 9: Working now' }));
    expect(within(working).getAllByRole('listitem')).toHaveLength(9);

    const notIn = screen.getByRole('list', { name: 'Late or not in' });
    expect(within(notIn).getByText('Lena Late')).toBeTruthy();
    expect(within(notIn).queryByText('Uri Upcoming')).toBeNull();
    expect(screen.getByText(/Uri Upcoming/)).toBeTruthy();
  });

  it('never renders admin-only /companies/ links in supervisor view', async () => {
    const apiMock: TimekeepingTodayApi = {
      getToday: vi.fn().mockResolvedValue(makePayload({ scope: 'supervisor' })),
      getWhosWorking: vi.fn(),
    };

    render(
      <MemoryRouter>
        <TimekeepingToday audience="supervisor" todayApi={apiMock} />
      </MemoryRouter>,
    );

    await screen.findByRole('list', { name: 'Today attention items' });
    const links = screen.getAllByRole('link');
    expect(links.length).toBeGreaterThan(0);
    for (const link of links) {
      const href = link.getAttribute('href') ?? '';
      expect(href.startsWith('/supervisor')).toBe(true);
      expect(href).not.toContain('/companies/');
    }
  });

  it('updates Who’s Working immediately after a live punch/break event and manual refresh', async () => {
    const first = makePayload({ scope: 'supervisor' });
    const afterBreakWhosWorking = {
      ...first.whos_working,
      as_of: '2026-12-17T10:12:00+10:00',
      working: [
        {
          ...first.whos_working.working[0],
          status: 'on_break' as const,
          on_break_since: '2026-12-17T10:05:00+10:00',
          break_elapsed_seconds: 420,
          break_type: 'paid_rest',
        },
      ],
      summary: {
        ...first.whos_working.summary,
        total_clocked_in: 1,
        working_count: 0,
        on_break_count: 1,
        stale_count: 0,
      },
    };
    const afterFullRefresh = makePayload({
      scope: 'supervisor',
      as_of: '2026-12-17T10:13:00+10:00',
      whos_working: afterBreakWhosWorking,
    });

    const getToday = vi.fn().mockResolvedValueOnce(first).mockResolvedValue(afterFullRefresh);
    const getWhosWorking = vi.fn().mockResolvedValue(afterBreakWhosWorking);
    const apiMock: TimekeepingTodayApi = { getToday, getWhosWorking };
    render(
      <MemoryRouter>
        <TimekeepingToday audience="supervisor" todayApi={apiMock} />
      </MemoryRouter>,
    );

    const workingList = await screen.findByRole('list', { name: 'Working now' });
    expect(within(workingList).getByText('Ana Cruz')).toBeTruthy();

    // Live punch/break event polls ONLY the cheap whos_working endpoint (not full getToday)
    act(() => {
      notifyTimekeepingLiveChange('break_start');
    });

    await waitFor(() => expect(getWhosWorking).toHaveBeenCalledTimes(1));
    expect(getToday).toHaveBeenCalledTimes(1);
    expect(await within(await screen.findByRole('list', { name: 'On break' })).findByText('7m')).toBeTruthy();
    expect(within(screen.getByRole('list', { name: 'On break' })).getByText(/^Short break since /)).toBeTruthy();
    expect(screen.queryByText('Ben Santos')).toBeNull();

    // The one Refresh button reloads the whole page
    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(getToday).toHaveBeenCalledTimes(2));
  });

  it('polls cheap whos_working while visible, pauses while hidden, refreshes full attention on throttled visibility return, and cleans up on unmount', async () => {
    vi.useFakeTimers();
    const initial = makePayload({ scope: 'staff' });
    const getToday = vi.fn().mockResolvedValue(initial);
    const getWhosWorking = vi.fn().mockResolvedValue(initial.whos_working);
    const apiMock: TimekeepingTodayApi = { getToday, getWhosWorking };

    const view = render(
      <MemoryRouter>
        <TimekeepingToday
          audience="staff"
          todayApi={apiMock}
          pollIntervalMs={5000}
          attentionRefreshMinIntervalMs={60_000}
        />
      </MemoryRouter>,
    );

    await act(async () => {
      await Promise.resolve();
    });
    expect(getToday).toHaveBeenCalledTimes(1);
    expect(getWhosWorking).toHaveBeenCalledTimes(0);

    // Periodic poll while visible hits ONLY getWhosWorking
    await act(async () => {
      vi.advanceTimersByTime(5000);
      await Promise.resolve();
    });
    expect(getToday).toHaveBeenCalledTimes(1);
    expect(getWhosWorking).toHaveBeenCalledTimes(1);

    // Pauses while tab is hidden
    setVisibility('hidden');
    await act(async () => {
      vi.advanceTimersByTime(15_000);
      await Promise.resolve();
    });
    expect(getToday).toHaveBeenCalledTimes(1);
    expect(getWhosWorking).toHaveBeenCalledTimes(1);

    // Quick visibility return (< 60s) refreshes cheap whos_working without rebuilding full Today payload
    setVisibility('visible');
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await Promise.resolve();
    });
    expect(getToday).toHaveBeenCalledTimes(1);
    expect(getWhosWorking).toHaveBeenCalledTimes(2);

    // Visibility return after >= 60s refreshes full Today attention payload
    setVisibility('hidden');
    await act(async () => {
      vi.advanceTimersByTime(60_000);
      await Promise.resolve();
    });
    setVisibility('visible');
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await Promise.resolve();
    });
    expect(getToday).toHaveBeenCalledTimes(2);
    expect(getWhosWorking).toHaveBeenCalledTimes(2);

    // Cleans up timers and listeners on unmount
    view.unmount();
    await act(async () => {
      vi.advanceTimersByTime(20_000);
      document.dispatchEvent(new Event('visibilitychange'));
      notifyTimekeepingLiveChange('clock_out');
      await Promise.resolve();
    });
    expect(getToday).toHaveBeenCalledTimes(2);
    expect(getWhosWorking).toHaveBeenCalledTimes(2);
  });

  it('keeps the existing dashboard data intact and shows an inline alert when a quiet refresh fails', async () => {
    const initial = makePayload({ scope: 'staff' });
    const getToday = vi.fn()
      .mockResolvedValueOnce(initial)
      .mockRejectedValueOnce(new ApiError('Temporary upstream timeout', 503))
      .mockResolvedValueOnce(initial);
    const getWhosWorking = vi.fn()
      .mockRejectedValueOnce(new ApiError('Live feed temporarily unavailable', 503))
      .mockResolvedValueOnce(initial.whos_working);
    const apiMock: TimekeepingTodayApi = { getToday, getWhosWorking };

    render(
      <MemoryRouter>
        <TimekeepingToday audience="staff" todayApi={apiMock} />
      </MemoryRouter>,
    );

    expect(await screen.findByRole('list', { name: 'Today attention items' })).toBeTruthy();
    expect(screen.getByText('Ana Cruz')).toBeTruthy();

    // Background whos_working refresh fails -> dashboard stays rendered with inline alert
    act(() => {
      notifyTimekeepingLiveChange('clock_in');
    });
    expect(await screen.findByText('Live feed temporarily unavailable')).toBeTruthy();
    expect(screen.getByRole('list', { name: 'Today attention items' })).toBeTruthy();
    expect(screen.getByText('Ana Cruz')).toBeTruthy();

    // Quiet full refresh failure also preserves existing dashboard data + renders inline alert
    const refreshButtons = screen.getAllByRole('button', { name: /Refresh/ });
    fireEvent.click(refreshButtons[0]);
    expect(await screen.findByText('Temporary upstream timeout')).toBeTruthy();
    expect(screen.getByRole('list', { name: 'Today attention items' })).toBeTruthy();
    expect(screen.getByText('Ana Cruz')).toBeTruthy();

    // Subsequent successful refresh clears the inline alert
    fireEvent.click(refreshButtons[0]);
    await waitFor(() => expect(screen.queryByText('Temporary upstream timeout')).toBeNull());
    expect(screen.getByRole('list', { name: 'Today attention items' })).toBeTruthy();
  });

  it('keeps the newer full refresh when an older Who’s Working poll answers late', async () => {
    const initial = makePayload({ scope: 'staff' });
    const fullRefreshPayload = makePayload({
      scope: 'staff',
      as_of: '2026-12-17T10:20:00+10:00',
      whos_working: {
        ...initial.whos_working,
        as_of: '2026-12-17T10:20:00+10:00',
        working: [initial.whos_working.working[0]],
        summary: {
          ...initial.whos_working.summary,
          total_clocked_in: 1,
          working_count: 1,
          on_break_count: 0,
          stale_count: 0,
        },
      },
    });

    let resolveStaleWhosWorking!: (value: TimekeepingTodayPayload['whos_working']) => void;
    const staleWhosWorkingPromise = new Promise<TimekeepingTodayPayload['whos_working']>((resolve) => {
      resolveStaleWhosWorking = resolve;
    });

    const getToday = vi.fn().mockResolvedValueOnce(initial).mockResolvedValueOnce(fullRefreshPayload);
    const getWhosWorking = vi.fn().mockReturnValueOnce(staleWhosWorkingPromise);
    const apiMock: TimekeepingTodayApi = { getToday, getWhosWorking };

    render(
      <MemoryRouter>
        <TimekeepingToday audience="staff" todayApi={apiMock} />
      </MemoryRouter>,
    );

    await screen.findByRole('list', { name: 'Today attention items' });

    // A Who's Working poll is still in flight when a full refresh completes
    act(() => notifyTimekeepingLiveChange('break_end'));
    expect(getWhosWorking).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(getToday).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.queryByText('Ben Santos')).toBeNull());

    // The superseded poll's late answer never overwrites the newer data
    await act(async () => {
      resolveStaleWhosWorking(initial.whos_working);
      await Promise.resolve();
    });
    expect(screen.queryByText('Ben Santos')).toBeNull();
  });

  it('preserves an existing Today attention refresh error when a subsequent Who’s Working poll succeeds', async () => {
    const initial = makePayload({ scope: 'staff' });
    const updatedWhosWorking = {
      ...initial.whos_working,
      as_of: '2026-12-17T10:25:00+10:00',
      working: [initial.whos_working.working[0]],
      summary: {
        ...initial.whos_working.summary,
        total_clocked_in: 1,
        working_count: 1,
        on_break_count: 0,
        stale_count: 0,
      },
    };

    const getToday = vi.fn()
      .mockResolvedValueOnce(initial)
      .mockRejectedValueOnce(new ApiError('Today attention temporarily unavailable', 503))
      .mockResolvedValueOnce(initial);
    const getWhosWorking = vi.fn()
      .mockResolvedValueOnce(updatedWhosWorking)
      .mockRejectedValueOnce(new ApiError('Who’s Working feed hiccup', 503))
      .mockResolvedValueOnce(updatedWhosWorking);
    const apiMock: TimekeepingTodayApi = { getToday, getWhosWorking };

    render(
      <MemoryRouter>
        <TimekeepingToday audience="staff" todayApi={apiMock} />
      </MemoryRouter>,
    );

    await screen.findByRole('list', { name: 'Today attention items' });
    const topRefreshButton = screen.getByRole('button', { name: 'Refresh' });
    const pollBoard = () => act(() => notifyTimekeepingLiveChange('break_end'));

    // Full attention refresh fails -> attention error alert appears
    fireEvent.click(topRefreshButton);
    expect(await screen.findByText('Today attention temporarily unavailable')).toBeTruthy();

    // Subsequent successful Who's Working poll updates the board WITHOUT clearing the attention error
    pollBoard();
    await waitFor(() => expect(getWhosWorking).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(screen.queryByText('Ben Santos')).toBeNull());
    expect(screen.getByText('Today attention temporarily unavailable')).toBeTruthy();

    // A Who's Working error displays separately without overwriting the attention error
    pollBoard();
    expect(await screen.findByText('Who’s Working feed hiccup')).toBeTruthy();
    expect(screen.getByText('Today attention temporarily unavailable')).toBeTruthy();

    // A successful Who's Working poll clears only the Who's Working error
    pollBoard();
    await waitFor(() => expect(screen.queryByText('Who’s Working feed hiccup')).toBeNull());
    expect(screen.getByText('Today attention temporarily unavailable')).toBeTruthy();

    // A successful full Today refresh clears the attention error
    fireEvent.click(topRefreshButton);
    await waitFor(() => expect(screen.queryByText('Today attention temporarily unavailable')).toBeNull());
  });

  it('only shows Phone clock switched off for 404 module_switched_off, not a generic 404', async () => {
    render(
      <MemoryRouter>
        <TimekeepingToday
          todayApi={{
            getToday: vi.fn().mockRejectedValue(new ApiError('Company not found', 404, undefined, { code: 'not_found' })),
            getWhosWorking: vi.fn(),
          }}
        />
      </MemoryRouter>,
    );

    expect(await screen.findByText('Company not found')).toBeTruthy();
    expect(screen.queryByText(/Phone clock is switched off/)).toBeNull();
  });

  it('renders clean all-clear, dark-gated (404), and unauthorized (403) states', async () => {
    const clearPayload = makePayload({
      attention_count: 0,
      attention_items: [],
      categories: [],
      whos_working: {
        ...makePayload().whos_working,
        working: [],
        summary: {
          total_clocked_in: 0,
          working_count: 0,
          on_break_count: 0,
          stale_count: 0,
          starting_count: 0,
          late_count: 0,
          missed_count: 0,
          upcoming_count: 0,
        },
      },
    });
    const view = render(
      <MemoryRouter>
        <TimekeepingToday todayApi={{ getToday: vi.fn().mockResolvedValue(clearPayload), getWhosWorking: vi.fn() }} />
      </MemoryRouter>,
    );
    expect(await screen.findByText(/Nothing needs your attention right now/)).toBeTruthy();
    expect(screen.getByText('Nobody is clocked in right now.')).toBeTruthy();

    view.rerender(
      <MemoryRouter>
        <TimekeepingToday
          todayApi={{
            getToday: vi.fn().mockRejectedValue(new ApiError('Switched off', 404, undefined, { code: 'module_switched_off' })),
            getWhosWorking: vi.fn(),
          }}
        />
      </MemoryRouter>,
    );
    expect(await screen.findByText(/Phone clock is switched off/)).toBeTruthy();

    view.rerender(
      <MemoryRouter>
        <TimekeepingToday
          todayApi={{
            getToday: vi.fn().mockRejectedValue(new ApiError('Forbidden', 403, undefined, { code: 'today_unauthorized' })),
            getWhosWorking: vi.fn(),
          }}
        />
      </MemoryRouter>,
    );
    expect(await screen.findByText(/You can’t see who’s working for this company/)).toBeTruthy();
  });

  it('displays projected overtime hours cleanly alongside the item count when complete and omits them when null or zero', async () => {
    const withProjected = makePayload({ scope: 'supervisor' });
    withProjected.attention_items = withProjected.attention_items.map((item) => (
      item.category === 'pending_time_and_overtime'
        ? {
          ...item,
          summary: '3 shifts awaiting approval · 1 overtime item pending (2.5h projected)',
          details: { ...item.details, projected_overtime_hours: 2.5 },
        }
        : item
    ));
    withProjected.categories = withProjected.attention_items;

    const view = render(
      <MemoryRouter>
        <TimekeepingToday audience="supervisor" todayApi={{ getToday: vi.fn().mockResolvedValue(withProjected), getWhosWorking: vi.fn() }} />
      </MemoryRouter>,
    );

    const list = await screen.findByRole('list', { name: 'Today attention items' });
    expect(within(list).getByTestId('today-projected-overtime-hours').textContent).toBe('2.5h projected OT');
    expect(document.body.textContent).not.toMatch(/\$|pay_rate|wage/i);

    // Incomplete calculation (null) omits the projected OT pill without breaking the item count
    const incomplete = makePayload({ scope: 'supervisor' });
    incomplete.attention_items = incomplete.attention_items.map((item) => (
      item.category === 'pending_time_and_overtime'
        ? { ...item, details: { ...item.details, projected_overtime_hours: null } }
        : item
    ));
    incomplete.categories = incomplete.attention_items;

    view.rerender(
      <MemoryRouter>
        <TimekeepingToday audience="supervisor" todayApi={{ getToday: vi.fn().mockResolvedValue(incomplete), getWhosWorking: vi.fn() }} />
      </MemoryRouter>,
    );
    await waitFor(() => expect(screen.queryByTestId('today-projected-overtime-hours')).toBeNull());
    expect(screen.queryByText(/projected OT/)).toBeNull();

    // Zero projected OT hours also omits the pill cleanly
    const zeroProjected = makePayload({ scope: 'supervisor' });
    zeroProjected.attention_items = zeroProjected.attention_items.map((item) => (
      item.category === 'pending_time_and_overtime'
        ? { ...item, details: { ...item.details, projected_overtime_hours: 0 } }
        : item
    ));
    zeroProjected.categories = zeroProjected.attention_items;

    view.rerender(
      <MemoryRouter>
        <TimekeepingToday audience="supervisor" todayApi={{ getToday: vi.fn().mockResolvedValue(zeroProjected), getWhosWorking: vi.fn() }} />
      </MemoryRouter>,
    );
    await waitFor(() => expect(screen.queryByTestId('today-projected-overtime-hours')).toBeNull());
  });
});
