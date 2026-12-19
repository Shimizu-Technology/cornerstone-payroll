// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { ShiftChangeRequestsPanel } from './ShiftChangeRequestsPanel';
import type { ShiftChangeRequestItem, TimekeepingReviewsApi } from '@/services/timekeeping-reviews';

const request: ShiftChangeRequestItem = {
  id: '55',
  shift_id: '801',
  employee_id: '9',
  worker_name: 'Demo Worker',
  status: 'pending',
  reason: 'Left at 11:30',
  original: { clocked_in_at: '2026-12-04T22:00:00Z', clocked_out_at: '2026-12-05T02:00:00Z', unpaid_break_seconds: 0 },
  requested_clocked_in_at: '2026-12-04T22:00:00Z',
  requested_clocked_out_at: '2026-12-05T01:30:00Z',
  requested_unpaid_break_seconds: 1800,
  requested_at: '2026-12-06T00:00:00Z',
  decided_at: null,
  decided_by_name: null,
  decision_reason: null,
  source_revision: { correction_revision: 0, decision_number: 0, revision_token: 'tok-1' },
};

function mockApi(canDecide: boolean, rows: ShiftChangeRequestItem[] = [request]) {
  return {
    listChangeRequests: vi.fn(async () => ({ status: 'pending', can_decide: canDecide, requests: rows })),
    approveChangeRequest: vi.fn(async () => ({ change_request: { ...request, status: 'approved' as const }, shift: {} })),
    rejectChangeRequest: vi.fn(async () => ({ change_request: { ...request, status: 'rejected' as const } })),
  };
}

type PanelApi = Parameters<typeof ShiftChangeRequestsPanel>[0]['reviewsApi'];
const asApi = (value: ReturnType<typeof mockApi>): PanelApi => value as unknown as Partial<TimekeepingReviewsApi>;

afterEach(() => cleanup());

