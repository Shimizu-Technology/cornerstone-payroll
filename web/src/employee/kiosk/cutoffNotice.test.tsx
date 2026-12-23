// @vitest-environment jsdom
// #879: the cutoff notice on the kiosk worker screen. It shows with the session, never stands
// between the worker and a punch, and acknowledging keeps the row's place.
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { KioskScreen } from '../kiosk';
import { KIOSK_DEVICE_TOKEN_STORAGE_KEY, KioskApiError, kioskApi, type KioskCutoffNotice, type KioskSessionResponse } from '../kiosk-api';
import { INPUT_LOCK_MS, LANDING_GUARD_MS } from './tapGuard';

const FAKE_TIMERS: Parameters<typeof vi.useFakeTimers>[0] = { toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'performance'] };
const TZ = 'Pacific/Guam';
const NOW = '2026-12-17T09:00:00+10:00';
const device = {
  id: '10', name: 'Counter Tablet', company_name: 'Harbor Finch Kitchen', site_id: '5', site_name: 'Kitchen Main',
  timezone: TZ, paired_at: '2026-12-01T08:00:00+10:00', expires_at: '2027-01-04T08:00:00+10:00',
};
const NOTICE: KioskCutoffNotice = {
  notice_id: '143.0.1797490800', stage: '24h', cutoff_at: '2026-12-17T17:00:00+10:00', time_zone: TZ,
  period: { start_date: '2026-12-01', end_date: '2026-12-15' }, acknowledged: false,
};

function session(notice: KioskCutoffNotice | null = NOTICE): KioskSessionResponse {
  return {
    session_token: 'ses-luis', expires_at: '2026-12-17T09:02:00+10:00', ttl_seconds: 120, timezone: TZ, server_now: NOW,
    local_date: '2026-12-17', site: { id: '5', name: 'Kitchen Main', timezone: TZ },
    worker: {
      id: 'w-luis', display_name: 'Luis R.', status: 'clocked_out', active_shift: null, active_break: null, last_action_problem: null,
      assignment_version: 3, allowed_work_categories: [{ id: '41', name: 'Line cook', code: 'LC' }], break_types: ['paid_rest'],
    },
    session_max_expires_at: '2026-12-17T09:15:00+10:00',
    commit_grant: { token: 'grant-luis', expires_at: '2026-12-17T09:20:00+10:00' },
    ...(notice ? { cutoff_notice: notice } : {}),
  };
}

async function flush(ms = 0) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

async function tap(name: string | RegExp) {
  await flush(INPUT_LOCK_MS);
  fireEvent.click(screen.getByRole('button', { name }));
  await flush();
}

let startSession: MockInstance<typeof kioskApi.startSession>;

async function signInAgain(res: KioskSessionResponse) {
  startSession.mockResolvedValueOnce(res);
  for (const digit of '246813') {
    fireEvent.click(screen.getByRole('button', { name: digit }));
    vi.advanceTimersByTime(200);
  }
  await tap('Continue');
}

