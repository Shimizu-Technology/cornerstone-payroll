// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { timekeepingScheduleApi, type ScheduleBoard } from '@/services/timekeeping-schedule';
import TimekeepingSchedule from './TimekeepingSchedule';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

const days = ['2026-12-06', '2026-12-07', '2026-12-08', '2026-12-09', '2026-12-10', '2026-12-11', '2026-12-12'];

function boardFixture(overrides: Partial<ScheduleBoard> = {}): ScheduleBoard {
  return {
    company_id: 7,
    timezone: 'Pacific/Guam',
    week_start: '2026-12-06',
    week_end: '2026-12-12',
    previous_week_start: '2026-11-29',
    next_week_start: '2026-12-13',
    today: '2026-12-07',
    workweek_starts_on_weekday: 0,
    days,
    presets: [
      { id: 3, name: 'Day shift', start_time_minutes: 540, end_time_minutes: 1020, crosses_midnight: false, early_clock_in_minutes: 5, status: 'active', archived_at: null },
    ],
    workers: [
      {
        employee_id: 55,
        full_name: 'Ana Cruz',
        status: 'active',
        flexible_hours: false,
        shifts: [
          { id: 901, employee_id: 55, work_date: '2026-12-07', starts_at: '2026-12-07T09:00:00+10:00', ends_at: '2026-12-07T17:00:00+10:00', early_clock_in_minutes: 5, preset_id: 3, preset_name: 'Day shift', status: 'scheduled', worked: true, cleared_at: null, clear_reason: null },
          { id: 902, employee_id: 55, work_date: '2026-12-08', starts_at: '2026-12-08T09:00:00+10:00', ends_at: '2026-12-08T17:00:00+10:00', early_clock_in_minutes: 5, preset_id: 3, preset_name: 'Day shift', status: 'scheduled', worked: false, cleared_at: null, clear_reason: null },
        ],
      },
      { employee_id: 66, full_name: 'Ben Santos', status: 'active', flexible_hours: true, shifts: [] },
    ],
    summary: { scheduled_count: 2, scheduled_seconds: 57_600, worked_count: 1, clearable_shift_ids: [902] },
    ...overrides,
  };
}

