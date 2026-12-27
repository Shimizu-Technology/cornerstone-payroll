// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import TimekeepingToday from './TimekeepingToday';
import { ApiError } from '@/services/api';
import type { TimekeepingTodayApi, TimekeepingTodayPayload } from '@/services/timekeeping-today';
import type { ClockOutApi } from '@/services/timekeeping-supervisor-clock-out';

function payload(): TimekeepingTodayPayload {
  return {
    company_id: 14,
    scope: 'supervisor',
    timezone: 'Pacific/Guam',
    as_of: '2026-12-17T10:00:00+10:00',
    work_date: '2026-12-17',
    review_groups_assigned: true,
    attention_count: 0,
    attention_items: [],
    categories: [],
    whos_working: {
      company_id: 14,
      timezone: 'Pacific/Guam',
      as_of: '2026-12-17T10:00:00+10:00',
      work_date: '2026-12-17',
      review_groups_assigned: true,
      working: [
        {
          employee_id: 101, full_name: 'Riley Tan', shift_id: '501', status: 'working', clocked_in_at: '2026-12-16T13:00:00+10:00',
          elapsed_seconds: 75600, worked_seconds_so_far: 75600, on_break_since: null, break_elapsed_seconds: null, break_type: null,
          work_category_id: null, work_category_name: null, site_name: 'Harbor Kitchen', stale: true, stale_reason: 'overdue_auto_close', attendance: null,
        },
      ],
      scheduled_not_clocked_in: [],
      summary: { total_clocked_in: 1, working_count: 1, on_break_count: 0, stale_count: 1, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
    },
  } as TimekeepingTodayPayload;
}

function onLunch(base = payload()): TimekeepingTodayPayload {
  const row = base.whos_working.working[0];
  return {
    ...base,
    whos_working: {
      ...base.whos_working,
      long_break_limits: { unpaid_meal: 5400, paid_rest: 1800, on_duty_meal: 5400 },
      meal_relief_question: false,
      working: [{ ...row, status: 'on_break', on_break_since: '2026-12-16T16:00:00+10:00', break_type: 'unpaid_meal', break_type_label: 'Lunch' }],
    },
  } as TimekeepingTodayPayload;
}

function renderToday(clockOut: ClockOutApi, audience: 'staff' | 'supervisor' = 'supervisor', data: TimekeepingTodayPayload = payload()) {
  const todayApi: TimekeepingTodayApi = {
    getToday: vi.fn().mockResolvedValue(data),
    getWhosWorking: vi.fn().mockResolvedValue(data.whos_working),
  };
  render(
    <MemoryRouter>
      <TimekeepingToday audience={audience} todayApi={todayApi} clockOut={audience === 'supervisor' ? clockOut : undefined} />
    </MemoryRouter>,
  );
  return todayApi;
}

async function fillAndSubmit(time: string, reason: string) {
  const dialog = await screen.findByRole('dialog', { name: 'Clock out Riley Tan' });
  fireEvent.change(within(dialog).getByLabelText('Stopped working (Guam time)'), { target: { value: time } });
  fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: reason } });
  fireEvent.click(within(dialog).getByRole('button', { name: 'Clock out' }));
  return dialog;
}

