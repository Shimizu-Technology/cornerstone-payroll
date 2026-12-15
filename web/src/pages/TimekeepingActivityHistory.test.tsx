// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import TimekeepingActivityHistory from '@/pages/TimekeepingActivityHistory';
import type { ActivityEvent, ActivityHistoryPage, TimekeepingActivityHistoryApi } from '@/services/timekeeping-activity-history';

vi.mock('@/lib/useGuamToday', () => ({ useGuamToday: () => '2026-12-19' }));
const saveBlob = vi.hoisted(() => vi.fn());
vi.mock('@/lib/save-blob', () => ({ saveBlob }));
const company = vi.hoisted(() => ({ id: 14 }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: company.id }) }));

function event(id: string, overrides: Partial<ActivityEvent> = {}): ActivityEvent {
  return {
    id, occurred_at: '2026-12-14T09:00:00+10:00', category: 'correction', category_label: 'Shift corrections', action: 'shift_corrected',
    action_label: 'Shift corrected', actor: { id: 1, name: 'Rosa Admin' }, worker: { id: 5, name: 'Ana Cruz' },
    review_group: { id: 3, name: 'North Group' }, shift_id: 11, channel: null, channel_label: null, detail: 'Revision 1: forgot to clock out',
    ...overrides,
  };
}

function page(events: ActivityEvent[], next: string | null = null, audience: 'staff' | 'supervisor' = 'staff'): ActivityHistoryPage {
  return {
    company_id: 14, timezone: 'Pacific/Guam', audience,
    filters: {
      categories: [{ key: 'correction', label: 'Shift corrections' }, { key: 'review', label: 'Review decisions' }],
      review_groups: [{ id: 3, name: 'North Group' }],
      actors: [{ id: 1, name: 'Rosa Admin' }],
      workers: [{ id: 5, name: 'Ana Cruz' }],
    },
    events,
    pagination: { next_cursor: next },
  };
}

function fakeApi(): TimekeepingActivityHistoryApi {
  return { list: vi.fn(), exportCsv: vi.fn() };
}

