// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import type { PayrollLiabilityCenter } from '@/types';
import type { RecordingContext } from '@/services/remittance-recording';
import { ApiError } from '@/services/api';
import { RecordPaymentDialog, RemittanceRecordingPanel } from './RecordPaymentDialog';

const { record, get } = vi.hoisted(() => ({ record: vi.fn(), get: vi.fn() }));
vi.mock('@/services/remittance-recording', () => ({ remittanceRecording: { record, get } }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 9, scopeChangePending: false }) }));

const authority = 'Guam Department of Revenue and Taxation';
const category = 'guam_income_tax_withheld';
const center: PayrollLiabilityCenter = {
  company_id: 9, as_of: '2026-10-25', payments: [],
  totals: { calculated_amount: 150, prepared_amount: 0, paid_amount: 0, outstanding_amount: 150, unreserved_amount: 150, overdue_count: 0 },
  obligations: [{
    key: '12:fit', pay_period_id: 12, authority, liability_date: '2026-10-15',
    period_start: '2026-10-01', period_end: '2026-10-14', pay_date: '2026-10-15',
    calculated_amount: 150, prepared_amount: 0, paid_amount: 0, outstanding_amount: 150,
    unreserved_amount: 150, status: 'unpaid', entry_ids: [51, 52],
    categories: [{ category, amount: 100, outstanding_amount: 100, unreserved_amount: 100 },
      { category: 'other', amount: 50, outstanding_amount: 50, unreserved_amount: 50 }],
  }],
};
const recording: RecordingContext = {
  periods: [{ id: 12, start_date: '2026-10-01', end_date: '2026-10-14', delivered_on: null }],
  next_page: null,
  settlements: [],
  reservations: [
    { id: 61, payable_to: ' Treasurer    of Guam ', amount: '100', payment_method: 'ach',
      check_number: null, printed_at: null, auto_generated_type: null, pay_period_id: 12,
      lines: [{ pay_period_id: 12, category, amount: '100' }] },
    { id: 62, payable_to: 'Treasurer of Guam', amount: '40', payment_method: 'ach',
      check_number: null, printed_at: null, auto_generated_type: null, pay_period_id: 99,
      lines: [{ pay_period_id: 99, category, amount: '40' }] },
  ],
};

afterEach(() => {
  cleanup();
  record.mockReset();
  get.mockReset();
});

it('previews receipt totals and open amounts, and only offers reservations on included lines', async () => {
  const onSaved = vi.fn();
  record.mockResolvedValue({ settlement: { unapplied_amount: '40' }, review_message: null });
  render(<RecordPaymentDialog center={center} recording={recording} onClose={vi.fn()} onSaved={onSaved} />);

  expect(screen.getByText(/100\.00 open/)).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Total payment'), { target: { value: '140' } });
  fireEvent.change(screen.getByRole('spinbutton', { name: /Amount for guam income tax withheld/ }), { target: { value: '100' } });
  expect(screen.getByText('Receipt breakdown total').textContent).toContain('$100.00');
  expect(screen.getByText('Estimated unapplied').textContent).toContain('$40.00');
  expect(screen.getByRole('checkbox', { name: /Payment #61/ })).toBeTruthy();
  expect(screen.queryByRole('checkbox', { name: /Payment #62/ })).toBeNull();

  fireEvent.change(screen.getByLabelText('Confirmation number'), { target: { value: 'TEST-ACH' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save payment evidence' }));
  await waitFor(() => expect(onSaved).toHaveBeenCalledWith(expect.stringContaining('$40.00 unapplied')));
  expect(record).toHaveBeenCalledWith(9, expect.objectContaining({
    amount: '140', intended_allocation: [{ pay_period_id: 12, category, amount: '100' }],
  }));
});


it('does not refetch a switched-off module when the Liability Center refreshes', async () => {
  get.mockRejectedValue(new ApiError('Recording is off', 404));
  const onUpdated = vi.fn();
  const { rerender } = render(<RemittanceRecordingPanel center={center} onUpdated={onUpdated} />);
  await waitFor(() => expect(get).toHaveBeenCalledTimes(1));
  rerender(<RemittanceRecordingPanel center={{ ...center }} onUpdated={onUpdated} />);
  expect(get).toHaveBeenCalledTimes(1);
  expect(screen.queryByRole('button', { name: 'Record payment' })).toBeNull();
});
