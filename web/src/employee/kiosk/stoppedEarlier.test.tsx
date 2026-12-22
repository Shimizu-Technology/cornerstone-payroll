// @vitest-environment jsdom
// "I stopped earlier" at the shared time clock (AP-2b): a worker who is clocked in, or on a break,
// enters the earlier time they stopped (and when the break ended, with the lunch question when it
// applies), confirms, and is clocked out at that time for a manager to check. After a save, Done,
// a time-out and "This isn't me" never say nothing was changed.
import { act, cleanup, fireEvent, render, renderHook, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { KioskScreen } from '../kiosk';
import {
  KIOSK_DEVICE_TOKEN_STORAGE_KEY,
  kioskApi,
  KioskApiError,
  KioskNetworkError,
  type KioskSessionResponse,
  type KioskStoppedEarlierResponse,
  type KioskWorker,
} from '../kiosk-api';
import { initialModel, kioskReducer, screenKey, workerState, type KioskModel, type Session } from './state';
import {
  canStopEarlier,
  ceilIsoMinute,
  ceilMinute,
  floorMinute,
  initialBreakEnd,
  needsMealQuestion,
  stepTime,
  stopEarlierBounds,
} from './stopEarlier';
import { INPUT_LOCK_MS } from './tapGuard';
import { stoppedEarlierNotice } from './useKioskController';
import { useStopEarlierOffered } from './view';

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-07T18:05:00+10:00';
const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};
const SHIFT = {
  id: '77', status: 'working' as const, timezone: TZ, clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: null,
  clock_in_work_date: '2026-12-07', clock_out_work_date: null, workweek_started_on: '2026-12-06', crosses_midnight: false, worked_seconds: null,
};

function session(worker: Partial<KioskWorker> = {}): KioskSessionResponse {
  return {
    session_token: 'ses-kai',
    expires_at: '2026-12-07T18:07:00+10:00',
    ttl_seconds: 120,
    timezone: TZ,
    server_now: NOW,
    local_date: '2026-12-07',
    site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      display_name: 'Kai R.',
      status: 'working',
      active_shift: SHIFT,
      active_break: null,
      last_action_problem: null,
      assignment_version: 3,
      allowed_work_categories: [],
      break_types: ['paid_rest', 'unpaid_meal'],
      // These journeys were written with the after-lunch question on (W-B1 makes it opt-in).
      meal_relief_question: true,
      minimum_unpaid_meal_minutes: 30,
      stop_earlier: { earliest_stop_at: '2026-12-07T08:00:00.000000+10:00' },
      ...worker,
    },
    session_max_expires_at: '2026-12-07T18:20:00+10:00',
    commit_grant: { token: 'grant-kai', expires_at: '2026-12-07T18:25:00+10:00' },
  };
}

function onLunch(): KioskSessionResponse {
  return session({
    status: 'on_break',
    active_shift: { ...SHIFT, status: 'on_break' },
    active_break: { id: '44', break_type: 'unpaid_meal', minimum_unpaid_meal_seconds: 1800, started_at: '2026-12-07T12:00:00+10:00' },
    stop_earlier: { earliest_stop_at: '2026-12-07T12:00:00.000000+10:00', earliest_break_end_at: '2026-12-07T12:00:00.000000+10:00' },
  });
}