describe('ShiftChangeRequestsPanel (AP-6)', () => {
  // Dec 19 QA (WT2-A #5): Math.round made a recorded 31m 40s and a requested 32 min both read "32 min".
  it('never hides a break change behind rounding: a recorded 31m 40s reads apart from a requested 32 min', async () => {
    const api = mockApi(true, [{
      ...request,
      original: { ...request.original!, unpaid_break_seconds: 1900 },
      requested_unpaid_break_seconds: 1920,
    }]);
    render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
    const row = await screen.findByTestId('change-request-55');
    const [recorded, asked] = Array.from(row.querySelectorAll('dd')).map((node) => node.textContent ?? '');
    expect(recorded).toContain('31 min 40 sec unpaid break');
    expect(asked).toContain('32 min unpaid break');
    expect(recorded).not.toContain('32 min');
  });

  it('shows a time-only request as no break change, next to the exact recorded break', async () => {
    const api = mockApi(true, [{
      ...request,
      original: { ...request.original!, unpaid_break_seconds: 1900 },
      requested_unpaid_break_seconds: null,
    }]);
    render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
    const row = await screen.findByTestId('change-request-55');
    const cells = Array.from(row.querySelectorAll('dd')).map((node) => node.textContent ?? '');
    expect(cells[0]).toContain('31 min 40 sec unpaid break');
    expect(cells[1]).toContain('No break change');
  });

  it('shows a client viewer the requests without decision buttons', async () => {
    const api = mockApi(false);
    render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
    const row = await screen.findByTestId('change-request-55');
    expect(row.textContent).toContain('Demo Worker');
    expect(row.textContent).toContain('30 min unpaid break');
    expect(within(row).queryByRole('button', { name: 'Approve change' })).toBeNull();
    expect(within(row).queryByRole('button', { name: 'Reject' })).toBeNull();
  });

  it('approves with the shift revision the list loaded, never a fresh read, then reloads the queue', async () => {
    const api = mockApi(true);
    const onDecided = vi.fn();
    render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={onDecided} />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('change-request-55');
    await user.click(within(row).getByRole('button', { name: 'Approve change' }));
    await user.click(within(row).getByRole('button', { name: 'Apply change' }));
    await waitFor(() => expect(api.approveChangeRequest).toHaveBeenCalledTimes(1));
    expect(api.approveChangeRequest).toHaveBeenCalledWith('55', expect.objectContaining({
      expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: 'tok-1',
    }));
    expect(onDecided).toHaveBeenCalled();
  });

  it('shows a 409 when another reviewer decided or corrected the shift since the list loaded', async () => {
    const api = mockApi(true);
    api.approveChangeRequest.mockRejectedValueOnce(new ApiError('conflict', 409, undefined, {
      code: 'shift_already_decided', error: 'This shift was already approved, so the change can\'t be applied. Refresh to see the latest.',
    }));
    const onDecided = vi.fn();
    render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={onDecided} />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('change-request-55');
    await user.click(within(row).getByRole('button', { name: 'Approve change' }));
    await user.click(within(row).getByRole('button', { name: 'Apply change' }));
    expect(await within(row).findByText(/already approved/)).toBeTruthy();
    // The panel and the queue reload so the reviewer sees the shift as it is now.
    await waitFor(() => expect(api.listChangeRequests).toHaveBeenCalledTimes(2));
    expect(onDecided).toHaveBeenCalled();
  });

  it('cannot approve without a loaded revision, and says when the break is unchanged', async () => {
    const api = mockApi(true, [{ ...request, source_revision: null, requested_unpaid_break_seconds: null }]);
    render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
    const row = await screen.findByTestId('change-request-55');
    expect((within(row).getByRole('button', { name: 'Approve change' }) as HTMLButtonElement).disabled).toBe(true);
    expect(row.textContent).toContain('No break change');
  });

  it('needs a reason to reject and keeps the shift untouched', async () => {
    const api = mockApi(true);
    const onDecided = vi.fn();
    render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={onDecided} />);
    const user = userEvent.setup();
    const row = await screen.findByTestId('change-request-55');
    await user.click(within(row).getByRole('button', { name: 'Reject' }));
    await user.click(within(row).getByRole('button', { name: 'Reject change' }));
    expect(api.rejectChangeRequest).not.toHaveBeenCalled();
    await user.type(within(row).getByRole('textbox'), 'Badge log shows 12:00');
    await user.click(within(row).getByRole('button', { name: 'Reject change' }));
    await waitFor(() => expect(api.rejectChangeRequest).toHaveBeenCalledWith('55', expect.objectContaining({ reason: 'Badge log shows 12:00' })));
    expect(api.approveChangeRequest).not.toHaveBeenCalled();
    expect(onDecided).not.toHaveBeenCalled();
  });

  it('hides itself when the list is refused', async () => {
    const api = mockApi(true);
    api.listChangeRequests.mockRejectedValueOnce(new Error('forbidden'));
    const { container } = render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
    await waitFor(() => expect(api.listChangeRequests).toHaveBeenCalled());
    expect(container.textContent).toBe('');
  });

  describe('keyboard focus on the inline decision form', () => {
    it('moves focus into the reject form, and Cancel returns it to Reject', async () => {
      const api = mockApi(true);
      render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
      const user = userEvent.setup();
      const row = await screen.findByTestId('change-request-55');
      await user.click(within(row).getByRole('button', { name: 'Reject' }));
      expect(document.activeElement).toBe(within(row).getByRole('textbox', { name: /Why is the change not approved/ }));
      await user.click(within(row).getByRole('button', { name: 'Cancel' }));
      expect(document.activeElement).toBe(within(row).getByRole('button', { name: 'Reject' }));
    });

    it('moves focus into the approve form, and Cancel returns it to Approve change', async () => {
      const api = mockApi(true);
      render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
      const user = userEvent.setup();
      const row = await screen.findByTestId('change-request-55');
      await user.click(within(row).getByRole('button', { name: 'Approve change' }));
      expect(document.activeElement).toBe(within(row).getByRole('textbox', { name: /Note for the record/ }));
      await user.click(within(row).getByRole('button', { name: 'Cancel' }));
      expect(document.activeElement).toBe(within(row).getByRole('button', { name: 'Approve change' }));
    });

    it('after a rejection, focus lands on the outcome notice, not the page body', async () => {
      const api = mockApi(true);
      render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
      const user = userEvent.setup();
      const row = await screen.findByTestId('change-request-55');
      await user.click(within(row).getByRole('button', { name: 'Reject' }));
      await user.keyboard('Badge log shows 12:00{Enter}');
      const notice = await screen.findByText('Change not approved. The shift stays as recorded.');
      await waitFor(() => expect(document.activeElement).toBe(notice));
      expect(document.activeElement).not.toBe(document.body);
    });

    it('keeps the outcome notice and its focus when the list reload after a decision fails', async () => {
      const api = mockApi(true);
      api.listChangeRequests
        .mockResolvedValueOnce({ status: 'pending', can_decide: true, requests: [request] })
        .mockRejectedValueOnce(new Error('offline'))
        .mockResolvedValueOnce({ status: 'pending', can_decide: true, requests: [] });
      const { rerender } = render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} refreshToken={0} onDecided={() => undefined} />);
      const user = userEvent.setup();
      const row = await screen.findByTestId('change-request-55');
      await user.click(within(row).getByRole('button', { name: 'Reject' }));
      await user.keyboard('Badge log shows 12:00{Enter}');
      await waitFor(() => expect(api.listChangeRequests).toHaveBeenCalledTimes(2));
      const notice = await screen.findByText('Change not approved. The shift stays as recorded.');
      await waitFor(() => expect(document.activeElement).toBe(notice));
      // The failed reload hides the list, not the outcome.
      expect(screen.queryByTestId('change-request-55')).toBeNull();

      rerender(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} refreshToken={1} onDecided={() => undefined} />);
      await waitFor(() => expect(api.listChangeRequests).toHaveBeenCalledTimes(3));
      expect(await screen.findByText('No change requests are waiting.')).toBeTruthy();
      expect(document.activeElement).toBe(screen.getByText('Change not approved. The shift stays as recorded.'));
    });

    it('leaves focus where the reviewer moved it while a decision was saving', async () => {
      const second = { ...request, id: '56', worker_name: 'Second Worker' };
      const api = mockApi(true, [request, second]);
      let release: () => void = () => undefined;
      const held = new Promise<void>((resolve) => { release = resolve; });
      api.rejectChangeRequest.mockImplementationOnce(async () => {
        await held;
        return { change_request: { ...request, status: 'rejected' as const } };
      });
      render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={() => undefined} />);
      const user = userEvent.setup();
      const row = await screen.findByTestId('change-request-55');
      await user.click(within(row).getByRole('button', { name: 'Reject' }));
      await user.keyboard('Badge log shows 12:00{Enter}');
      await waitFor(() => expect(api.rejectChangeRequest).toHaveBeenCalledTimes(1));

      // While the rejection saves, the reviewer opens the next row's form.
      const otherRow = screen.getByTestId('change-request-56');
      await user.click(within(otherRow).getByRole('button', { name: 'Reject' }));
      const otherField = within(otherRow).getByRole('textbox');
      expect(document.activeElement).toBe(otherField);
      release();

      expect(await screen.findByText('Change not approved. The shift stays as recorded.')).toBeTruthy();
      await waitFor(() => expect(api.listChangeRequests).toHaveBeenCalledTimes(2));
      expect(document.activeElement).toBe(otherField);
    });
  });
  it('says "Shift updated" with the new times after a change is applied, never internal wording', async () => {
    const api = mockApi(true);
    const onDecided = vi.fn();
    render(<ShiftChangeRequestsPanel reviewsApi={asApi(api)} onDecided={onDecided} />);
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Approve change' }));
    await user.click(screen.getByRole('button', { name: 'Apply change' }));
    const notice = await screen.findByText(/^Shift updated for Demo Worker: /);
    expect(notice.textContent).toMatch(/–/);
    expect(screen.queryByText(/as a correction/)).toBeNull();
    expect(onDecided).toHaveBeenCalled();
  });
});
