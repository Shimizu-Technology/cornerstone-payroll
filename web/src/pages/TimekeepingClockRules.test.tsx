// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { timekeepingClockRulesApi, type TimekeepingClockRules as ClockRulesPayload } from '@/services/timekeeping-clock-rules';
import TimekeepingClockRules from './TimekeepingClockRules';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

const limits = {
  max_early_clock_in_minutes: 120,
  max_daily_alert_minutes: 1440,
  max_weekly_alert_minutes: 10080,
  max_auto_approve_minutes: 1440,
  default_auto_approve_minutes: 480,
};
const unsaved: ClockRulesPayload = {
  early_clock_in_minutes: null,
  schedule_required: false,
  daily_alert_minutes: null,
  weekly_alert_minutes: null,
  auto_approve_ordinary_shifts: false,
  auto_approve_max_minutes: null,
  lock_version: 0,
  saved: false,
  updated_at: null,
  updated_by_name: null,
  limits,
};

describe('TimekeepingClockRules', () => {
  it('starts with every rule off and saves all rules including ordinary-shift auto-approval with the loaded version', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingClockRulesApi, 'get').mockResolvedValue(unsaved);
    const update = vi.spyOn(timekeepingClockRulesApi, 'update').mockResolvedValue({
      ...unsaved,
      early_clock_in_minutes: 15,
      schedule_required: true,
      daily_alert_minutes: 480,
      weekly_alert_minutes: 2250,
      auto_approve_ordinary_shifts: true,
      auto_approve_max_minutes: 480,
      lock_version: 1,
      saved: true,
      updated_by_name: 'Rosa Admin',
    });

    render(<TimekeepingClockRules />);
    const early = await screen.findByLabelText('Early clock-in window (minutes)') as HTMLInputElement;
    expect(early.value).toBe('');
    expect((screen.getByLabelText('Require a scheduled shift to clock in') as HTMLInputElement).checked).toBe(false);
    expect((screen.getByLabelText('Automatically approve ordinary shifts') as HTMLInputElement).checked).toBe(false);

    await user.type(early, '15');
    await user.click(screen.getByLabelText('Require a scheduled shift to clock in'));
    await user.type(screen.getByLabelText('Daily alert (hours)'), '8');
    await user.type(screen.getByLabelText('Weekly alert (hours)'), '37.5');
    await user.click(screen.getByLabelText('Automatically approve ordinary shifts'));
    expect((screen.getByLabelText('Maximum shift length (hours)') as HTMLInputElement).value).toBe('8');
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));

    await waitFor(() => expect(update).toHaveBeenCalledTimes(1));
    expect(update.mock.calls[0][0]).toEqual({
      early_clock_in_minutes: 15,
      schedule_required: true,
      daily_alert_minutes: 480,
      weekly_alert_minutes: 2250,
      auto_approve_ordinary_shifts: true,
      auto_approve_max_minutes: 480,
      auto_approve_clock_out_grace_minutes: null,
      expected_lock_version: 0,
    });
    expect(await screen.findByText('Clock rules saved.')).toBeTruthy();
    expect(screen.getByText('Last saved by Rosa Admin')).toBeTruthy();
    expect((screen.getByLabelText('Weekly alert (hours)') as HTMLInputElement).value).toBe('37.5');
  });

  it('saves a clock-out grace from 0 to 30 minutes and refuses anything else', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingClockRulesApi, 'get').mockResolvedValue({ ...unsaved, limits: { ...limits, max_clock_out_grace_minutes: 30 } });
    const update = vi.spyOn(timekeepingClockRulesApi, 'update').mockResolvedValue({ ...unsaved, auto_approve_clock_out_grace_minutes: 5, lock_version: 1, saved: true });
    render(<TimekeepingClockRules />);

    const grace = await screen.findByLabelText('Clock-out grace for auto-approval (minutes)') as HTMLInputElement;
    expect(grace.value).toBe('');
    await user.type(grace, '31');
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));
    expect(await screen.findByText('Enter a clock-out grace from 0 to 30 minutes, or leave it blank.')).toBeTruthy();
    expect(update).not.toHaveBeenCalled();

    await user.clear(grace);
    await user.type(grace, '5');
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));
    await waitFor(() => expect(update).toHaveBeenCalledTimes(1));
    expect(update.mock.calls[0][0]).toMatchObject({ auto_approve_clock_out_grace_minutes: 5 });
  });

  it('says hours alerts hold a shift only for auto-approval, without contradicting the always-review list', async () => {
    vi.spyOn(timekeepingClockRulesApi, 'get').mockResolvedValue(unsaved);
    render(<TimekeepingClockRules />);
    expect(await screen.findByText(/doesn't change pay or overtime, though shifts with an alert wait for a person when auto-approval is on/)).toBeTruthy();
    expect(screen.queryByText(/doesn't change pay, overtime or approvals/)).toBeNull();
  });

  it('lists what always waits for a person, whatever auto-approval says', async () => {
    vi.spyOn(timekeepingClockRulesApi, 'get').mockResolvedValue(unsaved);
    render(<TimekeepingClockRules />);
    const list = await screen.findByTestId('clock-rules-always-review');
    expect(list.textContent).toContain('Overtime, daily or weekly.');
    expect(list.textContent).toContain('Hours entered by hand: Log completed work and Record work.');
    expect(list.textContent).toMatch(/A worker.s own change to their hours/);
    expect(list.textContent).toContain('A shift that runs into another pay period, or overlaps another shift.');
    expect(list.textContent).toMatch(/An approver.s own time/);
  });

  it('requires a valid maximum shift length when ordinary-shift auto-approval is turned on', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingClockRulesApi, 'get').mockResolvedValue(unsaved);
    const update = vi.spyOn(timekeepingClockRulesApi, 'update');

    render(<TimekeepingClockRules />);
    await user.click(await screen.findByLabelText('Automatically approve ordinary shifts'));
    const maxInput = screen.getByLabelText('Maximum shift length (hours)');
    await user.clear(maxInput);
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));
    expect(await screen.findByText(/Enter a maximum shift length above 0 and up to 24 hours/)).toBeTruthy();
    expect(update).not.toHaveBeenCalled();

    await user.type(maxInput, '25');
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));
    expect(await screen.findByText(/Enter a maximum shift length above 0 and up to 24 hours/)).toBeTruthy();
    expect(update).not.toHaveBeenCalled();
  });

  it('turns auto-approval off even with an invalid maximum, keeping the last saved one', async () => {
    const user = userEvent.setup();
    const saved = { ...unsaved, auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480, lock_version: 3, saved: true };
    vi.spyOn(timekeepingClockRulesApi, 'get').mockResolvedValue(saved);
    const update = vi.spyOn(timekeepingClockRulesApi, 'update').mockResolvedValue({ ...saved, auto_approve_ordinary_shifts: false, lock_version: 4 });

    render(<TimekeepingClockRules />);
    await user.click(await screen.findByLabelText('Automatically approve ordinary shifts'));
    const maxInput = screen.getByLabelText('Maximum shift length (hours)');
    await user.clear(maxInput);
    await user.type(maxInput, '99');
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));
    await waitFor(() => expect(update).toHaveBeenCalledTimes(1));
    expect(update.mock.calls[0][0]).toMatchObject({ auto_approve_ordinary_shifts: false, auto_approve_max_minutes: 480 });
  });

  it('locks both auto-approval fields while saving and frees them if the save fails', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingClockRulesApi, 'get').mockResolvedValue(unsaved);
    let fail: (reason: unknown) => void = () => {};
    vi.spyOn(timekeepingClockRulesApi, 'update').mockImplementation(() => new Promise((_resolve, reject) => { fail = reject; }));

    render(<TimekeepingClockRules />);
    await user.click(await screen.findByLabelText('Automatically approve ordinary shifts'));
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));
    expect((screen.getByLabelText('Automatically approve ordinary shifts') as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByLabelText('Maximum shift length (hours)') as HTMLInputElement).disabled).toBe(true);

    fail(new ApiError('Could not save', 500));
    await waitFor(() => expect((screen.getByLabelText('Maximum shift length (hours)') as HTMLInputElement).disabled).toBe(false));
    expect((screen.getByLabelText('Automatically approve ordinary shifts') as HTMLInputElement).disabled).toBe(false);
  });

  it('checks the fields before saving and reloads when someone else saved first', async () => {
    const user = userEvent.setup();
    const get = vi.spyOn(timekeepingClockRulesApi, 'get')
      .mockResolvedValueOnce(unsaved)
      .mockResolvedValueOnce({ ...unsaved, schedule_required: true, lock_version: 1, saved: true, updated_by_name: 'Other Admin' });
    const update = vi.spyOn(timekeepingClockRulesApi, 'update').mockRejectedValue(
      new ApiError('Someone else changed these rules.', 409, undefined, { code: 'clock_rules_changed', error: 'Someone else changed these rules.' }),
    );

    render(<TimekeepingClockRules />);
    await user.type(await screen.findByLabelText('Daily alert (hours)'), '0');
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));
    expect(await screen.findByText(/Enter a daily hours alert above 0/)).toBeTruthy();
    expect(update).not.toHaveBeenCalled();

    await user.clear(screen.getByLabelText('Daily alert (hours)'));
    await user.click(screen.getByRole('button', { name: 'Save clock rules' }));
    expect(await screen.findByText(/Someone else changed these rules\. Their changes are shown below/)).toBeTruthy();
    await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
    expect((screen.getByLabelText('Require a scheduled shift to clock in') as HTMLInputElement).checked).toBe(true);
  });

  it('says clock rules are not available, without blaming Phone clock, for a company that gets a 404', async () => {
    vi.spyOn(timekeepingClockRulesApi, 'get').mockRejectedValue(new ApiError('Clock rules are switched off', 404, undefined, { code: 'module_switched_off' }));
    render(<TimekeepingClockRules />);
    expect(await screen.findByText(/Scheduled clocking rules aren.t available for this company/)).toBeTruthy();
    expect(screen.queryByText(/Phone clock is switched off/)).toBeNull();
    expect(screen.queryByRole('button', { name: 'Save clock rules' })).toBeNull();
  });

  it('shows a reload error, not the "their changes are shown" notice, when the reload after a conflict fails', async () => {
    const user = userEvent.setup();
    const get = vi.spyOn(timekeepingClockRulesApi, 'get')
      .mockResolvedValueOnce(unsaved)
      .mockRejectedValueOnce(new ApiError('Server error', 500, undefined, { error: 'Server error' }));
    vi.spyOn(timekeepingClockRulesApi, 'update').mockRejectedValue(
      new ApiError('Someone else changed these rules.', 409, undefined, { code: 'clock_rules_changed', error: 'Someone else changed these rules.' }),
    );

    render(<TimekeepingClockRules />);
    await user.click(await screen.findByRole('button', { name: 'Save clock rules' }));
    await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
    expect(await screen.findByText(/their changes couldn.t be loaded/)).toBeTruthy();
    expect(screen.queryByText(/Their changes are shown below/)).toBeNull();
    expect(screen.getByRole('button', { name: 'Save clock rules' })).toBeTruthy();
  });
});
