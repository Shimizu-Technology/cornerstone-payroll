// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { BridgeOverlap, YearEndChecklist } from '@/lib/year-end';
import { ApiError, yearEndApi } from '@/services/api';
import { BridgeOverlapReview } from './BridgeOverlapReview';

const overlap: BridgeOverlap = {
  employee_name: 'Demo Papertrail',
  historical_import_batch_id: 6,
  historical_ytd_bridge_id: 70,
  bridge_revision: 1,
  through_pay_date: '2026-01-16',
  evidence_digest: 'pending-digest',
  current_decision_id: null,
  blocks_w2: true,
  payroll_item: { id: 42, pay_period_id: 81, paid_on: '2026-01-16', period_pay_date: '2026-01-16',
    check_number: null, gross_pay: '1000.00', net_pay: '812.00' },
  imported_paychecks: [{ id: 90, source_row_number: 2, pay_date: '2026-01-16', check_number: '9001',
    gross_pay: '1000.00', net_pay: '812.00', eligible_target: true, already_claimed: false }],
  suggestion: 'duplicate',
  suggested_historical_paycheck_id: 90,
  history: [],
};

const checklist = {
  company: { id: 7 },
  tax_year: 2026,
  permissions: { can_record_decision: true },
} as YearEndChecklist;

afterEach(() => { cleanup(); vi.restoreAllMocks(); });

describe('Opening balance decision', () => {
  it('prefills a suggested target but saves only after an explicit action with a reason', async () => {
    const save = vi.spyOn(yearEndApi, 'recordBridgeOverlapDecision').mockResolvedValue({ data: {
      id: 1, disposition: 'duplicate', historical_paycheck_id: 90, reviewed_paycheck_ids: [],
      bridge_revision: 1, reason: 'Compared payment records.', recorded_by_name: 'Demo Reviewer',
      created_at: '2026-12-03T08:00:00Z', supersedes_id: null,
    } });
    const onSaved = vi.fn().mockResolvedValue(undefined);
    render(<BridgeOverlapReview overlaps={[overlap]} pending={1} checklist={checklist} onSaved={onSaved} onRefresh={vi.fn()} />);
    expect((screen.getByLabelText('Decision') as HTMLSelectElement).value).toBe('90');
    expect(screen.getByText(/Source row 2/)).toBeTruthy();
    expect(screen.getByText(/Differs in check number/)).toBeTruthy();
    const button = screen.getByRole('button', { name: 'Save decision' });
    expect((button as HTMLButtonElement).disabled).toBe(true);
    expect(save).not.toHaveBeenCalled();
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: ' Compared payment records. ' } });
    fireEvent.click(button);
    await waitFor(() => expect(onSaved).toHaveBeenCalledOnce());
    expect(save).toHaveBeenCalledWith({
      tax_year: 2026, payroll_item_id: 42, historical_import_batch_id: 6, historical_ytd_bridge_id: 70,
      bridge_revision: 1, evidence_digest: 'pending-digest', supersedes_id: null, disposition: 'duplicate',
      historical_paycheck_id: 90, reason: 'Compared payment records.', reviewed_paycheck_ids: [],
    }, 7);
  });

  it('requires distinct evidence confirmation and retains a reason across a stale review', async () => {
    const save = vi.spyOn(yearEndApi, 'recordBridgeOverlapDecision')
      .mockRejectedValue(new ApiError('Refresh the evidence.', 409, undefined, { code: 'stale_bridge_overlap' }));
    const onRefresh = vi.fn().mockResolvedValue(undefined);
    const renderReview = (row: BridgeOverlap) => <BridgeOverlapReview overlaps={[row]} pending={1}
      checklist={checklist} onSaved={vi.fn()} onRefresh={onRefresh} />;
    const { rerender } = render(renderReview(overlap));
    const button = screen.getByRole('button', { name: 'Save decision' });
    fireEvent.change(screen.getByLabelText('Decision'), { target: { value: 'distinct' } });
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Separate deposit receipt.' } });
    expect((button as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(screen.getByRole('checkbox', { name: /ruled each one out/ }));
    fireEvent.click(button);
    const refresh = await screen.findByRole('button', { name: 'Refresh checklist' });
    fireEvent.click(refresh);
    await waitFor(() => expect(onRefresh).toHaveBeenCalledOnce());
    rerender(renderReview({ ...overlap, bridge_revision: 2, historical_ytd_bridge_id: 71 }));
    expect((screen.getByLabelText('Reason') as HTMLTextAreaElement).value).toBe('Separate deposit receipt.');
    expect((button as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(screen.getByRole('checkbox', { name: /reviewed the updated paycheck details/ }));
    fireEvent.click(screen.getByRole('checkbox', { name: /ruled each one out/ }));
    expect((button as HTMLButtonElement).disabled).toBe(false);
    expect(save.mock.calls[0]?.[0].reviewed_paycheck_ids).toEqual([90]);
  });
});