describe('TimekeepingActivityHistory', () => {
  beforeEach(() => { vi.resetAllMocks(); company.id = 14; });
  afterEach(cleanup);

  it('lists events with who made them and loads more pages', async () => {
    const api = fakeApi();
    vi.mocked(api.list)
      .mockResolvedValueOnce(page([event('correction:1')], 'cursor-2'))
      .mockResolvedValueOnce(page([event('decision:9', { action_label: 'Shift approved', actor: { id: 2, name: 'Marco North' } })]));
    render(<TimekeepingActivityHistory historyApi={api} />);

    const table = await screen.findByRole('table');
    expect(within(table).getByText('Shift corrected')).toBeTruthy();
    expect(within(table).getByText('Rosa Admin')).toBeTruthy();
    expect(api.list).toHaveBeenCalledWith(expect.objectContaining({ from_date: '2026-12-06', to_date: '2026-12-19' }));

    fireEvent.click(screen.getByRole('button', { name: 'Load more activity' }));
    expect(await screen.findByText('Marco North')).toBeTruthy();
    expect(api.list).toHaveBeenLastCalledWith(expect.any(Object), 'cursor-2');
    expect(screen.queryByRole('button', { name: 'Load more activity' })).toBeNull();
  });

  it('filters, searches after a pause and downloads the same view as CSV', async () => {
    const api = fakeApi();
    vi.mocked(api.list).mockResolvedValue(page([event('correction:1')]));
    vi.mocked(api.exportCsv).mockResolvedValue({ blob: new Blob(['x']), filename: 'timekeeping-activity.csv' });
    render(<TimekeepingActivityHistory historyApi={api} />);
    await screen.findByRole('table');

    fireEvent.change(screen.getByLabelText('What changed'), { target: { value: 'review' } });
    fireEvent.change(screen.getByLabelText('Who made it'), { target: { value: '1' } });
    fireEvent.change(screen.getByLabelText('Worker'), { target: { value: '5' } });
    fireEvent.change(screen.getByLabelText('Search'), { target: { value: 'forgot' } });
    await waitFor(() => expect(api.list).toHaveBeenLastCalledWith(expect.objectContaining({
      category: 'review', actor_user_id: 1, employee_id: 5, q: 'forgot',
    })));

    fireEvent.click(screen.getByRole('button', { name: /Download this view/ }));
    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'timekeeping-activity.csv'));
    expect(api.exportCsv).toHaveBeenCalledWith(expect.objectContaining({ category: 'review', actor_user_id: 1, employee_id: 5, q: 'forgot' }));
    expect(await screen.findByText('Activity CSV downloaded.')).toBeTruthy();
  });

  it('shows empty, refused and failed downloads plainly', async () => {
    const api = fakeApi();
    vi.mocked(api.list).mockResolvedValue(page([], null, 'supervisor'));
    vi.mocked(api.exportCsv).mockRejectedValue(new ApiError('big', 422, undefined, { code: 'export_too_large', error: 'This view has more than 5000 events. Narrow the dates or filters.' }));
    render(<TimekeepingActivityHistory audience="supervisor" historyApi={api} />);
    expect(await screen.findByText('No activity matches these filters.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /Download this view/ }));
    expect(await screen.findByText('This view has more than 5000 events. Narrow the dates or filters.')).toBeTruthy();
    cleanup();

    vi.mocked(api.list).mockRejectedValue(new ApiError('no', 403, undefined, { code: 'review_group_unauthorized', error: 'You are not assigned to the requested review group.' }));
    render(<TimekeepingActivityHistory historyApi={api} />);
    expect(await screen.findByText('You are not assigned to the requested review group.')).toBeTruthy();
  });
  it('keeps the rows on screen, dimmed, while a changed filter reloads', async () => {
    const api = fakeApi();
    let resolveReload: (value: ActivityHistoryPage) => void = () => undefined;
    vi.mocked(api.list)
      .mockResolvedValueOnce(page([event('correction:1')]))
      .mockImplementationOnce(() => new Promise<ActivityHistoryPage>((resolve) => { resolveReload = resolve; }));
    render(<TimekeepingActivityHistory historyApi={api} />);
    await screen.findByRole('table');

    fireEvent.change(screen.getByLabelText('What changed'), { target: { value: 'review' } });
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
    expect(screen.getByRole('table')).toBeTruthy();
    expect(screen.queryByText('Loading activity…')).toBeNull();
    expect(screen.getByRole('table').closest('[aria-busy="true"]')).toBeTruthy();

    resolveReload(page([event('decision:2', { action_label: 'Shift approved' })]));
    expect(await screen.findByText('Shift approved')).toBeTruthy();
    expect(screen.getByRole('table').closest('[aria-busy="true"]')).toBeNull();
  });

  it('shows a load-more failure below the button and keeps filter options from a page without them', async () => {
    const api = fakeApi();
    vi.mocked(api.list)
      .mockResolvedValueOnce(page([event('correction:1')], 'cursor-2'))
      .mockRejectedValueOnce(new ApiError('boom', 500, undefined, { error: 'More activity did not load.' }))
      .mockResolvedValueOnce({ ...page([event('decision:9', { action_label: 'Shift approved' })]), filters: null });
    render(<TimekeepingActivityHistory historyApi={api} />);
    await screen.findByRole('table');

    fireEvent.click(screen.getByRole('button', { name: 'Load more activity' }));
    const alert = await screen.findByRole('alert');
    const retry = screen.getByRole('button', { name: 'Try again' });
    expect(retry.compareDocumentPosition(alert) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

    fireEvent.click(retry);
    expect(await screen.findByText('Shift approved')).toBeTruthy();
    expect(within(screen.getByLabelText('Who made it')).getByText('Rosa Admin')).toBeTruthy();
  });

  it('forgets a pending load-more when the filters change', async () => {
    const api = fakeApi();
    vi.mocked(api.list)
      .mockResolvedValueOnce(page([event('correction:1')], 'cursor-2'))
      .mockImplementationOnce(() => new Promise<ActivityHistoryPage>(() => undefined))
      .mockResolvedValueOnce(page([event('decision:2', { action_label: 'Shift approved' })], 'cursor-9'));
    render(<TimekeepingActivityHistory historyApi={api} />);
    await screen.findByRole('table');

    fireEvent.click(screen.getByRole('button', { name: 'Load more activity' }));
    await waitFor(() => expect((screen.getByRole('button', { name: 'Load more activity' }) as HTMLButtonElement).disabled).toBe(true));

    fireEvent.change(screen.getByLabelText('What changed'), { target: { value: 'review' } });
    expect(await screen.findByText('Shift approved')).toBeTruthy();
    const more = screen.getByRole('button', { name: 'Load more activity' }) as HTMLButtonElement;
    expect(more.disabled).toBe(false);
    expect(more.getAttribute('aria-busy')).toBeNull();
  });

  it('starts over when the company changes', async () => {
    const api = fakeApi();
    vi.mocked(api.list).mockResolvedValue(page([event('correction:1')], 'cursor-2'));
    const { rerender } = render(<TimekeepingActivityHistory historyApi={api} />);
    await screen.findByRole('table');
    fireEvent.change(screen.getByLabelText('What changed'), { target: { value: 'review' } });
    await waitFor(() => expect(api.list).toHaveBeenLastCalledWith(expect.objectContaining({ category: 'review' })));

    company.id = 15;
    rerender(<TimekeepingActivityHistory historyApi={api} />);
    await waitFor(() => expect(api.list).toHaveBeenLastCalledWith(expect.objectContaining({ category: undefined })));
    await screen.findByRole('table');
    expect((screen.getByLabelText('What changed') as HTMLSelectElement).value).toBe('');
  });

  it('silently polls every 30s preserving active filters and loaded pagination without dimming or flashing errors', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const api = fakeApi();
      let resolveSilentPoll!: (value: ActivityHistoryPage) => void;
      vi.mocked(api.list)
        .mockResolvedValueOnce(page([event('correction:1')], 'cursor-2'))
        .mockResolvedValueOnce(page([event('correction:1', { detail: 'Filtered page 1' })], 'cursor-2'))
        .mockResolvedValueOnce(page([event('decision:9', { action_label: 'Older event', actor: { id: 2, name: 'Marco North' } })], 'cursor-3'))
        .mockImplementationOnce(() => new Promise<ActivityHistoryPage>((resolve) => { resolveSilentPoll = resolve; }))
        .mockRejectedValueOnce(new Error('Background outage'));

      render(<TimekeepingActivityHistory historyApi={api} />);
      await screen.findByRole('table');

      fireEvent.change(screen.getByLabelText('What changed'), { target: { value: 'review' } });
      await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));

      fireEvent.click(screen.getByRole('button', { name: 'Load more activity' }));
      expect(await screen.findByText('Marco North')).toBeTruthy();
      expect(api.list).toHaveBeenCalledTimes(3);

      // Advance 30s: triggers silent poll with active filter without setting aria-busy or showing loading text.
      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(api.list).toHaveBeenCalledTimes(4);
      expect(api.list).toHaveBeenLastCalledWith(expect.objectContaining({ category: 'review' }));
      expect(screen.queryByText('Loading activity…')).toBeNull();
      expect(screen.getByRole('table').closest('[aria-busy="true"]')).toBeNull();

      await act(async () => {
        resolveSilentPoll(page([
          event('decision:12', { action_label: 'Newest live event', actor: { id: 3, name: 'Lina Live' } }),
          event('correction:1', { detail: 'Filtered page 1' }),
        ], 'cursor-2'));
      });
      expect(await screen.findByText('Newest live event')).toBeTruthy();
      // Previously paginated older row and next-page Load more button are preserved.
      expect(screen.getByText('Marco North')).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Load more activity' })).toBeTruthy();

      // Background poll failure stays silent and preserves existing rows.
      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(api.list).toHaveBeenCalledTimes(5);
      expect(screen.getByText('Newest live event')).toBeTruthy();
      expect(screen.queryByText('Background outage')).toBeNull();
    } finally {
      vi.useRealTimers();
    }
  });
});
