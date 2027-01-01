// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { notifyTimekeepingLiveChange } from '@/lib/timekeeping-live-refresh';
import { ApiError } from '@/services/api';
import type { WhosWorkingBoardData, WhosWorkingShiftRow } from '@/services/timekeeping-today';
import { WhosInNowSection, WhosInNowStrip } from './WhosInNow';
import { WhosWorkingBoard } from './WhosWorkingBoard';

const row = (id: string, full_name: string, status: 'working' | 'on_break' = 'working'): WhosWorkingShiftRow => ({
  employee_id: Number(id), full_name, shift_id: id, status, clocked_in_at: '2026-12-17T08:00:00+10:00', elapsed_seconds: 7200,
  worked_seconds_so_far: 7200, on_break_since: status === 'on_break' ? '2026-12-17T09:50:00+10:00' : null,
  break_elapsed_seconds: status === 'on_break' ? 600 : null, break_type: status === 'on_break' ? 'unpaid_meal' : null,
  work_category_id: null, work_category_name: null, site_name: null, stale: false, stale_reason: null, attendance: null,
});

const board = (working: WhosWorkingShiftRow[], over: Partial<WhosWorkingBoardData> = {}): WhosWorkingBoardData => ({
  company_id: 14, timezone: 'Pacific/Guam', as_of: '2026-12-17T10:00:00+10:00', work_date: '2026-12-17', review_groups_assigned: true,
  working,
  scheduled_not_clocked_in: [{
    employee_id: 9, full_name: 'Lena Late', state: 'late',
    scheduled_shift: { id: '1', work_date: '2026-12-17', starts_at: '2026-12-17T09:00:00+10:00', ends_at: '2026-12-17T17:00:00+10:00', duration_seconds: 28800 },
  }],
  summary: { working_count: 0, on_break_count: 0, starting_count: 0, late_count: 1, missed_count: 0, upcoming_count: 0 },
  ...over,
});

afterEach(cleanup);

