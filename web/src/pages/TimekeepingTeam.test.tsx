// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { act } from 'react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { clientTimekeepingScheduleApi, timekeepingScheduleApi, type TeamActivity, type WhosWorking } from '@/services/timekeeping-schedule';
import TimekeepingTeam from './TimekeepingTeam';

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

const shiftSummary = {
  id: '901',
  work_date: '2026-12-07',
  starts_at: '2026-12-07T09:00:00+10:00',
  ends_at: '2026-12-07T17:00:00+10:00',
  early_clock_in_minutes: 5,
  earliest_clock_in_at: '2026-12-07T08:55:00+10:00',
  duration_seconds: 28_800,
  crosses_midnight: false,
};

const whosWorking: WhosWorking = {
  company_id: 7,
  timezone: 'Pacific/Guam',
  as_of: '2026-12-07T10:05:00+10:00',
  work_date: '2026-12-07',
  working: [
    {
      employee_id: 55, full_name: 'Ana Cruz', shift_id: '501', status: 'working', clocked_in_at: '2026-12-07T08:56:00+10:00',
      worked_seconds_so_far: 4_140, on_break_since: null, break_type: null, work_category_name: null, site_name: null,
      attendance: { status: 'early', capture_channel: 'phone', flexible_hours: false, unscheduled_review_required: false, scheduled_shift_id: '901',
        scheduled_starts_at: shiftSummary.starts_at, scheduled_ends_at: shiftSummary.ends_at, early_clock_in_minutes: 5, minutes_from_scheduled_start: -4 },
    },
    {
      employee_id: 77, full_name: 'Cora Lim', shift_id: '502', status: 'on_break', clocked_in_at: '2026-12-07T09:30:00+10:00',
      worked_seconds_so_far: 1_800, on_break_since: '2026-12-07T10:00:00+10:00', break_type: 'paid_rest', work_category_name: null, site_name: null,
      attendance: { status: 'unscheduled', capture_channel: 'phone', flexible_hours: false, unscheduled_review_required: true, scheduled_shift_id: null,
        scheduled_starts_at: null, scheduled_ends_at: null, early_clock_in_minutes: null, minutes_from_scheduled_start: null },
    },
  ],
  scheduled_not_clocked_in: [{ employee_id: 88, full_name: 'Dev Ramos', state: 'late', scheduled_shift: { ...shiftSummary, id: '904' } }],
  summary: { working_count: 1, on_break_count: 1, starting_count: 0, late_count: 1, missed_count: 0, upcoming_count: 0 },
};

const activity: TeamActivity = {
  company_id: 7,
  timezone: 'Pacific/Guam',
  week_start: '2026-12-06',
  week_end: '2026-12-12',
  previous_week_start: '2026-11-29',
  next_week_start: '2026-12-13',
  workers: [
    { employee_id: 55, full_name: 'Ana Cruz', scheduled_seconds: 28_800, scheduled_count: 1, worked_seconds: 4_140, shift_count: 1,
      early_count: 1, on_time_count: 0, late_count: 0, unscheduled_count: 0, review_flag_count: 0, currently: 'working' },
    { employee_id: 77, full_name: 'Cora Lim', scheduled_seconds: 0, scheduled_count: 0, worked_seconds: 1_800, shift_count: 1,
      early_count: 0, on_time_count: 0, late_count: 0, unscheduled_count: 1, review_flag_count: 1, currently: 'on_break' },
  ],
  recordable_workers: [
    { employee_id: 55, full_name: 'Ana Cruz' },
    { employee_id: 77, full_name: 'Cora Lim' },
    { employee_id: 99, full_name: 'Elena Gomez' },
  ],
  refused_clock_ins: [
    { clock_action_id: '4001', employee_id: 55, full_name: 'Ana Cruz', attempted_at: '2026-12-07T17:30:00+10:00', code: 'scheduled_shift_ended',
      message: 'Your shift ended at 5:00 PM. Ask your manager to record any time you worked after it.', scheduled_shift: shiftSummary, work_recorded: false },
  ],
  summary: { worker_count: 2, scheduled_seconds: 28_800, worked_seconds: 5_940, late_count: 0, review_flag_count: 1, refused_clock_in_count: 1, refused_clock_ins_truncated: false },
};