describe("Who's working: a supervisor clocks out someone who forgot", () => {
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it('opens from the name, sends the time and reason, and says it saved', async () => {
    const clockOut = vi.fn<ClockOutApi>().mockResolvedValue({
      action: 'staff_assisted_clock_out', saved: true, employee_id: 101, reason: 'Forgot, left at 5', corrected: true,
      shift: { id: '501', status: 'completed', clocked_in_at: '2026-12-16T13:00:00+10:00', clocked_out_at: '2026-12-16T17:00:00+10:00', worked_seconds: 14400 },
    });
    renderToday(clockOut);

    fireEvent.click(await screen.findByRole('button', { name: 'Riley Tan: clock out' }));
    const dialog = await screen.findByRole('dialog', { name: 'Clock out Riley Tan' });
    expect(within(dialog).getByText(/Clocked in at Dec 16, 1:00 PM/)).toBeTruthy();
    // Nothing is filled in for them: the button waits for both the time and a reason.
    const submit = within(dialog).getByRole('button', { name: 'Clock out' });
    expect(submit.hasAttribute('disabled')).toBe(true);
    fireEvent.change(within(dialog).getByLabelText('Stopped working (Guam time)'), { target: { value: '2026-12-16T17:00' } });
    expect(submit.hasAttribute('disabled')).toBe(true);
    fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: 'Forgot' } });
    expect(submit.hasAttribute('disabled')).toBe(false);
    fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: '  ' } });
    expect(submit.hasAttribute('disabled')).toBe(true);

    await fillAndSubmit('2026-12-16T17:00', 'Forgot, left at 5');
    await waitFor(() => expect(clockOut).toHaveBeenCalledTimes(1));
    expect(clockOut.mock.calls[0][0]).toMatchObject({
      employee_id: 101, shift_id: '501', clocked_out_at: '2026-12-16T17:00:00+10:00', reason: 'Forgot, left at 5',
    });
    expect(clockOut.mock.calls[0][0].action_key).toMatch(/^supervisor-out-/);
    expect(await screen.findByText(/Clocked Riley Tan out at Dec 16, 5:00 PM/)).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('says what happens to a lunch still open, by the company’s own limit', async () => {
    renderToday(vi.fn<ClockOutApi>(), 'supervisor', onLunch());
    fireEvent.click(await screen.findByRole('button', { name: 'Riley Tan: clock out' }));
    const dialog = await screen.findByRole('dialog', { name: 'Clock out Riley Tan' });
    const time = within(dialog).getByLabelText('Stopped working (Guam time)');
    fireEvent.change(time, { target: { value: '2026-12-16T17:00' } });
    expect(within(dialog).getByTestId('clock-out-break-note').textContent).toBe('Their lunch wasn’t ended. It ends at the same time and isn’t paid.');
    fireEvent.change(time, { target: { value: '2026-12-16T18:00' } });
    expect(within(dialog).getByTestId('clock-out-break-note').textContent)
      .toBe('Their lunch wasn’t ended. It ends at the same time. At 2\u00a0h it’s over the company’s 1\u00a0h 30\u00a0min limit, so it stays paid until a reviewer checks it in Review shifts.');
  });

  it('sends one clock-out for a double Enter', async () => {
    let answer: (value: Awaited<ReturnType<ClockOutApi>>) => void = () => {};
    const clockOut = vi.fn<ClockOutApi>().mockReturnValue(new Promise((resolve) => { answer = resolve; }));
    renderToday(clockOut);
    fireEvent.click(await screen.findByRole('button', { name: 'Riley Tan: clock out' }));
    const dialog = await screen.findByRole('dialog', { name: 'Clock out Riley Tan' });
    fireEvent.change(within(dialog).getByLabelText('Stopped working (Guam time)'), { target: { value: '2026-12-16T17:00' } });
    fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: 'Forgot' } });
    const form = within(dialog).getByLabelText('Reason').closest('form')!;
    fireEvent.submit(form);
    fireEvent.submit(form);
    await waitFor(() => expect(clockOut).toHaveBeenCalledTimes(1));
    answer({
      action: 'staff_assisted_clock_out', saved: true, employee_id: 101, reason: 'Forgot', corrected: true,
      shift: { id: '501', status: 'completed', clocked_in_at: '2026-12-16T13:00:00+10:00', clocked_out_at: '2026-12-16T17:00:00+10:00', worked_seconds: 14400 },
    });
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(clockOut).toHaveBeenCalledTimes(1);
  });

  it('refuses a time before the clock-in without asking the server', async () => {
    const clockOut = vi.fn<ClockOutApi>();
    renderToday(clockOut);
    fireEvent.click((await screen.findAllByRole('button', { name: 'Clock out' }))[0]);
    const dialog = await fillAndSubmit('2026-12-16T12:00', 'Left early');
    expect(await within(dialog).findByText('Enter a time after they clocked in at Dec 16, 1:00 PM.')).toBeTruthy();
    expect(clockOut).not.toHaveBeenCalled();
  });

  it("shows the server's plain refusal and keeps the dialog open", async () => {
    const message = 'The payroll for Dec 7 to Dec 20, 2026 is approved, so this shift can\'t be clocked out here. Ask whoever runs your payroll to fix this time.';
    const clockOut = vi.fn<ClockOutApi>()
      .mockRejectedValueOnce(new ApiError(message, 409, undefined, { code: 'payroll_finished', error: message }))
      .mockRejectedValueOnce(new ApiError('This shift was already clocked out. Refresh to see it.', 409, undefined, { code: 'shift_not_active' }));
    renderToday(clockOut);
    fireEvent.click(await screen.findByRole('button', { name: 'Riley Tan: clock out' }));
    const dialog = await fillAndSubmit('2026-12-16T17:00', 'Forgot');
    expect(await within(dialog).findByText(message)).toBeTruthy();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Clock out' }));
    expect(await within(dialog).findByText('This shift was already clocked out. Refresh to see it.')).toBeTruthy();
    // A refused try saved nothing, so the next one is a new request.
    expect(clockOut.mock.calls[0][0].action_key).not.toBe(clockOut.mock.calls[1][0].action_key);
  });

  it('offers nothing on the staff Today page, which keeps its Team page buttons', async () => {
    renderToday(vi.fn<ClockOutApi>(), 'staff');
    expect(await screen.findByText('Riley Tan')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Riley Tan: clock out' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Clock out' })).toBeNull();
  });
});
