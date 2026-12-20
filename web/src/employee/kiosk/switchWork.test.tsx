// @vitest-environment jsdom
// Switch work mid-shift at the shared time clock (AP-2): a worker who is clocked in with two or
// more jobs picks another job, waits out the first minute, and sees a confirmation; the shift
// stays open and Done ends the session.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from '../kiosk';
import {
  KIOSK_DEVICE_TOKEN_STORAGE_KEY,
  kioskApi,
  KioskApiError,
  KioskNetworkError,
  type KioskSessionResponse,
  type KioskSwitchWorkResponse,
  type KioskWorker,
} from '../kiosk-api';
import { INPUT_LOCK_MS } from './tapGuard';

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-07T09:00:00+10:00';
const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};
const CATS = [
  { id: '1', name: 'Kitchen', code: null },
  { id: '2', name: 'Front counter', code: null },
  { id: '3', name: 'Delivery', code: null },
];

function workingSession(worker: Partial<KioskWorker> = {}): KioskSessionResponse {
  return {
    session_token: 'ses-kai',
    expires_at: '2026-12-07T09:02:00+10:00',
    ttl_seconds: 120,
    timezone: TZ,
    server_now: NOW,
    local_date: '2026-12-07',
    site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      display_name: 'Kai R.',
      status: 'working',
      active_shift: {
        id: '77', status: 'working', timezone: TZ, clocked_in_at: '2026-12-07T07:00:00+10:00', clocked_out_at: null,
        clock_in_work_date: '2026-12-07', clock_out_work_date: null, workweek_started_on: '2026-12-06', crosses_midnight: false, worked_seconds: null,
      },
      active_break: null,
      last_action_problem: null,
      assignment_version: 3,
      allowed_work_categories: CATS,
      break_types: ['paid_rest'],
      work_switch: {
        current_work_category: { id: '1', name: 'Kitchen' },
        segment_started_at: '2026-12-07T07:00:00+10:00',
        min_segment_seconds: 60,
      },
      ...worker,
    },
    session_max_expires_at: '2026-12-07T09:15:00+10:00',
    commit_grant: { token: 'grant-kai', expires_at: '2026-12-07T09:20:00+10:00' },
  };
}

function saved(name = 'Front counter', id = '2'): KioskSwitchWorkResponse {
  return {
    action: 'switch_work_category',
    action_key: 'kiosk-switch-x',
    saved: true,
    switch: {
      id: '900', sequence_number: 1, from_work_category_id: '1', from_work_category_name: 'Kitchen',
      to_work_category_id: id, to_work_category_name: name, switched_at: '2026-12-07T09:00:05+10:00', capture_channel: 'kiosk',
    },
    work_switch: { current_work_category: { id, name }, segment_started_at: '2026-12-07T09:00:05+10:00', min_segment_seconds: 60 },
  };
}

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

async function boot(res: KioskSessionResponse) {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'dev-1');
  vi.spyOn(kioskApi, 'status').mockResolvedValue({
    device, timezone: TZ, server_now: NOW, local_date: '2026-12-07',
    identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest'], lock: { state: 'open' },
    renew_by: device.expires_at, phone_clock_allowed: true,
  });
  vi.spyOn(kioskApi, 'startSession').mockResolvedValueOnce(res);
  vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
  render(<KioskScreen />);
  await flush();
  for (const digit of '246813') {
    fireEvent.click(screen.getByRole('button', { name: digit }));
    vi.advanceTimersByTime(200);
  }
  await flush(INPUT_LOCK_MS);
  fireEvent.click(screen.getByRole('button', { name: 'Continue' }));
  await flush(INPUT_LOCK_MS);
}

const switchButton = () => document.querySelector<HTMLButtonElement>('[data-kiosk-action="switchWork"]');
const tile = (id: string) => document.querySelector<HTMLButtonElement>(`[data-kiosk-switch-tile="${id}"]`);

/** Waits out the forward lock, then clicks. */
async function tapEl(el: Element | null) {
  await flush(INPUT_LOCK_MS);
  fireEvent.click(el as HTMLElement);
  await flush();
}

async function openSwitch() {
  await tapEl(switchButton());
}

beforeEach(() => {
  window.localStorage.clear();
  vi.restoreAllMocks();
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
  window.localStorage.clear();
});