describe("TimekeepingTeam Who's Working and Team Activity", () => {
  it('counts worked time up live, holds it during an unpaid lunch, and keeps it going through a paid break', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date', 'performance'] });
    const startedAt = Date.now();
    let clockInShift = 0;
    // Like the server: each answer is as of the moment it is asked for. worked_seconds_so_far keeps
    // rising through an open unpaid lunch (only finished breaks come off it), so the page must use
    // worked_seconds_before_break there.
    const getWhosWorking = vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockImplementation(async () => {
      const since = Math.floor((Date.now() - startedAt) / 1000);
      return {
        ...whosWorking,
        working: [
          {
            ...whosWorking.working[0], worked_seconds_so_far: 4_140 + since - clockInShift,
            clocked_in_at: clockInShift ? '2026-12-07T08:57:00+10:00' : whosWorking.working[0].clocked_in_at,
          },
          {
            ...whosWorking.working[1], break_type: 'unpaid_meal', on_break_since: '2026-12-07T09:53:00+10:00',
            worked_seconds_so_far: 2_520 + since, worked_seconds_before_break: 1_380, break_elapsed_seconds: 720 + since,
          },
          {
            ...whosWorking.working[1], employee_id: 99, full_name: 'Elena Gomez', shift_id: '503', break_type: 'paid_rest',
            on_break_since: '2026-12-07T10:01:00+10:00', worked_seconds_so_far: 3_000 + since, worked_seconds_before_break: null,
            break_elapsed_seconds: 240 + since,
          },
        ],
      };
    });
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);

    render(<TimekeepingTeam />);
    await act(async () => { await vi.advanceTimersByTimeAsync(0); });
    const rowOf = (name: string) => screen.getAllByText(name, { selector: '.font-medium' })[0].closest('li')!;
    expect(rowOf('Ana Cruz').textContent).toContain('since 8:56 AM · 1h 9m worked');
    expect(rowOf('Cora Lim').textContent).toContain('23m worked · On lunch · 12m (since 9:53 AM)');
    expect(rowOf('Elena Gomez').textContent).toContain('50m worked · On short break · 4m (since 10:01 AM)');

    // Two 30 second polls in a minute: the times count on and the polls agree.
    await act(async () => { await vi.advanceTimersByTimeAsync(60_100); });
    expect(getWhosWorking.mock.calls.length).toBeGreaterThan(2);
    expect(rowOf('Ana Cruz').textContent).toContain('1h 10m worked');
    // The unpaid lunch holds worked time at 23m however long it runs; the lunch counts on.
    expect(rowOf('Cora Lim').textContent).toContain('23m worked · On lunch · 13m');
    // A paid break is worked time: both keep counting.
    expect(rowOf('Elena Gomez').textContent).toContain('51m worked · On short break · 5m');

    // A manager moves Ana's clock-in a minute later: the next poll shows it (1h 10m back to 1h 9m).
    clockInShift = 60;
    await act(async () => { await vi.advanceTimersByTimeAsync(30_000); });
    expect(rowOf('Ana Cruz').textContent).toContain('since 8:57 AM · 1h 9m worked');
    await act(async () => { await vi.advanceTimersByTimeAsync(30_000); });
    expect(rowOf('Cora Lim').textContent).toContain('23m worked · On lunch · 14m');
  });

  it('shows live shifts, breaks, attendance and scheduled workers who have not clocked in', async () => {
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);

    render(<TimekeepingTeam />);

    const asOf = await screen.findByText('As of 10:05 AM · 1 working · 1 on break · 1 late · 0 missed · 0 still to start');
    // The 30-second timestamp is not a live region, so screen readers are not interrupted.
    expect(asOf.closest('[aria-live]')).toBeNull();
    expect(screen.getByText('Early')).toBeTruthy();
    expect(screen.getAllByText('Not on the schedule').length).toBeGreaterThan(0);
    expect(screen.getAllByText('On break')).toHaveLength(2);
    const coraRow = screen.getAllByText('Cora Lim', { selector: '.font-medium' })[0].closest('li');
    expect(coraRow?.textContent).toMatch(/since 9:30 AM · 30m worked · On short break · 5m \(since 10:00 AM\)/);
    expect(screen.getByText('Late, not clocked in')).toBeTruthy();
    const table = screen.getByRole('table', { name: 'Hours and attendance by worker for the week' });
    expect(within(table).getByRole('row', { name: /Cora Lim/ }).textContent).toContain('(1 for review)');
    expect(within(table).getByText('1 early, 0 on time, 0 late')).toBeTruthy();
    // Refusals read for the reviewer, not the worker.
    expect(screen.getByText('Tried to clock in after the 9:00 AM – 5:00 PM shift ended.')).toBeTruthy();
    expect(screen.queryByText(/Ask your manager/)).toBeNull();
  });

  it('records refused work through the audited staff entry with Guam times and the refusal reference', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    const getActivity = vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 55,
      shift: { id: '601', clocked_in_at: '2026-12-07T17:30:00+10:00', clocked_out_at: '2026-12-07T19:00:00+10:00', worked_seconds: 5_400 },
      attendance: { ...whosWorking.working[1].attendance!, capture_channel: 'staff_assisted' },
    });

    render(<TimekeepingTeam />);
    const refusals = await screen.findByText('Refused clock-ins this week');
    const card = refusals.closest('div')!.parentElement!;
    await user.click(within(card).getByRole('button', { name: 'Record work' }));

    const dialog = await screen.findByRole('dialog');
    const started = within(dialog).getByLabelText('Started') as HTMLInputElement;
    expect(started.value).toBe('2026-12-07T17:30');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T19:00');
    const submit = within(dialog).getByRole('button', { name: 'Record work' }) as HTMLButtonElement;
    expect(submit.disabled).toBe(true);
    await user.type(within(dialog).getByLabelText('Reason'), 'Closed the register after her shift');
    await user.click(submit);

    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    const payload = createEntry.mock.calls[0][0];
    expect(payload).toMatchObject({
      employee_id: 55,
      clocked_in_at: '2026-12-07T17:30:00+10:00',
      clocked_out_at: '2026-12-07T19:00:00+10:00',
      reason: 'Closed the register after her shift',
      recovery_source: 'missed_punch',
      refused_clock_action_id: '4001',
    });
    expect(payload.action_key).toMatch(/^staff-/);
    expect(await screen.findByText(/Recorded 1.5 h for Ana Cruz\. It goes to shift review\. It wasn't on the schedule, so it needs a check\./)).toBeTruthy();
    // Initial load + single post-save refresh (never a duplicate reload from its own live broadcast).
    expect(getActivity).toHaveBeenCalledTimes(2);
  });

  it('clocks a working worker out at a corrected time with a reason, and refuses a shift the system already closed', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const clockOut = vi.spyOn(timekeepingScheduleApi, 'staffClockOut')
      .mockRejectedValueOnce(new ApiError('The system already closed this shift after 12 hours. Correct its clock-out in review.', 409, undefined,
        { code: 'shift_not_active', auto_closed: true }))
      .mockResolvedValueOnce({
        action: 'staff_assisted_clock_out', saved: true, employee_id: 55, reason: 'Left at 10', corrected: true,
        shift: { id: '501', status: 'completed', clocked_in_at: '2026-12-07T08:56:00+10:00', clocked_out_at: '2026-12-07T10:00:00+10:00', worked_seconds: 3_840 },
      });

    render(<TimekeepingTeam />);
    // Ana's shift is the first one on Who's working.
    await user.click((await screen.findAllByRole('button', { name: 'Clock out' }))[0]);

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/^In since 8:56 AM\./)).toBeTruthy();
    const stopped = within(dialog).getByLabelText('Stopped (Guam time)') as HTMLInputElement;
    await user.clear(stopped);
    await user.type(stopped, '2026-12-07T10:00');
    await user.type(within(dialog).getByLabelText('Reason'), 'Left at 10');
    await user.click(within(dialog).getByRole('button', { name: 'Clock out' }));
    expect(await within(dialog).findByText(/already closed this shift after 12 hours/)).toBeTruthy();

    await user.click(within(dialog).getByRole('button', { name: 'Clock out' }));
    await waitFor(() => expect(clockOut).toHaveBeenCalledTimes(2));
    expect(clockOut.mock.calls[1][0]).toMatchObject({
      employee_id: 55, shift_id: '501', clocked_out_at: '2026-12-07T10:00:00+10:00', reason: 'Left at 10',
    });
    expect(clockOut.mock.calls[1][0].action_key).not.toBe(clockOut.mock.calls[0][0].action_key);
    expect(await screen.findByText(/Clocked Ana Cruz out at Dec 7, 10:00 AM \(corrected time\)/)).toBeTruthy();
  });

  it('records a work category switch the worker missed, with a reason, and offers it only for categories they may switch to', async () => {
    const user = userEvent.setup();
    const withCategories: WhosWorking = {
      ...whosWorking,
      working: [
        { ...whosWorking.working[0], work_category_id: '1', work_category_name: 'Kitchen',
          allowed_work_categories: [{ id: '1', name: 'Kitchen' }, { id: '2', name: 'Prep' }] },
        { ...whosWorking.working[1], work_category_id: '1', work_category_name: 'Kitchen',
          allowed_work_categories: [{ id: '1', name: 'Kitchen' }, { id: '2', name: 'Prep' }] },
      ],
    };
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(withCategories);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue({
      ...activity,
      refused_clock_ins: [{ ...activity.refused_clock_ins[0], code: 'schedule_required', scheduled_shift: null }],
    });
    const switchCategory = vi.spyOn(timekeepingScheduleApi, 'staffSwitchCategory').mockResolvedValue({
      action: 'staff_assisted_switch_work_category', saved: true, employee_id: 55, actor_name: 'Rita Reviewer',
      switch: { id: '9', to_work_category_name: 'Prep', switched_at: '2026-12-07T09:30:00+10:00', reason: 'Moved to prep' },
    });

    render(<TimekeepingTeam />);
    expect(await screen.findByText('Tried to clock in with no shift scheduled that day, and a schedule is required.')).toBeTruthy();
    expect(screen.getByText('No shift scheduled')).toBeTruthy();
    // Only Ana is working; Cora is on a break, so her switch waits.
    const switchButtons = await screen.findAllByRole('button', { name: 'Switch work' });
    expect(switchButtons).toHaveLength(1);
    await user.click(switchButtons[0]);

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/Working under Kitchen now/)).toBeTruthy();
    const picker = within(dialog).getByLabelText('Switched to');
    expect(within(picker).queryByRole('option', { name: 'Kitchen' })).toBeNull();
    await user.selectOptions(picker, '2');
    const at = within(dialog).getByLabelText('Switched at (Guam time)') as HTMLInputElement;
    await user.clear(at);
    await user.type(at, '2026-12-07T09:30');
    await user.type(within(dialog).getByLabelText('Reason'), 'Moved to prep');
    await user.click(within(dialog).getByRole('button', { name: 'Record switch' }));

    await waitFor(() => expect(switchCategory).toHaveBeenCalledTimes(1));
    expect(switchCategory.mock.calls[0][0]).toMatchObject({
      employee_id: 55, shift_id: '501', work_category_id: '2', switched_at: '2026-12-07T09:30:00+10:00', reason: 'Moved to prep',
    });
    expect(await screen.findByText(/Recorded Ana Cruz's switch to Prep at 9:30 AM/)).toBeTruthy();
  });

  it('records a client manager\'s work switch through the client portal route, never the staff one (AP-5)', async () => {
    const user = userEvent.setup();
    const withCategories: WhosWorking = {
      ...whosWorking,
      working: [
        { ...whosWorking.working[0], work_category_id: '1', work_category_name: 'Kitchen',
          allowed_work_categories: [{ id: '1', name: 'Kitchen' }, { id: '2', name: 'Prep' }] },
      ],
    };
    vi.spyOn(clientTimekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(withCategories);
    vi.spyOn(clientTimekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const staffSwitch = vi.spyOn(timekeepingScheduleApi, 'staffSwitchCategory');
    const clientSwitch = vi.spyOn(clientTimekeepingScheduleApi, 'staffSwitchCategory').mockRejectedValueOnce(
      new ApiError('This shift is in a locked period.', 409, undefined, { code: 'period_locked' }),
    ).mockResolvedValue({
      action: 'staff_assisted_switch_work_category', saved: true, employee_id: 55, actor_name: 'Mina Manager',
      switch: { id: '9', to_work_category_name: 'Prep', switched_at: '2026-12-07T09:30:00+10:00', reason: 'Moved to prep' },
    });

    render(<TimekeepingTeam audience="client" />);
    await user.click(await screen.findByRole('button', { name: 'Switch work' }));
    const dialog = await screen.findByRole('dialog');
    await user.selectOptions(within(dialog).getByLabelText('Switched to'), '2');
    const at = within(dialog).getByLabelText('Switched at (Guam time)') as HTMLInputElement;
    await user.clear(at);
    await user.type(at, '2026-12-07T09:30');
    await user.type(within(dialog).getByLabelText('Reason'), 'Moved to prep');
    await user.click(within(dialog).getByRole('button', { name: 'Record switch' }));

    // A locked period points a client manager to Review shifts, like the other Team actions.
    expect(await within(dialog).findByText(/Open Review shifts to unlock the period/)).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Record switch' }));

    await waitFor(() => expect(clientSwitch).toHaveBeenCalledTimes(2));
    expect(clientSwitch.mock.calls[0][0]).toMatchObject({ employee_id: 55, shift_id: '501', work_category_id: '2' });
    expect(staffSwitch).not.toHaveBeenCalled();
    expect(await screen.findByText(/Recorded Ana Cruz's switch to Prep at 9:30 AM/)).toBeTruthy();
  });

  it('explains when the viewer is not in a review group', async () => {
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockRejectedValue(
      new ApiError('You are not assigned to any timekeeping review group for this company.', 403, undefined, { code: 'reviewer_scope_required' }),
    );
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    render(<TimekeepingTeam />);
    expect(await screen.findByText(/To see who.s working and approve hours here, ask a firm owner or admin to add you as a reviewer\./)).toBeTruthy();
    // Nothing went wrong, so it isn't an error.
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.queryByText('Ana Cruz')).toBeNull();
  });
  it('shows a firm owner in no review group everyone, with no buttons and no week', async () => {
    // Just what the server sends about someone outside their groups.
    const viewOnly = whosWorking.working.map((row, index) => ({
      employee_id: row.employee_id, full_name: row.full_name, shift_id: row.shift_id, status: index === 0 ? 'on_break' as const : 'working' as const,
      clocked_in_at: row.clocked_in_at, elapsed_seconds: 7200, work_category_name: row.work_category_name, view_only: true,
    }));
    const getWhosWorking = vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue({ ...whosWorking, working: viewOnly, scheduled_not_clocked_in: [], whole_team: true, review_groups_assigned: false });
    const getActivity = vi.spyOn(timekeepingScheduleApi, 'getActivity').mockRejectedValue(new ApiError('No group', 403, undefined, { code: 'reviewer_scope_required' }));
    render(<MemoryRouter><TimekeepingTeam /></MemoryRouter>);
    expect(await screen.findByText(/To approve hours here, ask another owner or admin at your firm to add you/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'See where reviewers are added' }).getAttribute('href')).toBe('/companies/7/timekeeping-assignments#review-groups');
    expect(screen.getAllByText('Ana Cruz').length).toBeGreaterThan(0);
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.queryByRole('button', { name: /clock out|break|switch|record/i })).toBeNull();
    const first = screen.getAllByText(viewOnly[0].full_name, { selector: '.font-medium' })[0].closest('li')!;
    expect(first.textContent).toContain('in for 2h');
    expect(first.textContent).toContain('On break');
    expect(first.textContent).not.toMatch(/worked|lunch|\(since/i);
    expect(screen.queryByText(/\d+ late|still to start|Scheduled today, not clocked in/)).toBeNull();
    // The week they may not see isn't asked for again.
    await act(async () => { document.dispatchEvent(new Event('visibilitychange')); });
    await waitFor(() => expect(getWhosWorking).toHaveBeenCalledTimes(2));
    expect(getActivity).toHaveBeenCalledTimes(1);
  });

  const forgotten = { ...whosWorking.working[0], clocked_in_at: '2026-12-06T13:00:00+10:00', worked_seconds_so_far: 75_900, stale: true, stale_reason: 'overdue_auto_close' as const };

  it('says a shift left open started yesterday, and opens the clock-out with no time filled in', async () => {
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue({ ...whosWorking, working: [forgotten, whosWorking.working[1]] });
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const user = userEvent.setup();
    render(<TimekeepingTeam />);
    const warning = await screen.findByTestId('forgotten-clock-out');
    expect(warning.textContent).toContain('Started yesterday at 1:00 PM. May have forgotten to clock out.');
    await user.click(within(warning).getByRole('button', { name: 'Fix clock-out for Ana Cruz' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/^In since yesterday 1:00 PM\./)).toBeTruthy();
    expect((within(dialog).getByLabelText('Stopped (Guam time)') as HTMLInputElement).value).toBe('');
  });

  it('names the day in the Start break window when the shift did not start today', async () => {
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue({ ...whosWorking, working: [{ ...forgotten, stale: false, stale_reason: null }] });
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const user = userEvent.setup();
    render(<TimekeepingTeam />);
    await user.click((await screen.findAllByRole('button', { name: /^Start break/ }))[0]);
    expect((await screen.findByRole('dialog')).textContent).toMatch(/yesterday 1:00 PM/);
  });

  it('tells someone who may not fix a shift left open who to ask, with no button', async () => {
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue({
      ...whosWorking, whole_team: true, review_groups_assigned: true,
      working: [
        { ...forgotten, own_record: true },
        { employee_id: 77, full_name: 'Cora Lim', shift_id: '502', status: 'working', clocked_in_at: forgotten.clocked_in_at, elapsed_seconds: 75_900,
          work_category_name: null, view_only: true, stale: true, stale_reason: 'overdue_auto_close', ask_names: ['Rosa Admin'] },
      ],
    });
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    render(<MemoryRouter><TimekeepingTeam /></MemoryRouter>);
    const warnings = (await screen.findAllByTestId('forgotten-clock-out')).map((box) => box.textContent);
    expect(warnings).toEqual([
      expect.stringContaining('This is your own shift. Ask another manager to fix it.'),
      expect.stringContaining('Ask Rosa Admin to fix it.'),
    ]);
    expect(screen.queryByRole('button', { name: /clock.out|start break/i })).toBeNull();
  });

  it('offers buttons only for people in the owner’s own review groups', async () => {
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue({
      ...whosWorking, whole_team: true, review_groups_assigned: true,
      working: [whosWorking.working[0], { ...whosWorking.working[1], view_only: true }],
    });
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    render(<MemoryRouter><TimekeepingTeam /></MemoryRouter>);
    const rowOf = (name: string) => screen.getAllByText(name, { selector: '.font-medium' })[0].closest('li')!;
    await screen.findAllByText('Ana Cruz');
    expect(within(rowOf('Ana Cruz')).getAllByRole('button').length).toBeGreaterThan(0);
    expect(within(rowOf('Cora Lim')).queryByRole('button')).toBeNull();
    expect(screen.queryByText(/you need to be added as a reviewer/)).toBeNull();
  });

  it('refreshes every 30 seconds, catches up when the tab is shown again, and stops on unmount', async () => {
    vi.useFakeTimers();
    const getWhosWorking = vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);

    const { unmount } = render(<TimekeepingTeam />);
    await act(async () => { await vi.advanceTimersByTimeAsync(0); });
    expect(getWhosWorking).toHaveBeenCalledTimes(1);

    await act(async () => { await vi.advanceTimersByTimeAsync(30_000); });
    expect(getWhosWorking).toHaveBeenCalledTimes(2);

    await act(async () => { document.dispatchEvent(new Event('visibilitychange')); await vi.advanceTimersByTimeAsync(0); });
    expect(getWhosWorking).toHaveBeenCalledTimes(3);

    unmount();
    await act(async () => { await vi.advanceTimersByTimeAsync(90_000); });
    document.dispatchEvent(new Event('visibilitychange'));
    expect(getWhosWorking).toHaveBeenCalledTimes(3);
  });

  it('keeps the data and an open Record work dialog when a background refresh fails', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking')
      .mockResolvedValueOnce(whosWorking)
      .mockRejectedValue(new ApiError('Network error', 503));
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);

    render(<TimekeepingTeam />);
    const refusals = await screen.findByText('Refused clock-ins this week');
    await user.click(within(refusals.closest('div')!.parentElement!).getByRole('button', { name: 'Record work' }));
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Reason'), 'Draft reason');

    await act(async () => { await vi.advanceTimersByTimeAsync(30_000); });
    expect(await screen.findByText('Network error')).toBeTruthy();
    expect(screen.getByRole('dialog')).toBeTruthy();
    expect((within(screen.getByRole('dialog')).getByLabelText('Reason') as HTMLInputElement).value).toBe('Draft reason');
    expect(screen.getAllByText('Ana Cruz').length).toBeGreaterThan(0);
  });

  it('keeps a refused Record work error in the dialog and uses a fresh action key for the next attempt', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry')
      .mockRejectedValueOnce(new ApiError('This action key was already used for a different entry.', 409, undefined, { code: 'action_key_conflict' }))
      .mockRejectedValueOnce(new ApiError('Network error', 503))
      .mockResolvedValueOnce({
        saved: true,
        employee_id: 55,
        shift: { id: '601', clocked_in_at: '2026-12-07T17:30:00+10:00', clocked_out_at: '2026-12-07T19:00:00+10:00', worked_seconds: 5_400 },
        attendance: null,
      });

    render(<TimekeepingTeam />);
    const refusals = await screen.findByText('Refused clock-ins this week');
    await user.click(within(refusals.closest('div')!.parentElement!).getByRole('button', { name: 'Record work' }));
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T19:00');
    await user.type(within(dialog).getByLabelText('Reason'), 'Closed the register');
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));

    expect(await within(dialog).findByText('This entry was already submitted with different details. Check the times and reason, then record it again.')).toBeTruthy();
    expect(screen.getByRole('dialog')).toBeTruthy();

    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    expect(await within(dialog).findByText('Network error')).toBeTruthy();

    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(3));
    const [first, second, third] = createEntry.mock.calls.map((call) => call[0].action_key);
    // A 409 saved nothing, so the key rotates; a 503 might have saved, so the retry reuses it.
    expect(second).not.toBe(first);
    expect(third).toBe(second);
    expect(await screen.findByText(/Recorded 1.5 h for Ana Cruz/)).toBeTruthy();
  });

  it('offers both actions for a scoped worker with no weekly shifts', async () => {
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    render(<TimekeepingTeam />);
    const row = within((await screen.findByText('Elena Gomez')).closest('li')!);
    expect(row.getByRole('button', { name: 'Record work' })).toBeTruthy();
    await userEvent.click(row.getByRole('button', { name: 'Clock in' }));
    const dialog = within(await screen.findByRole('dialog', { name: 'Clock in Elena Gomez' }));
    vi.spyOn(timekeepingScheduleApi, 'staffClockIn').mockRejectedValue(
      new ApiError('Clock them out first.', 409, undefined, { code: 'already_clocked_in' }),
    );
    await userEvent.type(dialog.getByLabelText('Reason'), 'Forgot to punch');
    await userEvent.click(dialog.getByRole('button', { name: 'Clock in' }));
    expect(await dialog.findByText(/ask a manager who can see it/)).toBeTruthy();
  });

  it('lets staff record assisted work for an eligible worker with no activity yet and pre-selects row workers', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue({
      ...activity,
      workers: [],
      refused_clock_ins: [],
      summary: { ...activity.summary, worker_count: 0, refused_clock_in_count: 0 },
    });
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 99,
      shift: { id: '602', clocked_in_at: '2026-12-07T09:00:00+10:00', clocked_out_at: '2026-12-07T12:00:00+10:00', worked_seconds: 10_800 },
      attendance: null,
    });

    render(<TimekeepingTeam />);
    expect(await screen.findByText('No scheduled or worked time this week.')).toBeTruthy();
    await user.click(screen.getAllByRole('button', { name: 'Record work' })[0]);

    const dialog = await screen.findByRole('dialog');
    const workerSelect = within(dialog).getByLabelText('Worker') as HTMLSelectElement;
    expect(Array.from(workerSelect.options).map((option) => option.text)).toEqual([
      'Choose a worker',
      'Ana Cruz',
      'Cora Lim',
      'Elena Gomez',
    ]);
    await user.selectOptions(workerSelect, '99');
    await user.type(within(dialog).getByLabelText('Started'), '2026-12-07T09:00');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T12:00');
    await user.type(within(dialog).getByLabelText('Reason'), 'Worked during internet outage');
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));

    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    expect(createEntry.mock.calls[0][0]).toMatchObject({
      employee_id: 99,
      clocked_in_at: '2026-12-07T09:00:00+10:00',
      clocked_out_at: '2026-12-07T12:00:00+10:00',
      reason: 'Worked during internet outage',
      recovery_source: 'missed_punch',
    });
    expect(await screen.findByText(/Recorded 3 h for Elena Gomez\. It goes to shift review\./)).toBeTruthy();
  });

  it('filters site and work category per worker, validates breaks, resets cleanly on worker switch, and submits structured payload', async () => {
    const user = userEvent.setup();
    const structuredActivity: TeamActivity = {
      ...activity,
      break_types: ['paid_rest', 'unpaid_meal'],
      meal_relief_question: true,
      recordable_workers: [
        {
          employee_id: 55,
          full_name: 'Ana Cruz',
          work_choices: {
            assignment_version: 3,
            allowed_sites: [
              { id: '10', name: 'Main Hangar', is_primary: true },
              { id: '11', name: 'North Ramp', is_primary: false },
            ],
            allowed_work_categories: [
              { id: '20', name: 'Flight Hours' },
              { id: '21', name: 'Admin Duties' },
            ],
          },
        },
        {
          employee_id: 77,
          full_name: 'Cora Lim',
          work_choices: {
            assignment_version: 5,
            allowed_sites: [{ id: '12', name: 'Harbor Kitchen', is_primary: true }],
            allowed_work_categories: [
              { id: '30', name: 'Line Cook' },
              { id: '31', name: 'Prep' },
            ],
          },
        },
      ],
    };
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(structuredActivity);
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 77,
      shift: { id: '610', clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: '2026-12-07T16:30:00+10:00', worked_seconds: 28_800 },
      attendance: null,
    });

    render(<TimekeepingTeam />);
    await user.click((await screen.findAllByRole('button', { name: 'Record work' }))[0]);
    const dialog = await screen.findByRole('dialog');

    // Pick Ana Cruz first -> sees Ana's sites and categories, zero pay/dollar rates.
    await user.selectOptions(within(dialog).getByLabelText('Worker'), '55');
    const siteSelect = within(dialog).getByLabelText('Work site') as HTMLSelectElement;
    const categorySelect = within(dialog).getByLabelText('Work category / job') as HTMLSelectElement;
    expect(Array.from(siteSelect.options).map((o) => o.text)).toEqual(['No site selected', 'Main Hangar (Primary)', 'North Ramp']);
    expect(Array.from(categorySelect.options).map((o) => o.text)).toEqual(['No work category selected', 'Flight Hours', 'Admin Duties']);
    expect(dialog.textContent).not.toMatch(/\$\d|\bhourly rate\b|\bwage\b/i);

    await user.selectOptions(siteSelect, '10');
    await user.selectOptions(categorySelect, '20');
    await user.type(within(dialog).getByLabelText('Started'), '2026-12-07T08:00');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T16:30');
    await user.click(within(dialog).getByRole('button', { name: /Add break/i }));
    expect(within(dialog).getByLabelText('Break 1 type')).toBeTruthy();

    // Switching worker to Cora Lim cleanly resets site, category (filtered to Cora's assignment), and breaks!
    await user.selectOptions(within(dialog).getByLabelText('Worker'), '77');
    expect(within(dialog).queryByLabelText('Break 1 type')).toBeNull();
    const coraSite = within(dialog).getByLabelText('Work site') as HTMLSelectElement;
    const coraCategory = within(dialog).getByLabelText('Work category / job') as HTMLSelectElement;
    expect(Array.from(coraSite.options).map((o) => o.text)).toEqual(['No site selected', 'Harbor Kitchen (Primary)']);
    expect(coraSite.value).toBe('12'); // Auto-selected single site
    expect(Array.from(coraCategory.options).map((o) => o.text)).toEqual(['No work category selected', 'Line Cook', 'Prep']);
    expect(coraCategory.value).toBe('');

    await user.selectOptions(coraCategory, '31');

    // Add paid rest + unpaid meal breaks and verify validation before submit.
    await user.click(within(dialog).getByRole('button', { name: /Add break/i }));
    await user.selectOptions(within(dialog).getByLabelText('Break 1 type'), 'paid_rest');
    const b1Start = within(dialog).getByLabelText('Break 1 start') as HTMLInputElement;
    const b1End = within(dialog).getByLabelText('Break 1 end') as HTMLInputElement;
    await user.clear(b1Start);
    await user.type(b1Start, '2026-12-07T07:30');
    await user.clear(b1End);
    await user.type(b1End, '2026-12-07T07:45');
    await user.type(within(dialog).getByLabelText('Reason'), 'Power outage at kitchen');
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    expect(within(dialog).getByText('Break 1 must fall within the shift window.')).toBeTruthy();
    expect(createEntry).not.toHaveBeenCalled();

    // Fix Break 1 (clears inline error) and add Break 2 (unpaid meal, fully relieved).
    await user.clear(b1Start);
    await user.type(b1Start, '2026-12-07T10:00');
    expect(within(dialog).queryByText('Break 1 must fall within the shift window.')).toBeNull();
    await user.clear(b1End);
    await user.type(b1End, '2026-12-07T10:15');

    await user.click(within(dialog).getByRole('button', { name: /Add break/i }));
    // Lunch default 12:00–12:30 fits within 08:00–16:30.
    expect((within(dialog).getByLabelText('Break 2 start') as HTMLInputElement).value).toBe('2026-12-07T12:00');
    expect((within(dialog).getByLabelText('Break 2 end') as HTMLInputElement).value).toBe('2026-12-07T12:30');
    await user.click(within(dialog).getByRole('checkbox', { name: /Fully relieved of all duty/i }));

    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    expect(createEntry.mock.calls[0][0]).toMatchObject({
      employee_id: 77,
      clocked_in_at: '2026-12-07T08:00:00+10:00',
      clocked_out_at: '2026-12-07T16:30:00+10:00',
      reason: 'Power outage at kitchen',
      recovery_source: 'missed_punch',
      site_id: '12',
      work_category_id: '31',
      assignment_version: 5,
      breaks: [
        { break_type: 'paid_rest', started_at: '2026-12-07T10:00:00+10:00', ended_at: '2026-12-07T10:15:00+10:00' },
        { break_type: 'unpaid_meal', started_at: '2026-12-07T12:00:00+10:00', ended_at: '2026-12-07T12:30:00+10:00', fully_relieved: true },
      ],
    });
  });

  it('wires structured site, category, and breaks through the client portal workspace API', async () => {
    const user = userEvent.setup();
    vi.spyOn(clientTimekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(clientTimekeepingScheduleApi, 'getActivity').mockResolvedValue({
      ...activity,
      recordable_workers: [{
        employee_id: 55,
        full_name: 'Ana Cruz',
        work_choices: {
          assignment_version: 2,
          allowed_sites: [{ id: '10', name: 'Main Hangar', is_primary: true }],
          allowed_work_categories: [{ id: '20', name: 'Flight Hours' }],
        },
      }],
    });
    const createEntry = vi.spyOn(clientTimekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 55,
      shift: { id: '611', clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: '2026-12-07T12:00:00+10:00', worked_seconds: 14_400 },
      attendance: null,
    });

    render(<TimekeepingTeam audience="client" />);
    const table = await screen.findByRole('table', { name: 'Hours and attendance by worker for the week' });
    await user.click(within(within(table).getByRole('row', { name: /Ana Cruz/ })).getByRole('button', { name: 'Record work' }));
    const dialog = await screen.findByRole('dialog');

    // Single site & single category both auto-selected!
    expect((within(dialog).getByLabelText('Work site') as HTMLSelectElement).value).toBe('10');
    expect((within(dialog).getByLabelText('Work category / job') as HTMLSelectElement).value).toBe('20');
    await user.type(within(dialog).getByLabelText('Started'), '2026-12-07T08:00');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T12:00');
    await user.type(within(dialog).getByLabelText('Reason'), 'Missed clock-in');
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));

    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    expect(createEntry.mock.calls[0][0]).toMatchObject({
      employee_id: 55,
      site_id: '10',
      work_category_id: '20',
      assignment_version: 2,
    });
  });

  it('resolves historical assignment choices at entered shift start and offers untagged submit when no assignment covers that date', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue({
      ...activity,
      recordable_workers: [{
        employee_id: 55,
        full_name: 'Ana Cruz',
        work_choices: {
          assignment_version: 5,
          allowed_sites: [{ id: '11', name: 'North Ramp', is_primary: true }],
          allowed_work_categories: [{ id: '21', name: 'Admin Duties' }],
          history: [
            {
              assignment_version: 5,
              effective_from: '2026-12-08T00:00:00.000000+10:00',
              effective_to: null,
              allowed_sites: [{ id: '11', name: 'North Ramp', is_primary: true }],
              allowed_work_categories: [{ id: '21', name: 'Admin Duties' }],
            },
            {
              assignment_version: 4,
              effective_from: '2026-12-01T00:00:00.000000+10:00',
              effective_to: '2026-12-08T00:00:00.000000+10:00',
              allowed_sites: [{ id: '10', name: 'Main Hangar', is_primary: true }],
              allowed_work_categories: [{ id: '20', name: 'Flight Hours' }],
            },
          ],
        },
      }],
    });
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 55,
      shift: { id: '620', clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: '2026-12-07T16:00:00+10:00', worked_seconds: 28_800 },
      attendance: null,
    });

    render(<TimekeepingTeam />);
    await user.click((await screen.findAllByRole('button', { name: 'Record work' }))[0]);
    const dialog = await screen.findByRole('dialog');

    await user.selectOptions(within(dialog).getByLabelText('Worker'), '55');
    // Before typing Started, active v5 is shown.
    expect((within(dialog).getByLabelText('Work site') as HTMLSelectElement).value).toBe('11');

    // Entering yesterday's Started (Dec 7) resolves historical v4 (Main Hangar / Flight Hours)!
    await user.type(within(dialog).getByLabelText('Started'), '2026-12-07T08:00');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T16:00');
    const siteSelect = within(dialog).getByLabelText('Work site') as HTMLSelectElement;
    const catSelect = within(dialog).getByLabelText('Work category / job') as HTMLSelectElement;
    expect(Array.from(siteSelect.options).map((o) => o.text)).toEqual(['No site selected', 'Main Hangar (Primary)']);
    expect(Array.from(catSelect.options).map((o) => o.text)).toEqual(['No work category selected', 'Flight Hours']);
    await user.selectOptions(siteSelect, '10');
    await user.selectOptions(catSelect, '20');
    await user.type(within(dialog).getByLabelText('Reason'), 'Yesterday missed punch');
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));

    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    expect(createEntry.mock.calls[0][0]).toMatchObject({
      employee_id: 55,
      site_id: '10',
      work_category_id: '20',
      assignment_version: 4,
    });

    // Open again and enter a date before v4 (Nov 20) -> clear untagged notice, omits site/category/version.
    await user.click((await screen.findAllByRole('button', { name: 'Record work' }))[0]);
    const dialog2 = await screen.findByRole('dialog');
    await user.selectOptions(within(dialog2).getByLabelText('Worker'), '55');
    await user.type(within(dialog2).getByLabelText('Started'), '2026-11-20T08:00');
    await user.type(within(dialog2).getByLabelText('Stopped'), '2026-11-20T12:00');
    expect(within(dialog2).getByTestId('staff-no-assignment-for-date').textContent).toContain(
      "Assignment details for that shift date aren't available here — you can still submit this shift untagged.",
    );
    expect(within(dialog2).queryByLabelText('Work site')).toBeNull();
    await user.type(within(dialog2).getByLabelText('Reason'), 'Pre-assignment shift');
    await user.click(within(dialog2).getByRole('button', { name: 'Record work' }));

    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(2));
    expect(createEntry.mock.calls[1][0]).not.toHaveProperty('site_id');
    expect(createEntry.mock.calls[1][0]).not.toHaveProperty('work_category_id');
    expect(createEntry.mock.calls[1][0]).not.toHaveProperty('assignment_version');
  });

  it('never silently substitutes a removed site on 30-second background refresh and blocks submit until confirmed', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const initialActivity: TeamActivity = {
      ...activity,
      recordable_workers: [{
        employee_id: 55,
        full_name: 'Ana Cruz',
        work_choices: {
          assignment_version: 4,
          allowed_sites: [
            { id: '10', name: 'Main Hangar', is_primary: true },
            { id: '11', name: 'North Ramp', is_primary: false },
          ],
          allowed_work_categories: [{ id: '20', name: 'Flight Hours' }],
          history: [{
            assignment_version: 4,
            effective_from: '2026-12-01T00:00:00.000000+10:00',
            effective_to: null,
            allowed_sites: [
              { id: '10', name: 'Main Hangar', is_primary: true },
              { id: '11', name: 'North Ramp', is_primary: false },
            ],
            allowed_work_categories: [{ id: '20', name: 'Flight Hours' }],
          }],
        },
      }],
    };
    const refreshedActivity: TeamActivity = {
      ...activity,
      recordable_workers: [{
        employee_id: 55,
        full_name: 'Ana Cruz',
        work_choices: {
          assignment_version: 5,
          allowed_sites: [{ id: '11', name: 'North Ramp', is_primary: true }],
          allowed_work_categories: [{ id: '20', name: 'Flight Hours' }],
          history: [{
            assignment_version: 5,
            effective_from: '2026-12-01T00:00:00.000000+10:00',
            effective_to: null,
            allowed_sites: [{ id: '11', name: 'North Ramp', is_primary: true }],
            allowed_work_categories: [{ id: '20', name: 'Flight Hours' }],
          }],
        },
      }],
    };
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity')
      .mockResolvedValueOnce(initialActivity)
      .mockResolvedValue(refreshedActivity);
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 55,
      shift: { id: '625', clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: '2026-12-07T12:00:00+10:00', worked_seconds: 14_400 },
      attendance: null,
    });

    render(<TimekeepingTeam />);
    await user.click((await screen.findAllByRole('button', { name: 'Record work' }))[0]);
    const dialog = await screen.findByRole('dialog');

    await user.selectOptions(within(dialog).getByLabelText('Worker'), '55');
    await user.type(within(dialog).getByLabelText('Started'), '2026-12-07T08:00');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T12:00');
    await user.selectOptions(within(dialog).getByLabelText('Work site'), '10');
    await user.type(within(dialog).getByLabelText('Reason'), 'Confirmed after refresh');

    // Trigger 30-second background refresh -> Site 10 is removed, leaving only Site 11.
    await act(async () => { await vi.advanceTimersByTimeAsync(30_000); });

    // Must NOT silently substitute Site 11! Clears site to '' and shows inline warning.
    expect((within(dialog).getByLabelText('Work site') as HTMLSelectElement).value).toBe('');
    expect(within(dialog).getByTestId('staff-choices-refresh-warning')).toBeTruthy();

    // Adjusting Started by 1 minute within the SAME assignment window must keep
    // the warning visible, NOT auto-select Site 11, and keep submission blocked!
    const startInput = within(dialog).getByLabelText('Started') as HTMLInputElement;
    await user.clear(startInput);
    await user.type(startInput, '2026-12-07T08:01');
    expect((within(dialog).getByLabelText('Work site') as HTMLSelectElement).value).toBe('');
    expect(within(dialog).getByTestId('staff-choices-refresh-warning')).toBeTruthy();

    // Submission is blocked while unconfirmed.
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    expect(createEntry).not.toHaveBeenCalled();

    // Explicitly re-selecting Site 11 clears the warning and submits with v5.
    await user.selectOptions(within(dialog).getByLabelText('Work site'), '11');
    expect(within(dialog).queryByTestId('staff-choices-refresh-warning')).toBeNull();
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    expect(createEntry.mock.calls[0][0]).toMatchObject({
      employee_id: 55,
      site_id: '11',
      work_category_id: '20',
      assignment_version: 5,
    });
  });

  it('triggers refresh warning on category-only invalidation and preserves it across same-window start edits', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const initialActivity: TeamActivity = {
      ...activity,
      recordable_workers: [{
        employee_id: 55,
        full_name: 'Ana Cruz',
        work_choices: {
          assignment_version: 5,
          allowed_sites: [{ id: '10', name: 'Main Hangar', is_primary: true }],
          allowed_work_categories: [
            { id: '20', name: 'Flight Hours' },
            { id: '21', name: 'Admin Duties' },
          ],
          history: [{
            assignment_version: 5,
            effective_from: '2026-12-01T00:00:00.000000+10:00',
            effective_to: null,
            allowed_sites: [{ id: '10', name: 'Main Hangar', is_primary: true }],
            allowed_work_categories: [
              { id: '20', name: 'Flight Hours' },
              { id: '21', name: 'Admin Duties' },
            ],
          }],
        },
      }],
    };
    const refreshedActivity: TeamActivity = {
      ...activity,
      recordable_workers: [{
        employee_id: 55,
        full_name: 'Ana Cruz',
        work_choices: {
          assignment_version: 5,
          allowed_sites: [{ id: '10', name: 'Main Hangar', is_primary: true }],
          allowed_work_categories: [{ id: '21', name: 'Admin Duties' }],
          history: [{
            assignment_version: 5,
            effective_from: '2026-12-01T00:00:00.000000+10:00',
            effective_to: null,
            allowed_sites: [{ id: '10', name: 'Main Hangar', is_primary: true }],
            allowed_work_categories: [{ id: '21', name: 'Admin Duties' }],
          }],
        },
      }],
    };
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity')
      .mockResolvedValueOnce(initialActivity)
      .mockResolvedValue(refreshedActivity);
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 55,
      shift: { id: '626', clocked_in_at: '2026-12-07T08:01:00+10:00', clocked_out_at: '2026-12-07T12:00:00+10:00', worked_seconds: 14_340 },
      attendance: null,
    });

    render(<TimekeepingTeam />);
    await user.click((await screen.findAllByRole('button', { name: 'Record work' }))[0]);
    const dialog = await screen.findByRole('dialog');

    await user.selectOptions(within(dialog).getByLabelText('Worker'), '55');
    await user.type(within(dialog).getByLabelText('Started'), '2026-12-07T08:00');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T12:00');
    expect((within(dialog).getByLabelText('Work site') as HTMLSelectElement).value).toBe('10');
    await user.selectOptions(within(dialog).getByLabelText('Work category / job'), '20');
    await user.type(within(dialog).getByLabelText('Reason'), 'Category refresh check');

    // Background refresh removes Category 20 (leaving only 21), keeping Site 10 valid.
    await act(async () => { await vi.advanceTimersByTimeAsync(30_000); });

    expect((within(dialog).getByLabelText('Work site') as HTMLSelectElement).value).toBe('10');
    expect((within(dialog).getByLabelText('Work category / job') as HTMLSelectElement).value).toBe('');
    expect(within(dialog).getByTestId('staff-choices-refresh-warning')).toBeTruthy();

    // Edit Started by 1 minute within the same window -> warning stays, 21 is NOT auto-selected, submit stays blocked.
    const startInput = within(dialog).getByLabelText('Started') as HTMLInputElement;
    await user.clear(startInput);
    await user.type(startInput, '2026-12-07T08:01');
    expect((within(dialog).getByLabelText('Work category / job') as HTMLSelectElement).value).toBe('');
    expect(within(dialog).getByTestId('staff-choices-refresh-warning')).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    expect(createEntry).not.toHaveBeenCalled();

    // Explicitly re-selecting Category 21 clears warning and submits cleanly.
    await user.selectOptions(within(dialog).getByLabelText('Work category / job'), '21');
    expect(within(dialog).queryByTestId('staff-choices-refresh-warning')).toBeNull();
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    expect(createEntry.mock.calls[0][0]).toMatchObject({
      employee_id: 55,
      site_id: '10',
      work_category_id: '21',
      assignment_version: 5,
    });
  });

  it('preserves historical window context and pending refresh warning when clearing and retyping Started', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const makeActivity = (v4Sites: Array<{ id: string; name: string; is_primary: boolean }>): TeamActivity => ({
      ...activity,
      recordable_workers: [{
        employee_id: 55,
        full_name: 'Ana Cruz',
        work_choices: {
          assignment_version: 5,
          allowed_sites: [{ id: '11', name: 'North Ramp', is_primary: true }],
          allowed_work_categories: [{ id: '21', name: 'Admin Duties' }],
          history: [
            {
              assignment_version: 5,
              effective_from: '2026-12-08T00:00:00.000000+10:00',
              effective_to: null,
              allowed_sites: [{ id: '11', name: 'North Ramp', is_primary: true }],
              allowed_work_categories: [{ id: '21', name: 'Admin Duties' }],
            },
            {
              assignment_version: 4,
              effective_from: '2026-12-01T00:00:00.000000+10:00',
              effective_to: '2026-12-08T00:00:00.000000+10:00',
              allowed_sites: v4Sites,
              allowed_work_categories: [{ id: '20', name: 'Flight Hours' }],
            },
          ],
        },
      }],
    });
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity')
      .mockResolvedValueOnce(makeActivity([
        { id: '10', name: 'Main Hangar', is_primary: true },
        { id: '12', name: 'South Dock', is_primary: false },
      ]))
      .mockResolvedValue(makeActivity([{ id: '12', name: 'South Dock', is_primary: true }]));
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 55,
      shift: { id: '627', clocked_in_at: '2026-12-07T08:01:00+10:00', clocked_out_at: '2026-12-07T12:00:00+10:00', worked_seconds: 14_340 },
      attendance: null,
    });

    render(<TimekeepingTeam />);
    await user.click((await screen.findAllByRole('button', { name: 'Record work' }))[0]);
    const dialog = await screen.findByRole('dialog');

    await user.selectOptions(within(dialog).getByLabelText('Worker'), '55');
    await user.type(within(dialog).getByLabelText('Started'), '2026-12-07T08:00');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-07T12:00');
    await user.selectOptions(within(dialog).getByLabelText('Work site'), '10');
    await user.selectOptions(within(dialog).getByLabelText('Work category / job'), '20');
    await user.type(within(dialog).getByLabelText('Reason'), 'Historical retype check');

    // Background refresh removes Site 10 from historical v4 (leaving only Site 12).
    await act(async () => { await vi.advanceTimersByTimeAsync(30_000); });
    expect((within(dialog).getByLabelText('Work site') as HTMLSelectElement).value).toBe('');
    expect(within(dialog).getByTestId('staff-choices-refresh-warning')).toBeTruthy();

    // Clear Started (temporarily blank while retyping), then retype 2026-12-07T08:01 (still v4).
    const startInput = within(dialog).getByLabelText('Started') as HTMLInputElement;
    await user.clear(startInput);
    expect(within(dialog).getByTestId('staff-choices-refresh-warning')).toBeTruthy();
    await user.type(startInput, '2026-12-07T08:01');

    // Warning must stay visible, Site 12 must NOT be auto-selected, and submission stays blocked!
    expect((within(dialog).getByLabelText('Work site') as HTMLSelectElement).value).toBe('');
    expect(within(dialog).getByTestId('staff-choices-refresh-warning')).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    expect(createEntry).not.toHaveBeenCalled();

    // Explicitly re-selecting Site 12 clears warning and submits with historical v4.
    await user.selectOptions(within(dialog).getByLabelText('Work site'), '12');
    expect(within(dialog).queryByTestId('staff-choices-refresh-warning')).toBeNull();
    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    expect(createEntry.mock.calls[0][0]).toMatchObject({
      employee_id: 55,
      site_id: '12',
      work_category_id: '20',
      assignment_version: 4,
    });
  });

  it('validates overlapping breaks, enforces the 10-break limit, and serializes overnight breaks and on-duty meals without fully_relieved', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue({
      ...activity,
      break_types: ['paid_rest', 'unpaid_meal', 'on_duty_meal'],
    });
    const createEntry = vi.spyOn(timekeepingScheduleApi, 'createStaffAssistedEntry').mockResolvedValue({
      saved: true,
      employee_id: 55,
      shift: { id: '630', clocked_in_at: '2026-12-07T22:00:00+10:00', clocked_out_at: '2026-12-08T06:00:00+10:00', worked_seconds: 28_800 },
      attendance: null,
    });

    render(<TimekeepingTeam />);
    await user.click((await screen.findAllByRole('button', { name: 'Record work' }))[0]);
    const dialog = await screen.findByRole('dialog');

    await user.selectOptions(within(dialog).getByLabelText('Worker'), '55');
    await user.type(within(dialog).getByLabelText('Started'), '2026-12-07T22:00');
    await user.type(within(dialog).getByLabelText('Stopped'), '2026-12-08T06:00');
    await user.type(within(dialog).getByLabelText('Reason'), 'Overnight coverage');

    const addBreak = within(dialog).getByRole('button', { name: /Add break/i }) as HTMLButtonElement;
    for (let i = 0; i < 10; i += 1) await user.click(addBreak);
    expect(addBreak.disabled).toBe(true);
    expect(within(dialog).getByText('You can record up to 10 breaks per shift.')).toBeTruthy();

    for (let n = 10; n >= 3; n -= 1) {
      await user.click(within(dialog).getByRole('button', { name: `Remove break ${n}` }));
    }
    expect(addBreak.disabled).toBe(false);

    // Supervisors read the same break names workers see on the phone and the time clock.
    const breakTypeSelect = within(dialog).getByLabelText('Break 1 type') as HTMLSelectElement;
    expect(Array.from(breakTypeSelect.options).map((option) => option.textContent)).toEqual(['Short break', 'Lunch', 'On-duty meal']);

    await user.selectOptions(within(dialog).getByLabelText('Break 1 type'), 'on_duty_meal');
    await user.type(within(dialog).getByLabelText('Break 1 start'), '2026-12-07T23:45');
    await user.type(within(dialog).getByLabelText('Break 1 end'), '2026-12-08T00:15');

    await user.selectOptions(within(dialog).getByLabelText('Break 2 type'), 'paid_rest');
    await user.type(within(dialog).getByLabelText('Break 2 start'), '2026-12-08T00:05');
    await user.type(within(dialog).getByLabelText('Break 2 end'), '2026-12-08T00:20');

    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    expect(within(dialog).getByText('Breaks cannot overlap each other.')).toBeTruthy();
    expect(createEntry).not.toHaveBeenCalled();

    const b2Start = within(dialog).getByLabelText('Break 2 start') as HTMLInputElement;
    const b2End = within(dialog).getByLabelText('Break 2 end') as HTMLInputElement;
    await user.clear(b2Start);
    await user.type(b2Start, '2026-12-08T02:00');
    await user.clear(b2End);
    await user.type(b2End, '2026-12-08T02:15');

    await user.click(within(dialog).getByRole('button', { name: 'Record work' }));
    await waitFor(() => expect(createEntry).toHaveBeenCalledTimes(1));
    expect(createEntry.mock.calls[0][0].breaks).toEqual([
      { break_type: 'on_duty_meal', started_at: '2026-12-07T23:45:00+10:00', ended_at: '2026-12-08T00:15:00+10:00' },
      { break_type: 'paid_rest', started_at: '2026-12-08T02:00:00+10:00', ended_at: '2026-12-08T02:15:00+10:00' },
    ]);
    expect(createEntry.mock.calls[0][0].breaks?.[0]).not.toHaveProperty('fully_relieved');
  });

  it('starts a live break on a working shift with 44px+ controls, reason, and conflict key rotation', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const startBreak = vi.spyOn(timekeepingScheduleApi, 'staffStartBreak')
      .mockRejectedValueOnce(new ApiError('This worker is already on a break.', 409, undefined, { code: 'already_on_break' }))
      .mockResolvedValueOnce({
        action: 'staff_assisted_break_start',
        action_key: 'staff-brk-1',
        saved: true,
        employee_id: 55,
        reason: 'Stepped away for lunch without phone',
        actor_name: 'Rita Reviewer',
        break: {
          id: '701',
          break_type: 'unpaid_meal',
          status: 'active',
          started_at: '2026-12-07T10:00:00+10:00',
          ended_at: null,
          duration_seconds: null,
          fully_relieved: null,
          paid: true,
          qualifying_unpaid_meal: false,
        },
        shift: { id: '501', status: 'on_break', clocked_in_at: '2026-12-07T08:56:00+10:00', clocked_out_at: null, worked_seconds: null },
      });

    render(<TimekeepingTeam />);
    const startBtn = await screen.findByRole('button', { name: 'Start break' });
    expect(startBtn.className).toContain('min-h-11');
    await user.click(startBtn);

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Start break for Ana Cruz')).toBeTruthy();
    await user.selectOptions(within(dialog).getByLabelText('Break type'), 'built_in:unpaid_meal');
    const started = within(dialog).getByLabelText('Break started (Guam time)') as HTMLInputElement;
    await user.clear(started);
    await user.type(started, '2026-12-07T10:00');
    const submit = within(dialog).getByRole('button', { name: 'Start break' }) as HTMLButtonElement;
    expect(submit.disabled).toBe(true);
    await user.type(within(dialog).getByLabelText('Reason'), 'Stepped away for lunch without phone');
    expect(submit.disabled).toBe(false);

    await user.click(submit);
    expect(await within(dialog).findByText(/already on a break/i)).toBeTruthy();

    await user.click(submit);
    await waitFor(() => expect(startBreak).toHaveBeenCalledTimes(2));
    expect(startBreak.mock.calls[1][0]).toMatchObject({
      employee_id: 55,
      shift_id: '501',
      break_type: 'unpaid_meal',
      started_at: '2026-12-07T10:00:00+10:00',
      reason: 'Stepped away for lunch without phone',
    });
    expect(startBreak.mock.calls[1][0].action_key).not.toBe(startBreak.mock.calls[0][0].action_key);
    expect(await screen.findByText(/Started lunch for Ana Cruz at 10:00 AM/)).toBeTruthy();
  });

  it('ends a lunch break with the lunch relief prompt when the company asks, and supports client portal managers', async () => {
    const user = userEvent.setup();
    const withLunch: WhosWorking = {
      ...whosWorking,
      meal_relief_question: true,
      working: [
        whosWorking.working[0],
        {
          ...whosWorking.working[1],
          break_type: 'unpaid_meal',
        },
      ],
    };
    vi.spyOn(clientTimekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(withLunch);
    vi.spyOn(clientTimekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const endBreak = vi.spyOn(clientTimekeepingScheduleApi, 'staffEndBreak').mockResolvedValue({
      action: 'staff_assisted_break_end',
      action_key: 'staff-end-1',
      saved: true,
      employee_id: 77,
      reason: 'Returned from uninterrupted lunch',
      actor_name: 'Clara Manager',
      break: {
        id: '702',
        break_type: 'unpaid_meal',
        status: 'completed',
        started_at: '2026-12-07T10:00:00+10:00',
        ended_at: '2026-12-07T10:35:00+10:00',
        duration_seconds: 2_100,
        fully_relieved: true,
        paid: false,
        qualifying_unpaid_meal: true,
      },
      shift: { id: '502', status: 'working', clocked_in_at: '2026-12-07T09:30:00+10:00', clocked_out_at: null, worked_seconds: null },
    });

    render(<TimekeepingTeam audience="client" />);
    const endBtn = await screen.findByRole('button', { name: 'End break' });
    expect(endBtn.className).toContain('min-h-11');
    await user.click(endBtn);

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('End break for Cora Lim')).toBeTruthy();
    const prompt = within(dialog).getByTestId('lunch-relief-prompt');
    const checkbox = within(prompt).getByRole('checkbox', { name: /Fully relieved of all duty for the entire lunch/i }) as HTMLInputElement;
    // Defaults to unchecked (never auto-unpaid).
    expect(checkbox.checked).toBe(false);
    await user.click(checkbox);
    expect(checkbox.checked).toBe(true);

    const ended = within(dialog).getByLabelText('Break ended (Guam time)') as HTMLInputElement;
    await user.clear(ended);
    await user.type(ended, '2026-12-07T10:35');
    await user.type(within(dialog).getByLabelText('Reason'), 'Returned from uninterrupted lunch');
    await user.click(within(dialog).getByRole('button', { name: 'End break' }));

    await waitFor(() => expect(endBreak).toHaveBeenCalledTimes(1));
    expect(endBreak.mock.calls[0][0]).toMatchObject({
      employee_id: 77,
      shift_id: '502',
      ended_at: '2026-12-07T10:35:00+10:00',
      fully_relieved: true,
      reason: 'Returned from uninterrupted lunch',
    });
    expect(await screen.findByText(/Ended lunch for Cora Lim at 10:35 AM \(unpaid\)/)).toBeTruthy();
  });

  it('omits the lunch relief prompt when ending a paid rest break', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const endBreak = vi.spyOn(timekeepingScheduleApi, 'staffEndBreak').mockResolvedValue({
      action: 'staff_assisted_break_end',
      action_key: 'staff-end-rest',
      saved: true,
      employee_id: 77,
      reason: 'Returned from rest break',
      actor_name: 'Rita Reviewer',
      break: {
        id: '703',
        break_type: 'paid_rest',
        status: 'completed',
        started_at: '2026-12-07T10:00:00+10:00',
        ended_at: '2026-12-07T10:15:00+10:00',
        duration_seconds: 900,
        fully_relieved: null,
        paid: true,
        qualifying_unpaid_meal: false,
      },
      shift: { id: '502', status: 'working', clocked_in_at: '2026-12-07T09:30:00+10:00', clocked_out_at: null, worked_seconds: null },
    });

    render(<TimekeepingTeam />);
    await user.click(await screen.findByRole('button', { name: 'End break' }));

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).queryByTestId('lunch-relief-prompt')).toBeNull();
    const ended = within(dialog).getByLabelText('Break ended (Guam time)') as HTMLInputElement;
    await user.clear(ended);
    await user.type(ended, '2026-12-07T10:15');
    await user.type(within(dialog).getByLabelText('Reason'), 'Returned from rest break');
    await user.click(within(dialog).getByRole('button', { name: 'End break' }));

    await waitFor(() => expect(endBreak).toHaveBeenCalledTimes(1));
    expect(endBreak.mock.calls[0][0]).not.toHaveProperty('fully_relieved');
    expect(await screen.findByText(/Ended short break for Cora Lim at 10:15 AM \(paid\)/)).toBeTruthy();
  });

  it('shows the company lunch rule instead of the relief question when the question is off, and never sends fully_relieved', async () => {
    const user = userEvent.setup();
    const withLunch: WhosWorking = {
      ...whosWorking,
      meal_relief_question: false,
      working: [
        whosWorking.working[0],
        { ...whosWorking.working[1], break_type: 'unpaid_meal' },
      ],
    };
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(withLunch);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const endBreak = vi.spyOn(timekeepingScheduleApi, 'staffEndBreak').mockResolvedValue({
      action: 'staff_assisted_break_end',
      action_key: 'staff-end-lunch-policy',
      saved: true,
      employee_id: 77,
      reason: 'Back from lunch',
      actor_name: 'Rita Reviewer',
      break: {
        id: '704',
        break_type: 'unpaid_meal',
        status: 'completed',
        started_at: '2026-12-07T10:00:00+10:00',
        ended_at: '2026-12-07T10:45:00+10:00',
        duration_seconds: 2700,
        fully_relieved: true,
        paid: false,
        qualifying_unpaid_meal: true,
      },
      shift: { id: '502', status: 'working', clocked_in_at: '2026-12-07T09:30:00+10:00', clocked_out_at: null, worked_seconds: null },
    });

    render(<TimekeepingTeam />);
    await user.click(await screen.findByRole('button', { name: 'End break' }));

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).queryByTestId('lunch-relief-prompt')).toBeNull();
    const note = within(dialog).getByTestId('lunch-policy-note').textContent ?? '';
    // A lunch of any length is unpaid; no minimum is quoted.
    expect(note).toContain('a lunch of any length is recorded unpaid');
    expect(note).not.toContain('minimum');
    expect(note).toContain('A long lunch stays paid until a manager reviews it.');
    const ended = within(dialog).getByLabelText('Break ended (Guam time)') as HTMLInputElement;
    await user.clear(ended);
    await user.type(ended, '2026-12-07T10:45');
    await user.type(within(dialog).getByLabelText('Reason'), 'Back from lunch');
    await user.click(within(dialog).getByRole('button', { name: 'End break' }));

    await waitFor(() => expect(endBreak).toHaveBeenCalledTimes(1));
    expect(endBreak.mock.calls[0][0]).not.toHaveProperty('fully_relieved');
  });

  it('hides Start break when break_types is explicitly empty while keeping End break available for an already-open break', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue({
      ...whosWorking,
      break_types: [],
    });
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue({
      ...activity,
      break_types: [],
    });
    const endBreak = vi.spyOn(timekeepingScheduleApi, 'staffEndBreak').mockResolvedValue({
      action: 'staff_assisted_break_end',
      action_key: 'staff-end-empty-types',
      saved: true,
      employee_id: 77,
      reason: 'Ended existing break',
      actor_name: 'Rita Reviewer',
      break: {
        id: '704',
        break_type: 'paid_rest',
        status: 'completed',
        started_at: '2026-12-07T10:00:00+10:00',
        ended_at: '2026-12-07T10:12:00+10:00',
        duration_seconds: 720,
        fully_relieved: null,
        paid: true,
        qualifying_unpaid_meal: false,
      },
      shift: { id: '502', status: 'working', clocked_in_at: '2026-12-07T09:30:00+10:00', clocked_out_at: null, worked_seconds: null },
    });

    render(<TimekeepingTeam />);
    const endBtn = await screen.findByRole('button', { name: 'End break' });
    expect(screen.queryByRole('button', { name: 'Start break' })).toBeNull();
    await user.click(endBtn);
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Reason'), 'Ended existing break');
    await user.click(within(dialog).getByRole('button', { name: 'End break' }));
    await waitFor(() => expect(endBreak).toHaveBeenCalledTimes(1));
  });

  it('omits started_at and ended_at when the default live time is left untouched so seconds are never rounded down to :00', async () => {
    const user = userEvent.setup();
    const withLunch: WhosWorking = {
      ...whosWorking,
      meal_relief_question: true,
      working: [
        whosWorking.working[0],
        { ...whosWorking.working[1], break_type: 'unpaid_meal' },
      ],
    };
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(withLunch);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const startBreak = vi.spyOn(timekeepingScheduleApi, 'staffStartBreak').mockResolvedValue({
      action: 'staff_assisted_break_start',
      action_key: 'staff-live-start',
      saved: true,
      employee_id: 55,
      reason: 'Live break right after clock-in',
      actor_name: 'Rita Reviewer',
      break: {
        id: '705',
        break_type: 'paid_rest',
        status: 'active',
        started_at: '2026-12-07T10:05:42+10:00',
        ended_at: null,
        duration_seconds: null,
        fully_relieved: null,
        paid: true,
        qualifying_unpaid_meal: false,
      },
      shift: { id: '501', status: 'on_break', clocked_in_at: '2026-12-07T10:05:35+10:00', clocked_out_at: null, worked_seconds: null },
    });
    const endBreak = vi.spyOn(timekeepingScheduleApi, 'staffEndBreak').mockResolvedValue({
      action: 'staff_assisted_break_end',
      action_key: 'staff-live-end',
      saved: true,
      employee_id: 77,
      reason: 'Live lunch end',
      actor_name: 'Rita Reviewer',
      break: {
        id: '706',
        break_type: 'unpaid_meal',
        status: 'completed',
        started_at: '2026-12-07T10:00:00+10:00',
        ended_at: '2026-12-07T10:35:22+10:00',
        duration_seconds: 2122,
        fully_relieved: false,
        paid: true,
        qualifying_unpaid_meal: false,
      },
      shift: { id: '502', status: 'working', clocked_in_at: '2026-12-07T09:30:00+10:00', clocked_out_at: null, worked_seconds: null },
    });

    render(<TimekeepingTeam />);

    // Start break without editing the default time input -> started_at omitted (server uses exact now)
    await user.click(await screen.findByRole('button', { name: 'Start break' }));
    let dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Reason'), 'Live break right after clock-in');
    await user.click(within(dialog).getByRole('button', { name: 'Start break' }));
    await waitFor(() => expect(startBreak).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(startBreak.mock.calls[0][0]).not.toHaveProperty('started_at');

    // End lunch without editing the default time input -> ended_at omitted, and open-lunch helper avoids promising a specific minute number
    await user.click(await screen.findByRole('button', { name: 'End break' }));
    dialog = await screen.findByRole('dialog');
    const prompt = within(dialog).getByTestId('lunch-relief-prompt');
    expect(prompt.textContent).toContain('relieved of all duty for the whole lunch');
    expect(prompt.textContent).not.toContain('45 min');
    await user.type(within(dialog).getByLabelText('Reason'), 'Live lunch end');
    await user.click(within(dialog).getByRole('button', { name: 'End break' }));
    await waitFor(() => expect(endBreak).toHaveBeenCalledTimes(1));
    expect(endBreak.mock.calls[0][0]).not.toHaveProperty('ended_at');
  });

  function mockStaffStart() {
    return vi.spyOn(timekeepingScheduleApi, 'staffStartBreak').mockResolvedValue({
      action: 'staff_assisted_break_start',
      action_key: 'staff-start-option',
      saved: true,
      employee_id: 55,
      reason: 'Dinner',
      actor_name: 'Rita Reviewer',
      break: {
        id: '707',
        break_type: 'unpaid_meal',
        status: 'active',
        started_at: '2026-12-07T10:05:42+10:00',
        ended_at: null,
        duration_seconds: null,
        fully_relieved: null,
        paid: false,
        qualifying_unpaid_meal: false,
      },
      shift: { id: '501', status: 'on_break', clocked_in_at: '2026-12-07T10:05:35+10:00', clocked_out_at: null, worked_seconds: null },
    });
  }

  it('offers each configured break and sends the chosen company break type when a manager starts a break', async () => {
    const user = userEvent.setup();
    const breakOptions: WhosWorking['break_options'] = [
      { id: '21', company_break_type_id: '21', built_in_key: 'unpaid_meal', name: 'Lunch', kind: 'unpaid_meal', paid: false, expected_minutes: 30 },
      { id: '22', company_break_type_id: '22', built_in_key: null, name: 'Dinner', kind: 'unpaid_meal', paid: false, expected_minutes: 60 },
      { id: '23', company_break_type_id: '23', built_in_key: null, name: 'Coffee', kind: 'paid_rest', paid: true, expected_minutes: 10 },
    ];
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue({ ...whosWorking, break_types: ['paid_rest', 'unpaid_meal'], break_options: breakOptions });
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue(activity);
    const startBreak = mockStaffStart();

    render(<TimekeepingTeam />);
    await user.click(await screen.findByRole('button', { name: 'Start break' }));
    const dialog = await screen.findByRole('dialog');
    const select = within(dialog).getByLabelText('Break type') as HTMLSelectElement;
    expect(Array.from(select.options).map((option) => option.textContent)).toEqual([
      'Lunch (30 min, unpaid)',
      'Dinner (60 min, unpaid)',
      'Coffee (10 min, paid)',
    ]);
    expect(select.value).toBe('23');
    await user.selectOptions(select, '22');
    await user.type(within(dialog).getByLabelText('Reason'), 'Dinner');
    await user.click(within(dialog).getByRole('button', { name: 'Start break' }));
    await waitFor(() => expect(startBreak).toHaveBeenCalledTimes(1));
    expect(startBreak.mock.calls[0][0]).toMatchObject({ break_type: 'unpaid_meal', company_break_type_id: '22' });
  });

  it('falls back to built-in kinds without a company break type when break_options is absent', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue({ ...whosWorking, break_types: ['paid_rest', 'unpaid_meal'], break_options: undefined });
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue({ ...activity, break_options: undefined });
    const startBreak = mockStaffStart();

    render(<TimekeepingTeam />);
    await user.click(await screen.findByRole('button', { name: 'Start break' }));
    const dialog = await screen.findByRole('dialog');
    const select = within(dialog).getByLabelText('Break type') as HTMLSelectElement;
    expect(Array.from(select.options).map((option) => option.value)).toEqual(['built_in:paid_rest', 'built_in:unpaid_meal']);
    expect(Array.from(select.options).map((option) => option.textContent)).toEqual(['Short break (paid)', 'Lunch (unpaid)']);
    await user.selectOptions(select, 'built_in:unpaid_meal');
    await user.type(within(dialog).getByLabelText('Reason'), 'Lunch');
    await user.click(within(dialog).getByRole('button', { name: 'Start break' }));
    await waitFor(() => expect(startBreak).toHaveBeenCalledTimes(1));
    expect(startBreak.mock.calls[0][0]).toMatchObject({ break_type: 'unpaid_meal' });
    expect(startBreak.mock.calls[0][0]).not.toHaveProperty('company_break_type_id');
  });
});

