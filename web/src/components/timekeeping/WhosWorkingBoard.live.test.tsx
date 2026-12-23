// @vitest-environment jsdom
import { act, cleanup, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { WhosWorkingBoardData, WhosWorkingShiftRow } from '@/services/timekeeping-today';
import { WhosInNowSection } from './WhosInNow';
import { WhosWorkingBoard } from './WhosWorkingBoard';

const row = (id: string, full_name: string, over: Partial<WhosWorkingShiftRow> = {}): WhosWorkingShiftRow => ({
  employee_id: Number(id), full_name, shift_id: id, status: 'working', clocked_in_at: '2026-12-17T06:48:00+10:00', elapsed_seconds: 11_510,
  worked_seconds_so_far: 11_510, on_break_since: null, break_elapsed_seconds: null, break_type: null,
  work_category_id: null, work_category_name: null, site_name: null, stale: false, stale_reason: null, attendance: null,
  ...over,
});

const onLunch = (id: string, full_name: string, breakSeconds: number) => row(id, full_name, {
  status: 'on_break', on_break_since: '2026-12-17T09:50:00+10:00', break_elapsed_seconds: breakSeconds, break_type: 'unpaid_meal',
});

const board = (working: WhosWorkingShiftRow[]): WhosWorkingBoardData => ({
  company_id: 14, timezone: 'Pacific/Guam', as_of: '2026-12-17T10:00:00+10:00', work_date: '2026-12-17', review_groups_assigned: true,
  working, scheduled_not_clocked_in: [],
  summary: { working_count: 0, on_break_count: 0, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
});

function setVisibility(state: 'visible' | 'hidden') {
  Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => state });
  document.dispatchEvent(new Event('visibilitychange'));
}

const durationOf = (name: string) => {
  const item = screen.getByText(name).closest('li')!;
  return within(item).getByTestId('board-live-duration').textContent;
};

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date', 'performance'] });
  setVisibility('visible');
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  setVisibility('visible');
});

describe("Who's working board: live durations", () => {
  it('counts "In for" and a lunch up between polls', () => {
    render(<WhosWorkingBoard data={board([row('1', 'Ana Cruz'), onLunch('2', 'Ben Santos', 590)])} />);
    expect(durationOf('Ana Cruz')).toBe('3h 11m');
    expect(durationOf('Ben Santos')).toBe('9m');
    expect(screen.getByText(/Lunch since/)).toBeTruthy();
    act(() => { vi.advanceTimersByTime(10_100); });
    expect(durationOf('Ana Cruz')).toBe('3h 12m');
    expect(durationOf('Ben Santos')).toBe('10m');
    act(() => { vi.advanceTimersByTime(120_000); });
    expect(durationOf('Ana Cruz')).toBe('3h 14m');
    expect(durationOf('Ben Santos')).toBe('12m');
  });

  it('works a break out from its start when the answer has no break count', () => {
    // as_of 10:00, lunch since 9:50: 10 minutes, not 0.
    render(<WhosWorkingBoard data={board([{ ...onLunch('2', 'Ben Santos', 0), break_elapsed_seconds: null }])} />);
    expect(durationOf('Ben Santos')).toBe('10m');
  });

  it('shows a manager moving the clock-in a minute on the next poll', () => {
    const { rerender } = render(<WhosWorkingBoard data={board([row('1', 'Ana Cruz', { elapsed_seconds: 11_530 })])} />);
    expect(durationOf('Ana Cruz')).toBe('3h 12m');
    rerender(<WhosWorkingBoard data={board([row('1', 'Ana Cruz', { elapsed_seconds: 11_470, clocked_in_at: '2026-12-17T06:49:00+10:00' })])} />);
    expect(durationOf('Ana Cruz')).toBe('3h 11m');
  });

  it('keeps a stable spoken label beside the number', () => {
    render(<WhosWorkingBoard data={board([row('1', 'Ana Cruz'), onLunch('2', 'Ben Santos', 590)])} />);
    expect(screen.getByText('Ana Cruz').closest('li')!.querySelector('.sr-only')?.textContent).toBe('In for ');
    expect(screen.getByText('Ben Santos').closest('li')!.querySelector('.sr-only')?.textContent).toBe('Break so far ');
    expect(screen.getByTestId('whos-working-board').querySelector('[aria-live]')).toBeNull();
  });

  it('rebases on each poll without stepping backwards', () => {
    const { rerender } = render(<WhosWorkingBoard data={board([row('1', 'Ana Cruz')])} />);
    act(() => { vi.advanceTimersByTime(15_000); });
    expect(durationOf('Ana Cruz')).toBe('3h 12m');
    // The next poll says 11,515 s (a few seconds behind what is shown): it never steps back to 11m.
    rerender(<WhosWorkingBoard data={board([row('1', 'Ana Cruz', { elapsed_seconds: 11_515 })])} />);
    expect(durationOf('Ana Cruz')).toBe('3h 12m');
    // A worker who started lunch moves group and shows the lunch's own count.
    rerender(<WhosWorkingBoard data={board([onLunch('1', 'Ana Cruz', 5)])} />);
    expect(durationOf('Ana Cruz')).toBe('< 1m');
  });
});

describe("Who's in now: live durations", () => {
  it('ticks between its 15 second polls and stops while the tab is hidden', async () => {
    const load = vi.fn().mockImplementation(async () => board([row('1', 'Ana Cruz')]));
    render(<WhosInNowSection load={load} />);
    await act(async () => { await vi.advanceTimersByTimeAsync(0); });
    expect(durationOf('Ana Cruz')).toBe('3h 11m');
    expect(load).toHaveBeenCalledTimes(1);

    await act(async () => { await vi.advanceTimersByTimeAsync(10_100); });
    expect(durationOf('Ana Cruz')).toBe('3h 12m');

    act(() => { setVisibility('hidden'); });
    await act(async () => { await vi.advanceTimersByTimeAsync(600_000); });
    const callsWhileHidden = load.mock.calls.length;
    expect(durationOf('Ana Cruz')).toBe('3h 12m');

    // Visible again: the board re-reads and the number is right at once.
    load.mockImplementation(async () => board([row('1', 'Ana Cruz', { elapsed_seconds: 12_130 })]));
    await act(async () => { setVisibility('visible'); await vi.advanceTimersByTimeAsync(0); });
    expect(load.mock.calls.length).toBeGreaterThan(callsWhileHidden);
    expect(durationOf('Ana Cruz')).toBe('3h 22m');
  });
});
