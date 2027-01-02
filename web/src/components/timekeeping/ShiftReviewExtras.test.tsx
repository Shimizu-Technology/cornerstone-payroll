// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { BulkReviewDialog, ReviewBatchesPanel, SingleUndoNotice } from '@/components/timekeeping/ShiftReviewExtras';
import type { BulkDecisionResponse, TimekeepingReviewBatchItem, timekeepingReviewsApi } from '@/services/timekeeping-reviews';

type BulkDecide = typeof timekeepingReviewsApi.bulkDecide;

const items = [
  { shift_id: '11', expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: 'tok-11', label: 'Ana, Dec 16' },
];

const saved: BulkDecisionResponse = {
  action: 'bulk_decide',
  action_key: 'ignored',
  review_status: 'approved',
  summary: { requested: 1, saved: 1, replayed: 0, refused: 0 },
  results: [{ shift_id: '11', outcome: 'saved' } as BulkDecisionResponse['results'][number]],
};

function renderDialog(bulkDecide: BulkDecide) {
  render(<BulkReviewDialog open status="approved" items={items} bulkDecide={bulkDecide} onClose={() => {}} />);
}

function submit(reason?: string) {
  if (reason !== undefined) fireEvent.change(screen.getByLabelText('Bulk review reason'), { target: { value: reason } });
  fireEvent.click(screen.getByRole('button', { name: 'Approve 1' }));
}

afterEach(cleanup);