describe("Who's in now", () => {
  it('shows one line of counts and names with a way to the full board, and refreshes after a punch', async () => {
    const load = vi.fn()
      .mockResolvedValueOnce(board([row('1', 'Ana Cruz'), row('2', 'Ben Santos', 'on_break')]))
      .mockResolvedValue(board([row('1', 'Ana Cruz')]));
    render(<MemoryRouter><WhosInNowStrip load={load} todayPath="/supervisor/today" /></MemoryRouter>);
    const strip = await screen.findByTestId('whos-in-now-strip');
    await waitFor(() => expect(strip.textContent).toContain('1 working · 1 on break · 1 late or not in'));
    expect(strip.textContent).toContain('Ana Cruz, Ben Santos (break)');
    expect(screen.getByRole('link', { name: 'See everyone' }).getAttribute('href')).toBe('/supervisor/today');

    act(() => notifyTimekeepingLiveChange('clock_out'));
    await waitFor(() => expect(strip.textContent).toContain('1 working · 0 on break'));
    expect(strip.textContent).not.toContain('Ben Santos');
  });

  const leftOpen = { ...row('3', 'Cal Forgot'), clocked_in_at: '2026-12-16T13:00:00+10:00', stale: true, stale_reason: 'overdue_auto_close' as const };

  it('puts a shift left open and its fix in the one-line strip, and first on the board', async () => {
    const onFix = vi.fn();
    const data = board([row('1', 'Ana Cruz'), leftOpen]);
    const strip = render(<MemoryRouter><WhosInNowStrip load={vi.fn().mockResolvedValue(data)} todayPath="/today" onFixClockOut={onFix} /></MemoryRouter>);
    expect((await screen.findByTestId('forgotten-clock-out')).textContent).toContain('Started yesterday at 1:00 PM. May have forgotten to clock out.');
    fireEvent.click(screen.getByRole('button', { name: 'Fix clock-out for Cal Forgot' }));
    expect(onFix.mock.calls[0][0]).toMatchObject({ full_name: 'Cal Forgot' });
    strip.unmount();

    render(<WhosWorkingBoard data={data} onFixClockOut={onFix} />);
    expect(Array.from(screen.getByRole('list', { name: 'Working now' }).querySelectorAll(':scope > li')).map((item) => item.textContent?.match(/Ana Cruz|Cal Forgot/)?.[0]))
      .toEqual(['Cal Forgot', 'Ana Cruz']);
  });

  it('shows a firm owner in no review group who is in, and nothing to anyone else in none', async () => {
    const owner = render(<MemoryRouter><WhosInNowStrip load={vi.fn().mockResolvedValue(board([{ ...row('1', 'Ana Cruz'), view_only: true }], { review_groups_assigned: false, whole_team: true }))} todayPath="/today" /></MemoryRouter>);
    expect((await screen.findByTestId('whos-in-now-strip')).textContent).toContain('Ana Cruz');
    owner.unmount();
    const other = render(<MemoryRouter><WhosInNowStrip load={vi.fn().mockResolvedValue(board([], { review_groups_assigned: false }))} todayPath="/today" /></MemoryRouter>);
    await waitFor(() => expect(other.container.textContent).toBe(''));
  });

  it("tells a firm owner in no review group who's on a break, not which one, and claims nothing about who's late", () => {
    const viewOnly = (id: string, name: string, status: 'working' | 'on_break') => ({ employee_id: Number(id), full_name: name, shift_id: id, status,
      clocked_in_at: '2026-12-17T08:00:00+10:00', elapsed_seconds: 7200, work_category_name: 'Line cook', view_only: true });
    const data = board([viewOnly('1', 'Ana Cruz', 'working'), viewOnly('2', 'Ben Santos', 'on_break')], { review_groups_assigned: false, whole_team: true, scheduled_not_clocked_in: [] });
    const view = render(<WhosWorkingBoard data={data} />);
    expect(screen.getAllByRole('heading', { level: 3 }).map((heading) => heading.textContent)).toEqual(['Working now', 'On break']);
    expect(screen.queryByText(/Late or not in|Everyone scheduled/)).toBeNull();
    const ben = screen.getByText('Ben Santos').closest('li')!;
    expect(ben.textContent).toContain('In for 2h');
    expect(ben.textContent).not.toMatch(/break|lunch/i);

    view.rerender(<WhosWorkingBoard data={{ ...data, review_groups_assigned: true }} />);
    expect(screen.getByText('Late or not in only counts people whose time you review.')).toBeTruthy();
  });

  it.each([404, 403])('shows nothing when the board is not available here (%s)', async (status) => {
    const load = vi.fn().mockRejectedValue(new ApiError('No', status, undefined, { code: 'module_switched_off' }));
    const view = render(<MemoryRouter><WhosInNowStrip load={load} /></MemoryRouter>);
    await waitFor(() => expect(view.container.textContent).toBe(''));
    act(() => notifyTimekeepingLiveChange('clock_in'));
    expect(load).toHaveBeenCalledTimes(1);
  });

  it('offers a retry after a failed first load, and keeps the last names when a later refresh fails', async () => {
    const load = vi.fn()
      .mockRejectedValueOnce(new ApiError('Down', 503))
      .mockResolvedValueOnce(board([row('1', 'Ana Cruz')]))
      .mockRejectedValue(new ApiError('Down', 503));
    render(<WhosInNowSection load={load} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('Ana Cruz')).toBeTruthy();
    expect(screen.getByRole('heading', { level: 2, name: "Who's in now" })).toBeTruthy();
    expect(screen.getAllByRole('heading', { level: 3 }).map((heading) => heading.textContent)).toEqual(['Working now', 'On break', 'Late or not in']);

    act(() => notifyTimekeepingLiveChange('clock_in'));
    expect(await screen.findByText(/last refresh didn.t go through/)).toBeTruthy();
    expect(screen.getByText('Ana Cruz')).toBeTruthy();
  });

  it('keeps the names on the strip when a refresh fails, and refreshes again with the page', async () => {
    const load = vi.fn()
      .mockResolvedValueOnce(board([row('1', 'Ana Cruz')]))
      .mockRejectedValueOnce(new ApiError('Down', 503))
      .mockResolvedValue(board([row('2', 'Ben Santos')]));
    const view = render(<WhosInNowStrip load={load} refreshToken={0} />);
    expect(await screen.findByText('Ana Cruz')).toBeTruthy();
    expect(load).toHaveBeenCalledTimes(1);

    view.rerender(<WhosInNowStrip load={load} refreshToken={1} />);
    expect((await screen.findByRole('status')).textContent).toMatch(/last refresh didn.t go through/);
    expect(screen.getByText('Ana Cruz')).toBeTruthy();

    view.rerender(<WhosInNowStrip load={load} refreshToken={2} />);
    expect(await screen.findByText('Ben Santos')).toBeTruthy();
    expect(screen.queryByRole('status')).toBeNull();
  });

  it('asks once more when a punch lands while an earlier request is still on its way', async () => {
    let answerFirst: (data: WhosWorkingBoardData) => void = () => undefined;
    const load = vi.fn()
      .mockImplementationOnce(() => new Promise<WhosWorkingBoardData>((resolve) => { answerFirst = resolve; }))
      .mockResolvedValue(board([row('1', 'Ana Cruz')]));
    render(<WhosInNowStrip load={load} />);
    act(() => { notifyTimekeepingLiveChange('clock_in'); notifyTimekeepingLiveChange('clock_in'); });
    expect(load).toHaveBeenCalledTimes(1);
    await act(async () => answerFirst(board([])));
    expect(await screen.findByText('Ana Cruz')).toBeTruthy();
    expect(load).toHaveBeenCalledTimes(2);
  });
});