describe('TimekeepingTeam short-lunch note', () => {
  it("shows the server's short-lunch note on the worker's row with a way to the review that marks it paid", async () => {
    vi.spyOn(timekeepingScheduleApi, 'getWhosWorking').mockResolvedValue(whosWorking);
    vi.spyOn(timekeepingScheduleApi, 'getActivity').mockResolvedValue({
      ...activity,
      workers: [
        { ...activity.workers[0], short_lunches: [{ break_id: '91', shift_id: '406', work_date: '2026-12-07', label: 'Lunch',
          started_at: '2026-12-07T02:00:00Z', ended_at: '2026-12-07T02:12:00Z', duration_seconds: 720 }] },
        activity.workers[1],
      ],
    });

    render(
      <MemoryRouter initialEntries={['/companies/7/timekeeping-team']}>
        <Routes><Route path="/companies/:companyId/timekeeping-team" element={<TimekeepingTeam />} /></Routes>
      </MemoryRouter>,
    );
    const note = await screen.findByTestId('short-lunch-note');
    expect(note.textContent).toBe("Mon, Dec 7 · Short lunch: 12 minutes. It's unpaid. If they kept working or it was just a quick break, mark it paid.Open shift review");
    expect(within(note).getByRole('link', { name: /^Open shift review for .+, Mon, Dec 7$/ }).getAttribute('href')).toBe('/companies/7/timekeeping-review');
    expect(screen.getAllByTestId('short-lunch-note')).toHaveLength(1);
  });
});
