// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { BulkReviewDialog } from '@/components/timekeeping/ShiftReviewExtras';
import type { BulkDecisionResponse, timekeepingReviewsApi } from '@/services/timekeeping-reviews';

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