describe('switch work mid-shift (AP-2)', () => {
  it('lists the other jobs, saves the chosen one, confirms it, and Done ends the session with the shift open', async () => {
    await boot(workingSession());
    expect(switchButton()?.textContent).toContain('Now: Kitchen');
    await openSwitch();

    expect(screen.getByRole('heading', { level: 1 }).textContent).toBe('What are you working on now?');
    expect(tile('1')).toBeNull();
    expect(tile('2')?.textContent).toContain('Front counter');
    expect(tile('3')?.textContent).toContain('Delivery');
    expect(document.querySelector('[data-kiosk-switch-confirm]')).toBeNull();
    expect(screen.getByRole('button', { name: 'Back' })).toBeTruthy();

    const call = vi.spyOn(kioskApi, 'switchWorkCategory').mockResolvedValue(saved());
    await tapEl(tile('2'));
    expect(call).toHaveBeenCalledTimes(1);
    const [deviceToken, sessionToken, input] = call.mock.calls[0];
    expect(deviceToken).toBe('dev-1');
    expect(sessionToken).toBe('ses-kai');
    expect(input.shiftId).toBe('77');
    expect(input.workCategoryId).toBe('2');
    expect(input.actionKey).toMatch(/^kiosk-switch-/);

    expect(screen.getByRole('heading', { level: 1 }).textContent).toContain("You're now working on Front counter.");
    expect(screen.getByText('Switched at 9:00 AM. You are still clocked in.')).toBeTruthy();
    expect(kioskApi.endSession).not.toHaveBeenCalled();

    await tapEl(document.querySelector('[data-kiosk-switch-done]'));
    expect(kioskApi.endSession).toHaveBeenCalledWith('dev-1', 'ses-kai');
    expect(document.querySelector('[data-kiosk-screen="worker"]')).toBeNull();
    expect(document.querySelector('main[data-kiosk-screen="idle"]')).toBeTruthy();
    // The switch was saved: the idle screen never says otherwise.
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
  });

  it('never says "Nothing was changed" when a saved switch times out', async () => {
    await boot(workingSession());
    await openSwitch();
    vi.spyOn(kioskApi, 'switchWorkCategory').mockResolvedValue(saved());
    await tapEl(tile('2'));
    expect(document.querySelector('[data-kiosk-switched]')).toBeTruthy();

    // Still here opens after 45 s without a tap; its time-limit words say the switch is saved.
    await flush(46_000);
    expect(document.querySelector('[data-kiosk-still-here]')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
    await flush(25_000);
    expect(document.querySelector('main[data-kiosk-screen="idle"]')).toBeTruthy();
    expect(kioskApi.endSession).toHaveBeenCalled();
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
  });

  it('"This isn\'t me" after a saved switch never says nothing was saved', async () => {
    await boot(workingSession());
    await openSwitch();
    vi.spyOn(kioskApi, 'switchWorkCategory').mockResolvedValue(saved());
    await tapEl(tile('2'));
    fireEvent.click(screen.getByRole('button', { name: "This isn't me. Clear the screen." }));
    await flush();
    expect(document.querySelector('main[data-kiosk-screen="idle"]')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
  });

  it('names the job on the button when there is only one other, and keeps Switch work for more', async () => {
    await boot(workingSession({ allowed_work_categories: CATS.slice(0, 2) }));
    expect(document.querySelector('[data-kiosk-action="switchWork"]')?.textContent).toContain('Switch to Front counter');
    expect(document.querySelector('[data-kiosk-action="switchWork"]')?.textContent).toContain('Now: Kitchen');
    cleanup();
    await boot(workingSession());
    expect(document.querySelector('[data-kiosk-action="switchWork"]')?.textContent).toContain('Switch work');
  });

  describe('with only one other job', () => {
    const TWO = CATS.slice(0, 2);
    const heading = () => screen.getByRole('heading', { level: 1 }).textContent;
    const body = () => document.querySelector('[data-kiosk-switch-confirm]')?.textContent;
    const answer = (name: string) => document.querySelector<HTMLButtonElement>(`[data-kiosk-answer="${name}"]`);

    it('asks before switching, saying what ends and what starts in site time, then saves', async () => {
      await boot(workingSession({ allowed_work_categories: TWO }));
      await openSwitch();
      expect(heading()).toBe('Switch to Front counter?');
      expect(body()).toBe('Kitchen ends at 9:00 AM and Front counter starts now.');
      expect(screen.queryByText('What are you working on now?')).toBeNull();
      expect(document.querySelector('[data-kiosk-switch-tiles]')).toBeNull();
      expect(screen.getByRole('button', { name: 'Switch' })).toBe(answer('switch'));
      expect(screen.getByRole('button', { name: 'Cancel' })).toBe(answer('cancel'));
      expect(answer('switch')?.getAttribute('data-lock')).toBe('fwd');
      expect(answer('cancel')?.hasAttribute('data-lock')).toBe(false);
      expect(document.querySelectorAll('[data-kiosk-back]')).toHaveLength(1);

      const call = vi.spyOn(kioskApi, 'switchWorkCategory').mockResolvedValue(saved());
      await tapEl(answer('switch'));
      expect(call).toHaveBeenCalledTimes(1);
      expect(call.mock.calls[0][2]).toMatchObject({ shiftId: '77', workCategoryId: '2' });
      expect(heading()).toContain("You're now working on Front counter.");
      expect(screen.getByText('Switched at 9:00 AM. You are still clocked in.')).toBeTruthy();
      expect(document.querySelector('[data-kiosk-switch-done]')).toBeTruthy();
    });

    it('keeps the end time current while the question is open', async () => {
      await boot(workingSession({ allowed_work_categories: TWO }));
      await openSwitch();
      await flush(40_000);
      expect(body()).toContain('ends at 9:00 AM');
      await flush(4_000);
      fireEvent.pointerDown(document.body);
      await flush(20_000);
      expect(body()).toContain('ends at 9:01 AM');
    });

    it('Cancel goes back to the actions and sends nothing', async () => {
      await boot(workingSession({ allowed_work_categories: TWO }));
      await openSwitch();
      const call = vi.spyOn(kioskApi, 'switchWorkCategory');
      await tapEl(answer('cancel'));
      expect(document.querySelector('[data-kiosk-screen="worker"]')).toBeTruthy();
      expect(switchButton()?.textContent).toContain('Now: Kitchen');
      expect(call).not.toHaveBeenCalled();
      expect(kioskApi.endSession).not.toHaveBeenCalled();
    });

    it('holds Switch for the first minute, with Cancel still open', async () => {
      await boot(workingSession({
        allowed_work_categories: TWO,
        work_switch: { current_work_category: { id: '1', name: 'Kitchen' }, segment_started_at: '2026-12-07T08:59:40+10:00', min_segment_seconds: 60 },
      }));
      await openSwitch();
      expect(answer('switch')?.disabled).toBe(true);
      expect(answer('cancel')?.disabled).toBe(false);
      expect(document.querySelector('[data-kiosk-switch-wait]')?.textContent).toMatch(/You can switch in \d+ seconds\./);
      await flush(44_000);
      expect(document.querySelector('[data-kiosk-switch-wait]')).toBeNull();
      expect(answer('switch')?.disabled).toBe(false);
    });

    it('names only the new job when no job was chosen', async () => {
      await boot(workingSession({
        allowed_work_categories: [CATS[1]],
        work_switch: { current_work_category: null, segment_started_at: '2026-12-07T07:00:00+10:00', min_segment_seconds: 60 },
      }));
      await openSwitch();
      expect(heading()).toBe('Switch to Front counter?');
      expect(body()).toBe('Front counter starts at 9:00 AM. You stay clocked in.');
    });

    it('names only the new job when the current job has a blank name', async () => {
      await boot(workingSession({
        allowed_work_categories: TWO,
        work_switch: { current_work_category: { id: '1', name: '   ' }, segment_started_at: '2026-12-07T07:00:00+10:00', min_segment_seconds: 60 },
      }));
      await openSwitch();
      expect(body()).toBe('Front counter starts at 9:00 AM. You stay clocked in.');
    });

    it('turns both buttons off while saving', async () => {
      await boot(workingSession({ allowed_work_categories: TWO }));
      await openSwitch();
      let resolve: (res: KioskSwitchWorkResponse) => void = () => {};
      vi.spyOn(kioskApi, 'switchWorkCategory').mockReturnValue(new Promise((done) => { resolve = done; }));
      await tapEl(answer('switch'));
      expect(screen.getByText('Switching…')).toBeTruthy();
      expect(answer('switch')?.disabled).toBe(true);
      expect(answer('cancel')?.disabled).toBe(true);
      await act(async () => { resolve(saved()); });
      expect(heading()).toContain("You're now working on Front counter.");
    });

    it('says to tap Switch again after a dropped connection, and reuses the key', async () => {
      await boot(workingSession({ allowed_work_categories: TWO }));
      await openSwitch();
      const call = vi.spyOn(kioskApi, 'switchWorkCategory')
        .mockRejectedValueOnce(new KioskNetworkError('offline', false))
        .mockResolvedValueOnce(saved());
      await tapEl(answer('switch'));
      expect(screen.getByText('Tap Switch again. It will not switch twice.')).toBeTruthy();
      expect(screen.queryByText('Tap the same job again. It will not switch twice.')).toBeNull();
      await tapEl(answer('switch'));
      expect(call.mock.calls[1][2].actionKey).toBe(call.mock.calls[0][2].actionKey);
      expect(heading()).toContain("You're now working on Front counter.");
    });
  });

  it('waits out the first minute after clock-in or the last switch', async () => {
    await boot(workingSession({
      work_switch: { current_work_category: { id: '1', name: 'Kitchen' }, segment_started_at: '2026-12-07T08:59:40+10:00', min_segment_seconds: 60 },
    }));
    await openSwitch();
    expect(screen.getByText('You can switch in a moment.')).toBeTruthy();
    expect(tile('2')?.disabled).toBe(true);
    expect(document.querySelector('[data-kiosk-switch-wait]')?.textContent).toMatch(/You can switch in \d+ seconds\./);
    await flush(45_000);
    expect(screen.queryByText('You can switch in a moment.')).toBeNull();
    expect(tile('2')?.disabled).toBe(false);
  });

  it('offers no switch without the server saying so', async () => {
    await boot(workingSession({ work_switch: null }));
    expect(switchButton()).toBeNull();
  });

  it('keeps the action key after a dropped connection, so trying the same job again cannot switch twice', async () => {
    await boot(workingSession());
    await openSwitch();
    const call = vi.spyOn(kioskApi, 'switchWorkCategory')
      .mockRejectedValueOnce(new KioskNetworkError('offline', false))
      .mockResolvedValueOnce(saved());
    await tapEl(tile('2'));
    expect(screen.getByText("We aren't sure your work switch went through.")).toBeTruthy();
    await tapEl(tile('2'));
    expect(call).toHaveBeenCalledTimes(2);
    expect(call.mock.calls[1][2].actionKey).toBe(call.mock.calls[0][2].actionKey);
    expect(screen.getByRole('heading', { level: 1 }).textContent).toContain('Front counter');
  });

  it('shows a refusal in the notice slot and uses a new key for the next try', async () => {
    await boot(workingSession());
    await openSwitch();
    const call = vi.spyOn(kioskApi, 'switchWorkCategory')
      .mockRejectedValueOnce(new KioskApiError('too soon', 422, 'segment_too_short'))
      .mockResolvedValueOnce(saved('Delivery', '3'));
    await tapEl(tile('2'));
    expect(screen.getByText('You can switch in a moment.')).toBeTruthy();
    await tapEl(tile('2'));
    expect(call.mock.calls[1][2].actionKey).not.toBe(call.mock.calls[0][2].actionKey);
  });

  it('keeps Back off while the switch is saving, then shows it saved', async () => {
    await boot(workingSession());
    await openSwitch();
    let resolve: (res: KioskSwitchWorkResponse) => void = () => {};
    vi.spyOn(kioskApi, 'switchWorkCategory').mockReturnValue(new Promise((done) => { resolve = done; }));
    await tapEl(tile('2'));
    const back = document.querySelector<HTMLButtonElement>('[data-kiosk-back]');
    expect(back?.disabled).toBe(true);
    await tapEl(back);
    expect(screen.getByRole('heading', { level: 1 }).textContent).toBe('What are you working on now?');

    await act(async () => { resolve(saved()); });
    await flush();
    expect(screen.getByRole('heading', { level: 1 }).textContent).toContain("You're now working on Front counter.");
  });

  it('sends the worker to sign in again when the shift changed, not Back to a stale screen', async () => {
    await boot(workingSession());
    await openSwitch();
    vi.spyOn(kioskApi, 'switchWorkCategory').mockRejectedValueOnce(new KioskApiError('changed', 409, 'shift_mismatch'));
    await tapEl(tile('2'));
    expect(screen.getByText('Your shift just changed.')).toBeTruthy();
    expect(screen.getByText('Tap Exit and sign in again to see where you are now.')).toBeTruthy();
    expect(document.body.textContent).not.toContain('Tap Back to see where you are now.');
  });

  it('Back returns to the worker actions with nothing saved', async () => {
    await boot(workingSession());
    await openSwitch();
    await tapEl(document.querySelector('[data-kiosk-back]'));
    expect(document.querySelector('[data-kiosk-screen="worker"]')).toBeTruthy();
    expect(kioskApi.endSession).not.toHaveBeenCalled();
  });
});
