// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { BulkReviewDialog, SingleUndoNotice } from '@/components/timekeeping/ShiftReviewExtras';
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
    expect(await screen.findByText('1 saved, 0 already saved, 0 not saved.')).toBeTruthy();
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