describe('BulkReviewDialog', () => {
  it('retries with the same action key and payload when review batches were switched off', async () => {
    const bulkDecide = vi.fn<BulkDecide>()
      .mockRejectedValueOnce(new ApiError('Review batches are switched off for this company.', 404, undefined, {
        code: 'review_batches_switched_off', error: 'Review batches are switched off for this company.',
      }))
      .mockResolvedValueOnce(saved);
    renderDialog(bulkDecide);

    submit('Verified');
    expect(await screen.findByText('Review batches are switched off for this company.')).toBeTruthy();
    expect((screen.getByLabelText('Bulk review reason') as HTMLInputElement).disabled).toBe(true);

    submit();
    await waitFor(() => expect(bulkDecide).toHaveBeenCalledTimes(2));
    expect(bulkDecide.mock.calls[1][0]).toEqual(bulkDecide.mock.calls[0][0]);
    expect(bulkDecide.mock.calls[0][0]).toMatchObject({ reason: 'Verified', review_status: 'approved' });
    expect(await screen.findByText('1 approved.')).toBeTruthy();
  });

  it('approves without asking for a typed reason, and still asks for one to send a shift back', async () => {
    const bulkDecide = vi.fn<BulkDecide>().mockResolvedValue(saved);
    const { rerender } = render(<BulkReviewDialog open status="approved" items={items} bulkDecide={bulkDecide} onClose={vi.fn()} />);
    expect(screen.getByText('Note (optional)')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /^Approve/ }));
    await waitFor(() => expect(bulkDecide).toHaveBeenCalledTimes(1));
    expect(bulkDecide.mock.calls[0][0]).toMatchObject({ review_status: 'approved', reason: 'Approved together in review.' });

    rerender(<BulkReviewDialog key="back" open status="needs_correction" items={items} bulkDecide={bulkDecide} onClose={vi.fn()} />);
    expect(screen.getByText('Reason (required)')).toBeTruthy();
    expect((screen.getByRole('button', { name: /^Send back/ }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('names what changed on a refused shift and offers Refresh list inside the dialog (row 13)', async () => {
    const message = 'This shift changed after you opened it: Demo Reviewer edited its times at 2:41 PM. Refresh the list to see the latest before saving.';
    const bulkDecide = vi.fn<BulkDecide>().mockRejectedValueOnce(new ApiError('Nothing was saved.', 409, undefined, {
      code: 'bulk_review_refused',
      refused: [{ shift_id: items[0].shift_id, code: 'stale_review_revision', message }],
    }));
    const onRefused = vi.fn();
    const onRefreshList = vi.fn();
    render(
      <BulkReviewDialog open status="approved" items={items} bulkDecide={bulkDecide} onRefused={onRefused} onRefreshList={onRefreshList} onClose={() => {}} />,
    );
    submit('Verified');
    expect(await screen.findByText(message)).toBeTruthy();
    expect(onRefused).toHaveBeenCalledWith([{ shift_id: items[0].shift_id, label: items[0].label }]);
    // The approve button gives way to Refresh list, so the same stale selection can't be sent again.
    expect(screen.queryByRole('button', { name: 'Approve 1' })).toBeNull();
    // Enter in the reason box can't resend it either: the box is locked and submitting does nothing.
    const reasonBox = screen.getByLabelText('Bulk review reason') as HTMLInputElement;
    expect(reasonBox.disabled).toBe(true);
    fireEvent.submit(reasonBox.closest('form')!);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(bulkDecide).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole('button', { name: 'Refresh list' }));
    expect(onRefreshList).toHaveBeenCalledTimes(1);
  });

  it('says in plain words when checked shifts are left out of Approve (row 15)', () => {
    render(
      <BulkReviewDialog open status="approved" items={items} skippedNote="1 already-approved shift won't be included in Approve." onClose={() => {}} />,
    );
    expect(screen.getByText("1 already-approved shift won't be included in Approve.")).toBeTruthy();
  });

  it('starts a new action key after any other refusal', async () => {
    const bulkDecide = vi.fn<BulkDecide>()
      .mockRejectedValueOnce(new ApiError('Phone clock is switched off for this company.', 404, undefined, { code: 'module_switched_off' }))
      .mockResolvedValueOnce(saved);
    renderDialog(bulkDecide);

    submit('Verified');
    expect(await screen.findByText('Phone clock is switched off for this company.')).toBeTruthy();
    expect((screen.getByLabelText('Bulk review reason') as HTMLInputElement).disabled).toBe(false);

    submit();
    await waitFor(() => expect(bulkDecide).toHaveBeenCalledTimes(2));
    expect(bulkDecide.mock.calls[1][0].action_key).not.toBe(bulkDecide.mock.calls[0][0].action_key);
  });
});

describe('SingleUndoNotice', () => {
  it('says the approval was already undone instead of naming a newer review', async () => {
    const batch = {
      id: '77', review_status: 'approved', status: 'active', reversible: true, saved_count: 1,
      undo_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
    } as TimekeepingReviewBatchItem;
    const undoBatch = vi.fn<typeof timekeepingReviewsApi.undoBatch>().mockResolvedValue({
      action: 'undo_batch', already_undone: true, batch: { ...batch, status: 'undone', reversible: false },
      summary: { total: 1, reverted: 0, preserved: 1 },
      results: [{ shift_id: '11', outcome: 'preserved', message: 'Preserved newer decision (#2).' }],
    } as Awaited<ReturnType<typeof timekeepingReviewsApi.undoBatch>>);
    render(<SingleUndoNotice batch={batch} label="Ana's shift" undoBatch={undoBatch} onDismiss={() => {}} onUndone={() => {}} />);

    fireEvent.click(screen.getByRole('button', { name: 'Undo' }));
    fireEvent.change(screen.getByLabelText('Undo approval reason'), { target: { value: 'Wrong worker' } });
    fireEvent.click(screen.getByRole('button', { name: 'Confirm undo' }));
    expect(await screen.findByText('Already undone.')).toBeTruthy();
    expect(screen.queryByText(/newer/)).toBeNull();
  });
});

describe('ReviewBatchesPanel', () => {
  it('shows worker name and date in Undo Batch results and falls back to Shift #ID only when unknown', async () => {
    const batch = {
      id: '14',
      action_key: 'bulk-14',
      review_status: 'approved' as const,
      status: 'active' as const,
      reversible: true,
      reason: 'Approved daily roster',
      actor_user_id: 7,
      actor_name: 'Sam Supervisor',
      actor_role: 'time_supervisor',
      requested_count: 3,
      saved_count: 3,
      refused_count: 0,
      review_group_ids: [3],
      created_at: '2026-12-18T17:00:00+10:00',
      finalized_at: '2026-12-18T17:00:01+10:00',
      undo_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
      undone_at: null,
      undone_by_user_id: null,
      undone_by_name: null,
      undo_reason: null,
      reverted_count: 0,
      preserved_count: 0,
    } as TimekeepingReviewBatchItem;

    const listBatches = vi.fn().mockResolvedValue({ batches: [batch] });
    const undoBatch = vi.fn().mockResolvedValue({
      action: 'undo_batch',
      already_undone: false,
      batch: { ...batch, status: 'undone', reversible: false, reverted_count: 2, preserved_count: 1 },
      summary: { total: 3, reverted: 2, preserved: 1 },
      results: [
        { shift_id: '12', outcome: 'reverted', review_status: 'pending' },
        { shift_id: '15', outcome: 'reverted', review_status: 'pending', worker_name: 'Ben Diaz', work_date: 'Fri, Dec 18' },
        { shift_id: '99', outcome: 'preserved', message: 'Preserved newer decision.' },
      ],
    });

    const shiftLabels = new Map([['12', 'Ana Cruz · Fri, Dec 18']]);

    render(
      <ReviewBatchesPanel
        enabled
        reviewsApi={{ listBatches, undoBatch }}
        refreshToken={0}
        shiftLabels={shiftLabels}
        onUndone={() => {}}
      />,
    );

    // Recent approvals opens as one short line; Show lists the batches.
    const toggle = await screen.findByRole('button', { name: 'Show' });
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.queryByRole('button', { name: 'Undo batch' })).toBeNull();
    fireEvent.click(toggle);
    fireEvent.click(await screen.findByRole('button', { name: 'Undo batch' }));
    fireEvent.change(screen.getByLabelText('Undo batch reason'), { target: { value: 'Recheck break times' } });
    fireEvent.click(screen.getByRole('button', { name: 'Confirm undo' }));

    expect(await screen.findByText('2 returned to waiting. 1 kept as it is, because it changed since.')).toBeTruthy();
    expect(screen.getByText('Ana Cruz · Fri, Dec 18')).toBeTruthy();
    expect(screen.getByText('Ben Diaz · Fri, Dec 18')).toBeTruthy();
    expect(screen.getByText('Shift #99')).toBeTruthy();
    expect(screen.queryByText('Shift #12')).toBeNull();
  });
});