describe('TimekeepingSchedule weekly board', () => {
  it('shows the Guam week grid, worked shifts and moves between weeks', async () => {
    const user = userEvent.setup();
    const getBoard = vi.spyOn(timekeepingScheduleApi, 'getBoard').mockResolvedValue(boardFixture());

    render(<TimekeepingSchedule />);

    const table = await screen.findByRole('table', { name: 'Scheduled shifts by worker and day' });
    const anaRow = within(table).getByRole('row', { name: /Ana Cruz/ });
    expect(within(anaRow).getAllByText('9:00 AM – 5:00 PM')).toHaveLength(2);
    expect(within(anaRow).getByText('Worked')).toBeTruthy();
    expect(within(anaRow).getAllByRole('button', { name: 'Clear shift' })).toHaveLength(1);
    expect(within(table).getByText('Mon, Dec 7 (today)')).toBeTruthy();
    expect(within(table).getByText('Flexible hours')).toBeTruthy();
    expect(screen.getByText('2 shifts · 16 h scheduled · 1 with recorded work')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Next week' }));
    await waitFor(() => expect(getBoard).toHaveBeenLastCalledWith('2026-12-13'));
  });

  it('adds a preset and bulk-schedules selected workers and days from it', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getBoard').mockResolvedValue(boardFixture());
    const createPreset = vi.spyOn(timekeepingScheduleApi, 'createPreset').mockResolvedValue({ preset: boardFixture().presets[0] });
    const createShifts = vi.spyOn(timekeepingScheduleApi, 'createShifts').mockResolvedValue({ scheduled_shifts: [] });

    render(<TimekeepingSchedule />);
    await screen.findByText('Shift presets');

    await user.type(screen.getByLabelText('Preset name'), 'Opening');
    await user.clear(screen.getByLabelText('Starts'));
    await user.type(screen.getByLabelText('Starts'), '07:00');
    await user.clear(screen.getByLabelText('Early clock-in window (minutes)'));
    await user.type(screen.getByLabelText('Early clock-in window (minutes)'), '15');
    await user.click(screen.getByRole('button', { name: 'Add preset' }));
    await waitFor(() => expect(createPreset).toHaveBeenCalledWith({
      name: 'Opening', start_time_minutes: 420, end_time_minutes: 1020, crosses_midnight: false, early_clock_in_minutes: 15,
    }));

    await user.selectOptions(screen.getByLabelText('Preset'), '3');
    await user.click(screen.getByRole('checkbox', { name: 'Wed, Dec 9' }));
    await user.click(screen.getByRole('checkbox', { name: 'Tue, Dec 8' }));
    await user.click(screen.getByRole('checkbox', { name: 'Ben Santos' }));
    await user.click(screen.getByRole('button', { name: 'Schedule 2 shifts' }));
    await waitFor(() => expect(createShifts).toHaveBeenCalledWith({ preset_id: 3, employee_ids: [66], work_dates: ['2026-12-08', '2026-12-09'] }));
    expect(await screen.findByText('Scheduled 2 shifts.')).toBeTruthy();
  });

  it('clears a test week only after confirming the count and a reason, keeping worked shifts', async () => {
    const user = userEvent.setup();
    const getBoard = vi.spyOn(timekeepingScheduleApi, 'getBoard').mockResolvedValue(boardFixture());
    const clearWeek = vi.spyOn(timekeepingScheduleApi, 'clearWeek')
      .mockRejectedValueOnce(new ApiError('The week changed since you reviewed it. Review the shifts again before clearing.', 409, undefined, { code: 'clear_week_changed' }))
      .mockResolvedValueOnce({ cleared_count: 1, kept_worked_count: 1 });

    render(<TimekeepingSchedule />);
    await user.click(await screen.findByRole('button', { name: 'Clear week' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/1 shift without recorded work will be cleared\. 1 shift has recorded work and will stay\./)).toBeTruthy();
    const confirm = within(dialog).getByRole('button', { name: 'Clear 1 shift' }) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);

    await user.type(within(dialog).getByLabelText('Reason'), 'Test week');
    await user.click(confirm);
    // The error stays inside the open dialog, and the typed reason is kept.
    expect(await within(dialog).findByText('The week changed since you reviewed it. Review the shifts again before clearing.')).toBeTruthy();
    expect(screen.getByRole('dialog')).toBeTruthy();
    expect((within(dialog).getByLabelText('Reason') as HTMLInputElement).value).toBe('Test week');
    expect(clearWeek).toHaveBeenCalledWith({
      week_start: '2026-12-06',
      reason: 'Test week',
      expected_count: 1,
      expected_clearable_shift_ids: [902],
    });
    expect(getBoard.mock.calls.length).toBeGreaterThanOrEqual(2);

    await user.click(within(dialog).getByRole('button', { name: 'Clear 1 shift' }));
    expect(await screen.findByText('Cleared 1 shift. Kept 1 with recorded work.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('sends refreshed clearable shift IDs when shift A is replaced by shift B before confirming clear_week', async () => {
    const user = userEvent.setup();
    const replacedBoard = boardFixture({
      workers: [
        {
          employee_id: 55,
          full_name: 'Ana Cruz',
          status: 'active',
          flexible_hours: false,
          shifts: [
            { id: 901, employee_id: 55, work_date: '2026-12-07', starts_at: '2026-12-07T09:00:00+10:00', ends_at: '2026-12-07T17:00:00+10:00', early_clock_in_minutes: 5, preset_id: 3, preset_name: 'Day shift', status: 'scheduled', worked: true, cleared_at: null, clear_reason: null },
          ],
        },
        {
          employee_id: 66,
          full_name: 'Ben Santos',
          status: 'active',
          flexible_hours: true,
          shifts: [
            { id: 903, employee_id: 66, work_date: '2026-12-08', starts_at: '2026-12-08T09:00:00+10:00', ends_at: '2026-12-08T17:00:00+10:00', early_clock_in_minutes: 5, preset_id: 3, preset_name: 'Day shift', status: 'scheduled', worked: false, cleared_at: null, clear_reason: null },
          ],
        },
      ],
      summary: { scheduled_count: 2, scheduled_seconds: 57_600, worked_count: 1, clearable_shift_ids: [903] },
    });
    vi.spyOn(timekeepingScheduleApi, 'getBoard')
      .mockResolvedValueOnce(boardFixture())
      .mockResolvedValue(replacedBoard);
    const clearWeek = vi.spyOn(timekeepingScheduleApi, 'clearWeek')
      .mockRejectedValueOnce(new ApiError('The week changed since you reviewed it. Review the shifts again before clearing.', 409, undefined, { code: 'clear_week_changed', clearable_shift_ids: [903] }))
      .mockResolvedValueOnce({ cleared_count: 1, kept_worked_count: 1 });

    render(<TimekeepingSchedule />);
    await user.click(await screen.findByRole('button', { name: 'Clear week' }));
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Reason'), 'Reset week');
    await user.click(within(dialog).getByRole('button', { name: 'Clear 1 shift' }));

    expect(await within(dialog).findByText('The week changed since you reviewed it. Review the shifts again before clearing.')).toBeTruthy();
    expect(clearWeek).toHaveBeenNthCalledWith(1, {
      week_start: '2026-12-06',
      reason: 'Reset week',
      expected_count: 1,
      expected_clearable_shift_ids: [902],
    });

    await user.click(within(dialog).getByRole('button', { name: 'Clear 1 shift' }));
    await waitFor(() => expect(clearWeek).toHaveBeenNthCalledWith(2, {
      week_start: '2026-12-06',
      reason: 'Reset week',
      expected_count: 1,
      expected_clearable_shift_ids: [903],
    }));
  });

  it('clears one unworked shift with a reason', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getBoard').mockResolvedValue(boardFixture());
    const clearShift = vi.spyOn(timekeepingScheduleApi, 'clearShift').mockResolvedValue({ scheduled_shift: boardFixture().workers[0].shifts[1] });

    render(<TimekeepingSchedule />);
    await user.click(await screen.findByRole('button', { name: 'Clear shift' }));
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Reason'), 'Swapped days');
    await user.click(within(dialog).getByRole('button', { name: 'Clear shift' }));
    await waitFor(() => expect(clearShift).toHaveBeenCalledWith(902, 'Swapped days'));
    // The opener is gone with the shift, so focus lands on the status banner.
    const status = await screen.findByText("Cleared Ana Cruz's shift.");
    await waitFor(() => expect(status.parentElement?.contains(document.activeElement) || document.activeElement === status.parentElement).toBe(true));
  });

  it('keeps a failed Clear shift error inside its dialog', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getBoard').mockResolvedValue(boardFixture());
    vi.spyOn(timekeepingScheduleApi, 'clearShift').mockRejectedValue(
      new ApiError('This shift has recorded work and cannot be cleared. Correct the worked time in review instead.', 409, undefined, { code: 'scheduled_shift_has_work' }),
    );

    render(<TimekeepingSchedule />);
    await user.click(await screen.findByRole('button', { name: 'Clear shift' }));
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Reason'), 'Swapped days');
    await user.click(within(dialog).getByRole('button', { name: 'Clear shift' }));
    expect(await within(dialog).findByText(/has recorded work and cannot be cleared/)).toBeTruthy();
    expect(screen.getByRole('dialog')).toBeTruthy();
  });

  it('lists each overlapping worker and day next to the Schedule button when a bulk schedule conflicts', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getBoard').mockResolvedValue(boardFixture());
    vi.spyOn(timekeepingScheduleApi, 'createShifts').mockRejectedValue(new ApiError(
      'Some workers already have a shift at that time. Clear or change those shifts first.', 409, undefined,
      { code: 'scheduled_shift_overlap', conflicts: [{ employee_id: 55, full_name: 'Ana Cruz', work_date: '2026-12-08', existing_scheduled_shift_id: 902 }] },
    ));

    render(<TimekeepingSchedule />);
    await screen.findByText('Shift presets');
    const submit = screen.getByRole('button', { name: /Schedule\s+shifts/ });
    expect(screen.getByText('Choose a preset.')).toBeTruthy();
    await user.selectOptions(screen.getByLabelText('Preset'), '3');
    await user.click(screen.getByRole('checkbox', { name: 'Tue, Dec 8' }));
    await user.click(screen.getByRole('checkbox', { name: 'Ana Cruz' }));
    await user.click(screen.getByRole('button', { name: 'Schedule 1 shift' }));

    const alert = await screen.findByText(/Some workers already have a shift at that time/);
    expect(within(alert).getByText('Ana Cruz, Tue, Dec 8')).toBeTruthy();
    // Shown in the scheduling form, right after its submit button.
    expect(submit.parentElement?.contains(alert)).toBe(true);
  });

  it('edits a preset inline and archives one only after confirming', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingScheduleApi, 'getBoard').mockResolvedValue(boardFixture());
    const updatePreset = vi.spyOn(timekeepingScheduleApi, 'updatePreset').mockResolvedValue({ preset: boardFixture().presets[0] });
    const archivePreset = vi.spyOn(timekeepingScheduleApi, 'archivePreset').mockResolvedValue({ preset: { ...boardFixture().presets[0], status: 'archived', archived_at: '2026-12-07T00:00:00Z' } });

    render(<TimekeepingSchedule />);
    await user.click(await screen.findByRole('button', { name: 'Edit Day shift' }));
    expect(screen.getByText('Editing Day shift')).toBeTruthy();
    expect((screen.getByLabelText('Starts') as HTMLInputElement).value).toBe('09:00');
    await user.clear(screen.getByLabelText('Preset name'));
    await user.type(screen.getByLabelText('Preset name'), 'Early day');
    await user.clear(screen.getByLabelText('Starts'));
    await user.type(screen.getByLabelText('Starts'), '08:00');
    await user.click(screen.getByRole('button', { name: 'Save preset' }));
    await waitFor(() => expect(updatePreset).toHaveBeenCalledWith(3, {
      name: 'Early day', start_time_minutes: 480, end_time_minutes: 1020, crosses_midnight: false, early_clock_in_minutes: 5,
    }));
    expect(await screen.findByText('Saved Early day. Shifts already scheduled keep their times.')).toBeTruthy();

    // An overnight preset must end earlier on the clock than it starts.
    await user.click(screen.getByRole('checkbox', { name: 'Ends after midnight' }));
    await user.type(screen.getByLabelText('Preset name'), 'Broken');
    expect((screen.getByRole('button', { name: 'Add preset' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText('A shift that ends after midnight must end earlier on the clock than it starts.')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Archive Day shift' }));
    const dialog = await screen.findByRole('dialog');
    expect(archivePreset).not.toHaveBeenCalled();
    await user.click(within(dialog).getByRole('button', { name: 'Keep preset' }));
    expect(archivePreset).not.toHaveBeenCalled();

    await user.click(screen.getByRole('button', { name: 'Archive Day shift' }));
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Archive preset' }));
    await waitFor(() => expect(archivePreset).toHaveBeenCalledWith(3));
    expect(await screen.findByText('Archived Day shift.')).toBeTruthy();
  });

  it('explains a switched-off Phone clock', async () => {
    vi.spyOn(timekeepingScheduleApi, 'getBoard').mockRejectedValue(new ApiError('Not found', 404));
    render(<TimekeepingSchedule />);
    expect(await screen.findByText(/Time tracking isn't turned on for this company yet/)).toBeTruthy();
  });
});