function saved(stop = '2026-12-07T17:05:00+10:00', breakEnd?: string): KioskStoppedEarlierResponse {
  return {
    action: 'stopped_earlier',
    action_key: 'kiosk-stopped-earlier-x',
    saved: true,
    status: 'completed',
    timezone: TZ,
    site: { id: '5', name: 'Kitchen Main' },
    shift: { ...SHIFT, status: 'completed', clocked_out_at: stop },
    stopped_earlier: { clocked_out_at: stop, reported_at: NOW, ...(breakEnd ? { break_ended_at: breakEnd } : {}) },
    undo_available: false,
    review_exceptions: [{ id: '1', exception_type: 'stale_shift_review' }],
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
    identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest', 'unpaid_meal'], lock: { state: 'open' },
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

const q = <T extends Element = HTMLButtonElement>(selector: string) => document.querySelector<T>(selector);
const heading = () => screen.getByRole('heading', { level: 1 }).textContent;
const value = (which: 'break' | 'stop') => q<HTMLElement>(`[data-kiosk-early-value="${which}"] .k-clock`)?.textContent;
const step = (key: string) => q(`[data-kiosk-early-step="${key}"]`);

async function tapEl(el: Element | null) {
  expect(el).toBeTruthy();
  await flush(INPUT_LOCK_MS);
  fireEvent.click(el as HTMLElement);
  await flush();
}

async function openFromWorker() {
  await tapEl(q('[data-kiosk-action="stoppedEarlier"]'));
}

async function pickStopAndConfirm() {
  await tapEl(step('hrDown'));
  expect(value('stop')).toBe('5:05 PM');
  await tapEl(q('[data-kiosk-early-next]'));
  expect(heading()).toBe('Save this stop time?');
}

beforeEach(() => {
  window.localStorage.clear();
  vi.restoreAllMocks();
});

afterEach(() => {
  Reflect.deleteProperty(window, 'matchMedia');
  cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
  window.localStorage.clear();
});

describe('the picker arithmetic', () => {
  const worker = session().worker;
  it('offers whole minutes from the server floor, rounded up, to now, rounded down', () => {
    const bounds = stopEarlierBounds({ ...worker, stop_earlier: { earliest_stop_at: '2026-12-07T08:00:00.500000+10:00' } },
      Date.parse('2026-12-07T18:05:42+10:00'));
    expect(bounds).toEqual({
      stopMin: Date.parse('2026-12-07T08:01:00+10:00'),
      breakMin: null,
      max: Date.parse('2026-12-07T18:05:00+10:00'),
    });
    expect(ceilMinute(Date.parse('2026-12-07T08:00:00+10:00'))).toBe(Date.parse('2026-12-07T08:00:00+10:00'));
    expect(floorMinute(Date.parse('2026-12-07T08:00:59+10:00'))).toBe(Date.parse('2026-12-07T08:00:00+10:00'));
  });

  it('rounds a microsecond past a whole minute up, and keeps an exact whole minute', () => {
    expect(ceilIsoMinute('2026-12-07T08:00:00.000001+10:00')).toBe(Date.parse('2026-12-07T08:01:00+10:00'));
    expect(ceilIsoMinute('2026-12-07T08:00:00.000000+10:00')).toBe(Date.parse('2026-12-07T08:00:00+10:00'));
    expect(ceilIsoMinute('2026-12-07T08:00:00+10:00')).toBe(Date.parse('2026-12-07T08:00:00+10:00'));
    expect(ceilIsoMinute('2026-12-07T08:00:00.001+10:00')).toBe(Date.parse('2026-12-07T08:01:00+10:00'));
    expect(ceilIsoMinute(null)).toBeNull();
    const bounds = stopEarlierBounds({ ...worker, stop_earlier: { earliest_stop_at: '2026-12-07T08:00:00.000001+10:00' } },
      Date.parse('2026-12-07T18:05:42+10:00'));
    expect(bounds?.stopMin).toBe(Date.parse('2026-12-07T08:01:00+10:00'));
  });

  it('falls back to clock-in, and offers nothing when clocked out or before the server time arrives', () => {
    expect(stopEarlierBounds({ ...worker, stop_earlier: null }, Date.parse(NOW))?.stopMin).toBe(Date.parse(SHIFT.clocked_in_at));
    expect(stopEarlierBounds({ ...worker, status: 'clocked_out', active_shift: null }, Date.parse(NOW))).toBeNull();
    expect(stopEarlierBounds(worker, null)).toBeNull();
  });

  it('steps stop at the bounds instead of refusing', () => {
    const min = Date.parse('2026-12-07T08:00:00+10:00');
    const max = Date.parse('2026-12-07T09:00:00+10:00');
    expect(stepTime(min + 30 * 60_000, -60, min, max)).toBe(min);
    expect(stepTime(max - 5 * 60_000, 10, min, max)).toBe(max);
    expect(stepTime(min, 1, min, max)).toBe(min + 60_000);
  });

  it('asks the lunch question only for an unpaid meal that reached its minimum', () => {
    const lunch = onLunch().worker;
    const start = Date.parse('2026-12-07T12:00:00+10:00');
    expect(needsMealQuestion(lunch, start + 29 * 60_000)).toBe(false);
    expect(needsMealQuestion(lunch, start + 30 * 60_000)).toBe(true);
    expect(needsMealQuestion({ ...lunch, active_break: { ...lunch.active_break!, break_type: 'paid_rest' } }, start + 90 * 60_000)).toBe(false);
    const bounds = stopEarlierBounds(lunch, Date.parse(NOW))!;
    expect(initialBreakEnd(lunch, bounds)).toBe(start + 30 * 60_000);
  });

  it('maps every refusal to plain words, and a dropped connection to "Tap Save again"', () => {
    expect(stoppedEarlierNotice('invalid_clock_out_time', false).titleKey).toBe('early.err.time.t');
    expect(stoppedEarlierNotice('future_recovery_time', false).titleKey).toBe('early.err.time.t');
    expect(stoppedEarlierNotice('overlapping_shift', false).titleKey).toBe('early.err.overlap.t');
    expect(stoppedEarlierNotice('period_locked', false).titleKey).toBe('early.err.locked.t');
    expect(stoppedEarlierNotice('shift_mismatch', false).titleKey).toBe('early.err.changed.t');
    expect(stoppedEarlierNotice('meal_relief_required', false).titleKey).toBe('early.err.meal.t');
    expect(stoppedEarlierNotice('anything', true).titleKey).toBe('early.err.offline.t');
    expect(stoppedEarlierNotice('something_new', false).titleKey).toBe('early.err.failed.t');
  });
});

describe('the reducer', () => {
  function model(): KioskModel {
    const res = session();
    const s: Session = { token: 'ses-kai', data: res, deadline: 1e9, maxDeadline: null, grant: null };
    return { ...initialModel(), state: workerState(s, { view: 'stoppedEarlier' }) };
  }

  it('marks the worker clocked out once saved, keeps the screen, and refuses Back from the confirmation', () => {
    const next = kioskReducer(model(), {
      type: 'STOPPED_EARLIER_OK', token: 'ses-kai', saved: { stoppedAt: '2026-12-07T17:05:00+10:00', breakEndedAt: null },
    });
    expect(next.state.kind).toBe('worker');
    if (next.state.kind !== 'worker') return;
    expect(next.state.view).toBe('stoppedEarlier');
    expect(next.state.stoppedEarly?.stoppedAt).toBe('2026-12-07T17:05:00+10:00');
    expect(next.state.session.data.worker).toMatchObject({ status: 'clocked_out', active_shift: null, active_break: null, stop_earlier: null });
    expect(screenKey(next.state)).toBe('worker:stoppedEarlier:0:stopped');
    expect(kioskReducer(next, { type: 'BACK' }).state).toBe(next.state);
  });

  it('ignores a save for another session', () => {
    const before = model();
    const next = kioskReducer(before, {
      type: 'STOPPED_EARLIER_OK', token: 'someone-else', saved: { stoppedAt: '2026-12-07T17:05:00+10:00', breakEndedAt: null },
    });
    expect(next.state).toBe(before.state);
  });
});

describe('I stopped earlier (AP-2b)', () => {
  it('saves the picked stop time from the worker screen, never offers Undo, and Done says nothing about "nothing changed"', async () => {
    await boot(session());
    await openFromWorker();
    expect(heading()).toBe('When did you stop working?');
    expect(screen.getByText('You clocked in at 8:00 AM.')).toBeTruthy();
    expect(value('stop')).toBe('6:05 PM');
    // Now is the latest time: the later buttons are off.
    expect(step('minUp')?.disabled).toBe(true);
    expect(step('hrUp')?.disabled).toBe(true);

    await pickStopAndConfirm();
    expect(q('[data-kiosk-early-confirm="stop"]')?.textContent).toBe('Stopped working: 5:05 PM');
    expect(screen.getByText('This time goes to your manager for approval.')).toBeTruthy();

    const call = vi.spyOn(kioskApi, 'stoppedEarlier').mockResolvedValue(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    expect(call).toHaveBeenCalledTimes(1);
    const [deviceToken, sessionToken, input] = call.mock.calls[0];
    expect(deviceToken).toBe('dev-1');
    expect(sessionToken).toBe('ses-kai');
    expect(input).toMatchObject({ shiftId: '77', clockedOutAt: '2026-12-07T07:05:00.000Z', breakId: null, breakEndedAt: null });
    expect(input.fullyRelieved).toBeUndefined();
    expect(input.actionKey).toMatch(/^kiosk-stopped-earlier-/);

    expect(heading()).toContain("Saved. You're clocked out at 5:05 PM.");
    expect(document.body.textContent).not.toMatch(/Undo/);
    expect(kioskApi.endSession).not.toHaveBeenCalled();

    await tapEl(q('[data-kiosk-early-done]'));
    expect(kioskApi.endSession).toHaveBeenCalledWith('dev-1', 'ses-kai');
    expect(q('main[data-kiosk-screen="idle"]')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
  });

  it('on a lunch: the break end, the lunch question, then the stop, sent together', async () => {
    await boot(onLunch());
    expect(q('[data-kiosk-action="stoppedEarlier"]')).toBeTruthy();
    await openFromWorker();
    expect(heading()).toBe('When did your break end?');
    expect(screen.getByText('Your lunch started at 12:00 PM.')).toBeTruthy();
    expect(value('break')).toBe('12:30 PM');
    // The break can't end before it started.
    expect(step('hrDown')).toBeTruthy();
    await tapEl(step('hrDown'));
    expect(value('break')).toBe('12:00 PM');
    expect(step('minDown')?.disabled).toBe(true);
    await tapEl(step('hrUp'));
    await tapEl(step('tenUp'));
    expect(value('break')).toBe('1:10 PM');
    await tapEl(q('[data-kiosk-early-next]'));

    expect(heading()).toBe('Were you completely off duty for your entire meal break?');
    await tapEl(q('[data-kiosk-answer="no-work"]'));

    expect(heading()).toBe('When did you stop working?');
    await pickStopAndConfirm();
    expect(q('[data-kiosk-early-confirm="break"]')?.textContent).toBe('Break ended: 1:10 PM');
    expect(q('[data-kiosk-early-confirm="meal"]')?.textContent).toBe('Off duty for the whole meal break: Yes');

    const call = vi.spyOn(kioskApi, 'stoppedEarlier').mockResolvedValue(saved('2026-12-07T17:05:00+10:00', '2026-12-07T13:10:00+10:00'));
    await tapEl(q('[data-kiosk-early-save]'));
    expect(call.mock.calls[0][2]).toMatchObject({
      breakId: '44', breakEndedAt: '2026-12-07T03:10:00.000Z', clockedOutAt: '2026-12-07T07:05:00.000Z', fullyRelieved: true,
    });
    expect(screen.getByText('Your break ended at 1:10 PM.')).toBeTruthy();
  });

  it('skips the lunch question for a short lunch and never lets the stop come before the break end', async () => {
    await boot(onLunch());
    await openFromWorker();
    await tapEl(step('tenDown'));
    expect(value('break')).toBe('12:20 PM');
    await tapEl(q('[data-kiosk-early-next]'));
    expect(heading()).toBe('When did you stop working?');
    expect(screen.getByText(/Earliest: 12:20 PM/)).toBeTruthy();
    for (let i = 0; i < 7; i += 1) await tapEl(step('hrDown'));
    expect(value('stop')).toBe('12:20 PM');
    await tapEl(q('[data-kiosk-early-next]'));
    expect(q('[data-kiosk-early-confirm="meal"]')).toBeNull();
    const call = vi.spyOn(kioskApi, 'stoppedEarlier').mockResolvedValue(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    expect(call.mock.calls[0][2].fullyRelieved).toBeUndefined();
  });

  it('is offered as "I stopped earlier" on the stale-shift check', async () => {
    await boot(session({ active_shift: { ...SHIFT, open_check: { state: 'stale', reason: 'elapsed', open_seconds: 36_300 } } as KioskWorker['active_shift'] }));
    expect(heading()).toBe('Are you still working?');
    await tapEl(q('[data-kiosk-answer="stopped-earlier"]'));
    expect(heading()).toBe('When did you stop working?');
  });

  it('keeps the action key after a dropped connection, so Save again cannot save twice', async () => {
    await boot(session());
    await openFromWorker();
    await pickStopAndConfirm();
    const call = vi.spyOn(kioskApi, 'stoppedEarlier')
      .mockRejectedValueOnce(new KioskNetworkError('offline', false))
      .mockResolvedValueOnce(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    expect(screen.getByText("We can't tell if it saved.")).toBeTruthy();
    await tapEl(q('[data-kiosk-early-save]'));
    expect(call).toHaveBeenCalledTimes(2);
    expect(call.mock.calls[1][2].actionKey).toBe(call.mock.calls[0][2].actionKey);
    expect(heading()).toContain('Saved.');
  });

  it.each([
    ['Exit', () => q('[data-kiosk-exit]')],
    ["This isn't me", () => screen.getByRole('button', { name: "This isn't me. Clear the screen." })],
  ])('%s after a dropped save says "We don\'t know", never "Nothing was changed"', async (_name, control) => {
    await boot(session());
    await openFromWorker();
    await pickStopAndConfirm();
    vi.spyOn(kioskApi, 'stoppedEarlier').mockRejectedValueOnce(new KioskNetworkError('offline', false));
    await tapEl(q('[data-kiosk-early-save]'));
    expect(screen.getByText("We can't tell if it saved.")).toBeTruthy();
    fireEvent.click(control() as HTMLElement);
    await flush();
    expect(q('main[data-kiosk-screen="idle"]')).toBeTruthy();
    expect(document.body.textContent).toContain("We don't know if your clock-out was saved.");
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
  });

  it('a time-out after a dropped save says "We don\'t know", never "Nothing was changed"', async () => {
    await boot(session());
    await openFromWorker();
    await pickStopAndConfirm();
    vi.spyOn(kioskApi, 'stoppedEarlier').mockRejectedValueOnce(new KioskNetworkError('offline', false));
    await tapEl(q('[data-kiosk-early-save]'));
    await flush(46_000);
    expect(q('[data-kiosk-still-here]')).toBeTruthy();
    await flush(25_000);
    expect(q('main[data-kiosk-screen="idle"]')).toBeTruthy();
    expect(document.body.textContent).toContain("We don't know if your clock-out was saved.");
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
  });

  it('shows a refusal in plain words, keeps the worker clocked in, and uses a new key next time', async () => {
    await boot(session());
    await openFromWorker();
    await pickStopAndConfirm();
    const call = vi.spyOn(kioskApi, 'stoppedEarlier')
      .mockRejectedValueOnce(new KioskApiError('locked', 409, 'period_locked'))
      .mockResolvedValueOnce(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    expect(screen.getByText('That time is in a locked pay period.')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/period_locked|409/);
    await tapEl(q('[data-kiosk-early-save]'));
    expect(call.mock.calls[1][2].actionKey).not.toBe(call.mock.calls[0][2].actionKey);
  });

  it('asks the lunch question when the server says so, then saves with the answer', async () => {
    await boot(onLunch());
    await openFromWorker();
    await tapEl(step('tenDown'));
    await tapEl(q('[data-kiosk-early-next]'));
    await tapEl(q('[data-kiosk-early-next]'));
    const call = vi.spyOn(kioskApi, 'stoppedEarlier')
      .mockRejectedValueOnce(new KioskApiError('meal', 422, 'meal_relief_required'))
      .mockResolvedValueOnce(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    expect(heading()).toBe('Were you completely off duty for your entire meal break?');
    expect(call).toHaveBeenCalledTimes(1);
    await tapEl(q('[data-kiosk-answer="no-work"]'));
    expect(heading()).toBe('When did you stop working?');
    await tapEl(q('[data-kiosk-early-next]'));
    // The confirmation shows the answer, and the server's question no longer shows.
    expect(q('[data-kiosk-early-confirm="meal"]')?.textContent).toContain('Yes');
    expect(q('[data-kiosk-notice]')).toBeNull();
    await tapEl(q('[data-kiosk-early-save]'));
    expect(call).toHaveBeenCalledTimes(2);
    expect(call.mock.calls[1][2]).toMatchObject({ fullyRelieved: true });
    expect(call.mock.calls[1][2].breakEndedAt).toBeTruthy();
    expect(heading()).toContain('Saved.');
  });

  it('sends "No" when the server asks the lunch question and the worker answers it', async () => {
    await boot(onLunch());
    await openFromWorker();
    await tapEl(step('tenDown'));
    await tapEl(q('[data-kiosk-early-next]'));
    await tapEl(q('[data-kiosk-early-next]'));
    const call = vi.spyOn(kioskApi, 'stoppedEarlier')
      .mockRejectedValueOnce(new KioskApiError('meal', 422, 'meal_relief_required'))
      .mockResolvedValueOnce(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    await tapEl(q('[data-kiosk-answer="some-work"]'));
    await tapEl(q('[data-kiosk-early-next]'));
    expect(q('[data-kiosk-early-confirm="meal"]')?.textContent).toContain('No');
    await tapEl(q('[data-kiosk-early-save]'));
    expect(call.mock.calls[1][2]).toMatchObject({ fullyRelieved: false });
    expect(heading()).toContain('Saved.');
  });

  it('Exit in "Still here?" after a save never says "Change nothing" or "Nothing was changed"', async () => {
    await boot(session());
    await openFromWorker();
    await pickStopAndConfirm();
    vi.spyOn(kioskApi, 'stoppedEarlier').mockResolvedValue(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    await flush(46_000);
    const dialog = q('[data-kiosk-still-here]');
    expect(dialog).toBeTruthy();
    expect(dialog?.textContent).not.toContain('Change nothing');
    fireEvent.click(q('.k-dialog-exit') as HTMLElement);
    await flush();
    expect(q('main[data-kiosk-screen="idle"]')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)|Change nothing/);
  });

  it('"This isn\'t me" after a save never says nothing was saved', async () => {
    await boot(session());
    await openFromWorker();
    await pickStopAndConfirm();
    vi.spyOn(kioskApi, 'stoppedEarlier').mockResolvedValue(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    fireEvent.click(screen.getByRole('button', { name: "This isn't me. Clear the screen." }));
    await flush();
    expect(q('main[data-kiosk-screen="idle"]')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
  });

  it('a time-out after a save says the stop time is saved, never "Nothing was changed"', async () => {
    await boot(session());
    await openFromWorker();
    await pickStopAndConfirm();
    vi.spyOn(kioskApi, 'stoppedEarlier').mockResolvedValue(saved());
    await tapEl(q('[data-kiosk-early-save]'));
    await flush(46_000);
    expect(q('[data-kiosk-still-here]')).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
    await flush(25_000);
    expect(q('main[data-kiosk-screen="idle"]')).toBeTruthy();
    expect(kioskApi.endSession).toHaveBeenCalled();
    expect(document.body.textContent).not.toMatch(/Nothing was (changed|saved)/);
  });

  it('locks Save again when the step changes, so a double tap on Next cannot save', async () => {
    await boot(session());
    await openFromWorker();
    const call = vi.spyOn(kioskApi, 'stoppedEarlier').mockResolvedValue(saved());
    await tapEl(q('[data-kiosk-early-next]'));
    expect(heading()).toBe('Save this stop time?');
    // The second tap of a double tap: Save just replaced Next and is locked.
    fireEvent.click(q('[data-kiosk-early-save]') as HTMLElement);
    await flush();
    expect(call).not.toHaveBeenCalled();
    await tapEl(q('[data-kiosk-early-save]'));
    expect(call).toHaveBeenCalledTimes(1);
  });

  it('Back walks back through the steps and then to the actions, with nothing saved', async () => {
    await boot(session());
    await openFromWorker();
    await pickStopAndConfirm();
    await tapEl(q('[data-kiosk-back]'));
    expect(heading()).toBe('When did you stop working?');
    await tapEl(q('[data-kiosk-back]'));
    expect(q('[data-kiosk-screen="worker"]')).toBeTruthy();
    expect(kioskApi.endSession).not.toHaveBeenCalled();
  });

  // jsdom has no matchMedia: this one is a 390 px portrait phone.
  it.each([
    ['three break types', { break_types: ['paid_rest', 'unpaid_meal', 'on_duty_meal'] as KioskWorker['break_types'] }],
    ['Switch work', {
      allowed_work_categories: [{ id: '40', name: 'Line cook' }, { id: '41', name: 'Prep' }],
      work_switch: { current_work_category: { id: '40', name: 'Line cook' }, segment_started_at: '2026-12-07T08:00:00+10:00', min_segment_seconds: 60 },
    } as Partial<KioskWorker>],
  ])('on a phone with %s, stays paired with Clock out on its row, clear of Exit', async (_name, over) => {
    window.matchMedia = ((query: string) => ({
      matches: query.includes('max-width: 599px') && !query.includes('max-height'), media: query,
      addEventListener: () => undefined, removeEventListener: () => undefined,
    })) as unknown as typeof window.matchMedia;
    await boot(session(over));
    const entry = q('[data-kiosk-action="stoppedEarlier"]');
    expect(entry).toBeTruthy();
    expect(entry?.previousElementSibling?.getAttribute('data-kiosk-action')).toBe('clockOut');
    expect(entry?.closest('.k-out-pair')).toBeTruthy();
    expect(entry?.closest('[data-band="B"]')).toBeNull();
    await openFromWorker();
    expect(heading()).toBe('When did you stop working?');
  });

  it('sits with Clock out while working, and with the go-home button on a break', async () => {
    await boot(session());
    expect(q('[data-kiosk-action="stoppedEarlier"]')?.previousElementSibling?.getAttribute('data-kiosk-action')).toBe('clockOut');
    cleanup();
    await boot(onLunch());
    expect(q('[data-kiosk-action="stoppedEarlier"]')?.previousElementSibling?.getAttribute('data-kiosk-action')).toBe('endBreakOut');
  });

  it('is offered only once there is an earlier minute to pick', () => {
    const worker = session().worker;
    const at = (iso: string): KioskWorker => ({ ...worker, stop_earlier: { earliest_stop_at: iso } });
    const now = Date.parse('2026-12-07T09:00:40+10:00');
    expect(canStopEarlier(at('2026-12-07T09:00:05+10:00'), now)).toBe(false);
    expect(canStopEarlier(at('2026-12-07T08:59:05+10:00'), now)).toBe(false);
    expect(canStopEarlier(at('2026-12-07T08:58:05+10:00'), now)).toBe(true);
    expect(canStopEarlier(worker, null)).toBe(false);
  });

  it('answers again when the earliest break end changes, but not on a tick', () => {
    const { worker } = onLunch();
    const breakEnd = (iso: string): KioskWorker => ({ ...worker, stop_earlier: { ...worker.stop_earlier!, earliest_break_end_at: iso } });
    const now = Date.parse(NOW);
    const { result, rerender } = renderHook(({ w, at }) => useStopEarlierOffered(w, at), { initialProps: { w: breakEnd(NOW), at: now } });
    expect(result.current).toBe(false);
    rerender({ w: breakEnd(NOW), at: now + 5 * 60_000 });
    expect(result.current).toBe(false);
    rerender({ w: breakEnd('2026-12-07T12:00:00+10:00'), at: now });
    expect(result.current).toBe(true);
  });

  it('is left off the actions right after a job change', async () => {
    await boot(session({ stop_earlier: { earliest_stop_at: NOW } }));
    expect(q('[data-kiosk-action="clockOut"]')).toBeTruthy();
    expect(q('[data-kiosk-action="stoppedEarlier"]')).toBeNull();
  });

  it('is not offered to a worker who is clocked out', async () => {
    await boot(session({ status: 'clocked_out', active_shift: null, stop_earlier: null }));
    expect(q('[data-kiosk-action="stoppedEarlier"]')).toBeNull();
  });
});