async function bootAndSignIn(res: KioskSessionResponse) {
  vi.useFakeTimers(FAKE_TIMERS);
  window.localStorage.setItem(KIOSK_DEVICE_TOKEN_STORAGE_KEY, 'dev-1');
  vi.spyOn(kioskApi, 'status').mockResolvedValue({
    device, timezone: TZ, server_now: NOW, local_date: '2026-12-17',
    identification: { mode: 'pin_only', pin_length: 6 }, break_types: ['paid_rest'], lock: { state: 'open' },
    renew_by: device.expires_at, phone_clock_allowed: true,
  });
  startSession = vi.spyOn(kioskApi, 'startSession').mockResolvedValueOnce(res);
  vi.spyOn(kioskApi, 'endSession').mockResolvedValue({ ended: true });
  vi.spyOn(kioskApi, 'sendIntent').mockResolvedValue({});
  render(<KioskScreen />);
  await flush();
  for (const digit of '246813') {
    fireEvent.click(screen.getByRole('button', { name: digit }));
    vi.advanceTimersByTime(200);
  }
  await tap('Continue');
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

describe('kiosk cutoff notice (#879)', () => {
  it('shows the notice beside the actions and keeps Clock in usable before it is acknowledged', async () => {
    const ack = vi.spyOn(kioskApi, 'acknowledgeCutoffNotice');
    await bootAndSignIn(session());
    expect(screen.getByText('Time cutoff for Dec 1–15 is Thu, Dec 17, 5:00 PM.')).toBeTruthy();
    const clockIn = screen.getByRole('button', { name: 'Clock in, Working as Line cook' }) as HTMLButtonElement;
    expect(clockIn.disabled).toBe(false);
    expect(ack).not.toHaveBeenCalled();
  });

  it('acknowledges with the session and swaps the button for a same-row confirmation', async () => {
    const ack = vi.spyOn(kioskApi, 'acknowledgeCutoffNotice').mockResolvedValue({ cutoff_notice: { ...NOTICE, acknowledged: true } });
    await bootAndSignIn(session());
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await flush();
    expect(ack).toHaveBeenCalledWith('dev-1', 'ses-luis', NOTICE);
    expect(screen.getByText('Marked as read.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Got it' })).toBeNull();
  });

  it('keeps the button after a failed acknowledgment and shows nothing for an already acknowledged or absent notice', async () => {
    vi.spyOn(kioskApi, 'acknowledgeCutoffNotice').mockRejectedValue(new Error('offline'));
    await bootAndSignIn(session());
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await flush();
    expect(screen.getByRole('button', { name: 'Got it' })).toBeTruthy();
    cleanup();
    vi.useRealTimers();

    await bootAndSignIn(session({ ...NOTICE, stage: '4h', acknowledged: true }));
    expect(screen.getByText('Time cutoff for Dec 1–15 is soon, Thu, Dec 17, 5:00 PM.')).toBeTruthy();
    expect(screen.getByText('Marked as read.')).toBeTruthy();
    cleanup();
    vi.useRealTimers();

    await bootAndSignIn(session({ ...NOTICE, stage: 'locked', acknowledged: false }));
    expect(screen.getByText('Time cutoff for Dec 1–15 has passed.')).toBeTruthy();
    expect(screen.getByText('You can still clock in and out. Tell your manager about any missed punch.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Clock in, Working as Line cook' }) as HTMLButtonElement).disabled).toBe(false);
    cleanup();
    vi.useRealTimers();

    await bootAndSignIn(session(null));
    expect(document.querySelector('[data-kiosk-cutoff]')).toBeNull();
  });

  it.each([1, 3, 0, undefined])('shows only positive approval counts without a cutoff (%s)', async (count) => {
    const res = session(null);
    if (count !== undefined) res.waiting_for_approval = { ...NOTICE, count, cutoff_passed: false };
    await bootAndSignIn(res);
    const line = screen.queryByText(/waiting for approval/);
    if (!count) {
      expect(line).toBeNull();
      return;
    }
    expect(line?.textContent).toBe(count === 1 ? '1 shift waiting for approval.' : '3 shifts waiting for approval.');
    expect(document.querySelector('[data-band="A"]')!.compareDocumentPosition(line!) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  // jsdom has no matchMedia, so these layouts are portrait tablets: the notice may not displace band A.
  it('on a portrait tablet sits below Clock in, never in the information column above it (UI-07)', async () => {
    await bootAndSignIn(session());
    const notice = document.querySelector('[data-kiosk-cutoff="24h"]')!;
    expect(notice.closest('[data-kiosk-zone="action"]')).toBeTruthy();
    expect(document.querySelector('[data-kiosk-zone="info"] [data-kiosk-cutoff]')).toBeNull();
    const bandA = document.querySelector('[data-band="A"]')!;
    expect(bandA.compareDocumentPosition(notice) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('on a landscape tablet keeps the notice in the information column beside the actions', async () => {
    window.matchMedia = ((query: string) => ({
      matches: query.includes('orientation: landscape'), media: query, addEventListener: () => undefined, removeEventListener: () => undefined,
    })) as unknown as typeof window.matchMedia;
    await bootAndSignIn({ ...session(), waiting_for_approval: { ...NOTICE, count: 2, cutoff_passed: false } });
    expect(screen.getByText('2 shifts waiting for approval.').closest('[data-kiosk-zone="info"]')).toBeTruthy();
    expect(document.querySelectorAll('[data-kiosk-cutoff]')).toHaveLength(1);
    expect(document.querySelector('[data-kiosk-zone="info"] [data-kiosk-cutoff="24h"]')).toBeTruthy();
    expect(document.querySelector('[data-kiosk-zone="action"] [data-kiosk-cutoff]')).toBeNull();
  });

  it('remembers the acknowledgment across the screens that replace the worker screen, and never carries it to the next worker', async () => {
    vi.spyOn(kioskApi, 'acknowledgeCutoffNotice').mockResolvedValue({ cutoff_notice: { ...NOTICE, acknowledged: true } });
    const working = session();
    working.worker = {
      ...working.worker, status: 'working', allowed_work_categories: [], break_types: ['paid_rest', 'unpaid_meal'],
      active_shift: {
        id: '201', status: 'working', timezone: TZ, clocked_in_at: '2026-12-17T08:48:00+10:00', clocked_out_at: null,
        clock_in_work_date: '2026-12-17', clock_out_work_date: null, workweek_started_on: '2026-12-13', crosses_midnight: false,
        worked_seconds: null, open_check: { state: 'ok' },
      },
    };
    await bootAndSignIn(working);
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await flush();
    expect(screen.getByText('Marked as read.')).toBeTruthy();

    // A short shift asks its own question before clocking out, which replaces the worker screen.
    await tap('Clock out');
    expect(screen.getByRole('heading', { name: 'This shift is only 12 min.' })).toBeTruthy();
    expect(document.querySelector('[data-kiosk-cutoff]')).toBeNull();
    await tap('Go back');
    expect(screen.getByText('Marked as read.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Got it' })).toBeNull();

    // The next worker's session is a different token: the same notice asks again.
    await tap(/^Exit/);
    await flush(LANDING_GUARD_MS);
    await signInAgain({ ...session(), session_token: 'ses-ana' });
    expect(screen.getByRole('button', { name: 'Got it' })).toBeTruthy();
  });

  it('hides a notice the server says has changed instead of leaving a stale button', async () => {
    const ack = vi.spyOn(kioskApi, 'acknowledgeCutoffNotice')
      .mockRejectedValue(new KioskApiError('The cutoff notice changed.', 409, 'notice_changed'));
    await bootAndSignIn(session());
    fireEvent.click(screen.getByRole('button', { name: 'Got it' }));
    await flush();
    expect(ack).toHaveBeenCalledTimes(1);
    expect(document.querySelector('[data-kiosk-cutoff]')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Got it' })).toBeNull();
    expect((screen.getByRole('button', { name: 'Clock in, Working as Line cook' }) as HTMLButtonElement).disabled).toBe(false);
  });
});
