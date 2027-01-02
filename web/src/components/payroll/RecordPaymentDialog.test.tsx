// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { useLayoutEffect, useState } from 'react';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { confirmPayrollScopeChange } from '@/lib/payroll-scope-change';
import type { PayrollLiabilityCenter } from '@/types';
import type { RecordingContext } from '@/services/remittance-recording';
import { ApiError } from '@/services/api';
import { RecordPaymentDialog, RemittanceRecordingPanel } from './RecordPaymentDialog';

const { record, get, withdraw, attest, center: fetchCenter } = vi.hoisted(() => ({
  record: vi.fn(),
  get: vi.fn(),
  withdraw: vi.fn(),
  attest: vi.fn(),
  center: vi.fn(),
}));
vi.mock('@/services/remittance-recording', () => ({
  remittanceRecording: { record, get, withdraw, attest, center: fetchCenter },
}));
const companyScope = vi.hoisted(() => ({ activeCompanyId: 9 }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => companyScope }));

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
  withdraw_only: false,
  periods: [{ id: 12, start_date: '2026-10-01', end_date: '2026-10-14', delivered_on: null }],
  next_page: null,
  settlements: [],
  reservations: [
    { id: 61, payable_to: ' Treasurer    of Guam ', amount: '100', payment_method: 'ach',
      check_number: null, prepared_at: null, printed_at: null, auto_generated_type: null, pay_period_id: 12,
      lines: [{ pay_period_id: 12, category, amount: '100' }] },
    { id: 62, payable_to: 'Treasurer of Guam', amount: '40', payment_method: 'ach',
      check_number: null, prepared_at: null, printed_at: null, auto_generated_type: null, pay_period_id: 99,
      lines: [{ pay_period_id: 99, category, amount: '40' }] },
  ],
};

afterEach(() => {
  cleanup();
  record.mockReset();
  get.mockReset();
  withdraw.mockReset();
  attest.mockReset();
  fetchCenter.mockReset();
  vi.restoreAllMocks();
  companyScope.activeCompanyId = 9;
});

it('keeps a due-date draft when a client switch is cancelled and hides recording during the switch', async () => {
  get.mockResolvedValue(recording);
  const panel = () => <RemittanceRecordingPanel center={center} onUpdated={vi.fn()}>
    {recordAction => <><input type="date" aria-label="Due date" />{recordAction?.(center.obligations[0])}</>}
  </RemittanceRecordingPanel>;
  const { rerender } = render(panel());
  await screen.findByRole('button', { name: 'Already paid this?' });
  const dueDate = screen.getByLabelText('Due date') as HTMLInputElement;
  fireEvent.change(dueDate, { target: { value: '2026-10-30' } });

  companyScope.activeCompanyId = 10;
  rerender(panel());
  expect(screen.queryByRole('button', { name: 'Already paid this?' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Record payment' })).toBeNull();
  expect(screen.getByLabelText('Due date')).toBe(dueDate);

  companyScope.activeCompanyId = 9;
  rerender(panel());
  await screen.findByRole('button', { name: 'Already paid this?' });
  expect(screen.getByLabelText('Due date')).toBe(dueDate);
  expect(dueDate.value).toBe('2026-10-30');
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

it.each([
  ['its payroll is on hold: why, what to do and the link', { code: 'payroll_source_changed', pay_period_id: 12 }, true],
  ['anything else: the server’s sentence', {}, false],
])('a refused receipt because %s', async (_name, data, held) => {
  const sentence = 'Server words about this receipt.';
  record.mockRejectedValue(new ApiError(sentence, 422, undefined, { error: sentence, ...data }));
  const router = createMemoryRouter([{ path: '/', element: <RecordPaymentDialog center={center} recording={recording} onClose={vi.fn()} onSaved={vi.fn()} /> }]);
  render(<RouterProvider router={router} />);
  fireEvent.change(screen.getByLabelText('Total payment'), { target: { value: '100' } });
  fireEvent.change(screen.getByRole('spinbutton', { name: /Amount for guam income tax withheld/ }), { target: { value: '100' } });
  fireEvent.change(screen.getByLabelText('Confirmation number'), { target: { value: 'EXAMPLE-1' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save payment evidence' }));

  const alert = await screen.findByRole('alert');
  expect(alert.textContent?.includes('Someone changed time after this payroll was committed.')).toBe(held);
  expect(alert.textContent?.includes('If you already sent this payment, record it once the hold is cleared.')).toBe(held);
  expect(alert.textContent?.includes(sentence)).toBe(!held);
  expect(within(alert).queryAllByRole('link').map((link) => link.getAttribute('href'))).toEqual(held ? ['/companies/9/pay-runs/12/work#payroll-source-freshness'] : []);
  // Everything typed is still here.
  expect((screen.getByLabelText('Confirmation number') as HTMLInputElement).value).toBe('EXAMPLE-1');
});

it('asks for a separate confirmation and invalidates it when the receipt changes', async () => {
  const conflict = new ApiError('Matching receipt', 409, undefined, {
    code: 'duplicate_remittance_receipt', settlement_id: 72, recorded_on: '2026-10-25',
  });
  record.mockRejectedValueOnce(conflict).mockRejectedValueOnce(conflict)
    .mockResolvedValueOnce({ settlement: { unapplied_amount: '100' }, review_message: 'Review duplicate evidence.' });
  const onSaved = vi.fn();
  render(<RecordPaymentDialog center={center} recording={recording} onClose={vi.fn()} onSaved={onSaved} />);
  const reference = screen.getByLabelText('Confirmation number');
  fireEvent.change(reference, { target: { value: 'EXAMPLE-1' } });
  fireEvent.change(screen.getByLabelText('Total payment'), { target: { value: '100' } });
  fireEvent.change(screen.getByRole('spinbutton', { name: /Amount for guam income tax withheld/ }), { target: { value: '100' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save payment evidence' }));
  expect((await screen.findByRole('alert')).textContent).toContain('already recorded on Oct 25, 2026');
  expect(screen.getByText('Estimated unapplied').textContent).toContain('$100.00');
  fireEvent.submit(reference.closest('form')!);
  expect(record).toHaveBeenCalledTimes(1);
  expect(onSaved).not.toHaveBeenCalled();

  fireEvent.change(reference, { target: { value: 'EXAMPLE-2' } });
  expect(screen.queryByRole('button', { name: 'Record as separate payment' })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Save payment evidence' }));
  const confirm = await screen.findByRole('button', { name: 'Record as separate payment' });
  expect(record.mock.calls[1][1]).not.toHaveProperty('confirm_duplicate_id');
  fireEvent.click(confirm);
  await waitFor(() => expect(onSaved).toHaveBeenCalledWith(expect.stringContaining('$100.00 unapplied')));
  expect(record.mock.calls[2][1]).toMatchObject({ reference: 'EXAMPLE-2', confirm_duplicate_id: 72,
    apply_reviewed_duplicate: false, idempotency_key: record.mock.calls[1][1].idempotency_key });
});

it('guards dirty receipt details on Back, Forward, and refresh until explicit cancel', async () => {
  function TestDialog() {
    const [open, setOpen] = useState(true);
    return open ? <RecordPaymentDialog center={center} recording={recording} onClose={() => setOpen(false)} onSaved={vi.fn()} />
      : <button onClick={() => setOpen(true)}>Open payment form</button>;
  }
  const router = createMemoryRouter([
    { path: '/other', element: <p>Other page</p> },
    { path: '/payments', element: <TestDialog /> },
  ], { initialEntries: ['/other', '/payments', '/other'], initialIndex: 1 });
  render(<RouterProvider router={router} />);
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  const canUnload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));
  expect(canUnload()).toBe(true);
  fireEvent.change(screen.getByLabelText('Confirmation number'), { target: { value: 'EXAMPLE-1' } });
  expect(canUnload()).toBe(false);

  await act(() => router.navigate(-1));
  await act(() => router.navigate(1));
  expect(confirm).toHaveBeenCalledTimes(2);
  expect((screen.getByLabelText('Confirmation number') as HTMLInputElement).value).toBe('EXAMPLE-1');

  fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
  expect(canUnload()).toBe(true);
  await act(() => router.navigate(-1));
  await screen.findByText('Other page');
  expect(confirm).toHaveBeenCalledTimes(2);
  await act(() => router.navigate(1));
  expect((screen.getByLabelText('Confirmation number') as HTMLInputElement).value).toBe('');
});

const proof = {
  id: 71, authority, payer: 'client', payer_name: 'Example Client', method: 'ach', amount: '100',
  settled_on: '2026-10-15', reference: 'TEST-ACH', evidence_kind: 'electronic_confirmation',
  verification_source: null, note: null, instrument_check_id: null, can_withdraw: true,
  payment_ids: [], intended_allocation: [], unapplied_amount: '100', review_message: null,
};

function deferredSave() {
  let resolve!: (value?: unknown) => void;
  let reject!: (error: Error) => void;
  const promise = new Promise((done, fail) => { resolve = done; reject = fail; });
  return { promise, resolve, reject };
}

it('aborts evidence pagination before the switched screen can paint', async () => {
  const page = deferredSave();
  get.mockResolvedValueOnce({ ...recording, next_page: 2 }).mockReturnValueOnce(page.promise);
  const onLayout = vi.fn();
  function ObserveSwitch() {
    useLayoutEffect(() => {
      if (companyScope.activeCompanyId !== 9) onLayout(get.mock.lastCall?.[1].aborted);
    });
    return null;
  }
  const view = () => <><RemittanceRecordingPanel center={center} onUpdated={vi.fn()} /><ObserveSwitch /></>;
  const { rerender } = render(view());
  fireEvent.click(await screen.findByRole('button', { name: 'Load more evidence and payrolls' }));
  expect(get.mock.lastCall?.[2]).toBe(2);
  companyScope.activeCompanyId = 10;
  rerender(view());
  expect(onLayout).toHaveBeenCalledExactlyOnceWith(true);
  await act(async () => page.resolve(recording));
});

async function submitPayment() {
  fireEvent.click(await screen.findByRole('button', { name: 'Record payment' }));
  const dialog = within(screen.getByRole('dialog', { name: 'Record payment' }));
  fireEvent.change(dialog.getByLabelText('Total payment'), { target: { value: '100' } });
  fireEvent.change(dialog.getByRole('spinbutton', { name: /Amount for guam income tax withheld/ }), { target: { value: '100' } });
  fireEvent.change(dialog.getByLabelText('Confirmation number'), { target: { value: 'TEST-ACH' } });
  fireEvent.click(dialog.getByRole('button', { name: 'Save payment evidence' }));
  expect(record).toHaveBeenCalledOnce();
}

it.each([
  ['success', undefined, 'status', 'Payment recorded.'],
  ['refusal', new ApiError('Invalid receipt', 422), 'alert', 'Payment evidence was not recorded.'],
  ['uncertain result', new Error('Network disconnected'), 'alert', "We couldn't confirm it was saved."],
  ['duplicate', new ApiError('Duplicate receipt', 409, undefined, {
    code: 'duplicate_remittance_receipt', settlement_id: 71, recorded_on: '2026-10-15',
  }), 'alert', 'A matching receipt already exists. The new payment evidence was not recorded.'],
] as const)('keeps the %s on Taxes owed after switching to another client and back', async (_outcome, error, role, expected) => {
  const save = deferredSave();
  record.mockReturnValue(save.promise);
  get.mockResolvedValue(recording);
  fetchCenter.mockResolvedValue({ payroll_liability_center: center });
  const onUpdated = vi.fn();
  const view = () => <RemittanceRecordingPanel center={center} onUpdated={onUpdated} />;
  const { rerender } = render(view());
  await submitPayment();
  companyScope.activeCompanyId = 10;
  rerender(view());
  expect(screen.queryByRole('dialog', { name: 'Record payment' })).toBeNull();

  companyScope.activeCompanyId = 9;
  rerender(view());
  await act(async () => error ? save.reject(error) : save.resolve({ settlement: { unapplied_amount: '0' } }));
  const panel = await screen.findByRole('region', { name: 'Payment and wage evidence' });
  expect((await within(panel).findByRole(role)).textContent).toContain(expected);
  expect(fetchCenter).toHaveBeenCalledExactlyOnceWith(9, expect.any(AbortSignal));
  expect(onUpdated).toHaveBeenCalledExactlyOnceWith(center);
});

it('drops the save result after landing on a different client', async () => {
  const save = deferredSave();
  const onUpdated = vi.fn();
  record.mockReturnValue(save.promise);
  get.mockResolvedValue(recording);
  fetchCenter.mockResolvedValue({ payroll_liability_center: center });
  const view = (id: number) => <FeedbackProvider scopeKey={String(id)}>
    <RemittanceRecordingPanel center={{ ...center, company_id: id }} onUpdated={onUpdated} />
  </FeedbackProvider>;
  const { rerender } = render(view(9));
  await submitPayment();
  companyScope.activeCompanyId = 10;
  rerender(view(10));
  await screen.findByRole('button', { name: 'Record payment' });

  await act(async () => save.resolve({ settlement: { unapplied_amount: '0' } }));
  expect(screen.queryByText(/Payment recorded/)).toBeNull();
  expect(screen.queryByRole('alert')).toBeNull();
  expect(fetchCenter).not.toHaveBeenCalled();
  expect(onUpdated).not.toHaveBeenCalled();
});

it.each([
  ['refusal', new ApiError('Invalid receipt', 422), 'Invalid receipt', 'Save payment evidence'],
  ['duplicate', new ApiError('Duplicate receipt', 409, undefined, {
    code: 'duplicate_remittance_receipt', settlement_id: 71, recorded_on: '2026-10-15', can_apply_reviewed_duplicate: true,
  }), 'This looks like a receipt already recorded on Oct 15, 2026.', 'Apply reviewed payment'],
] as const)('keeps the window and typed receipt open for a %s after choosing to stay', async (_outcome, error, expected, nextAction) => {
  const save = deferredSave();
  record.mockReturnValue(save.promise);
  get.mockResolvedValue(recording);
  const router = createMemoryRouter([{ path: '/', element: <RemittanceRecordingPanel center={center} onUpdated={vi.fn()} /> }]);
  render(<RouterProvider router={router} />);
  await submitPayment();
  vi.spyOn(window, 'confirm').mockReturnValue(false);
  expect(confirmPayrollScopeChange()).toBe(false);
  await act(async () => save.reject(error));
  const dialog = within(screen.getByRole('dialog', { name: 'Record payment' }));
  expect((dialog.getByLabelText('Confirmation number') as HTMLInputElement).value).toBe('TEST-ACH');
  expect(dialog.getByRole('alert').textContent).toContain(expected);
  expect(dialog.getByRole('button', { name: nextAction })).toBeTruthy();
  expect(fetchCenter).not.toHaveBeenCalled();
});

it('reports a saved payment on the panel after choosing to stay', async () => {
  const save = deferredSave();
  record.mockReturnValue(save.promise);
  get.mockResolvedValue(recording);
  fetchCenter.mockResolvedValue({ payroll_liability_center: center });
  const onUpdated = vi.fn();
  const router = createMemoryRouter([{ path: '/', element: <RemittanceRecordingPanel center={center} onUpdated={onUpdated} /> }]);
  render(<RouterProvider router={router} />);
  await submitPayment();
  vi.spyOn(window, 'confirm').mockReturnValue(false);
  expect(confirmPayrollScopeChange()).toBe(false);
  await act(async () => save.resolve({ settlement: { unapplied_amount: '0' } }));
  expect(screen.queryByRole('dialog', { name: 'Record payment' })).toBeNull();
  const panel = await screen.findByRole('region', { name: 'Payment and wage evidence' });
  expect((await within(panel).findByRole('status')).textContent).toContain('Payment recorded.');
  expect(fetchCenter).toHaveBeenCalledExactlyOnceWith(9, expect.any(AbortSignal));
  expect(onUpdated).toHaveBeenCalledExactlyOnceWith(center);
});

it.each(['payment', 'withdrawal', 'wage delivery'])('guards a busy %s on scope changes, Back, and leaving the page', async kind => {
  const save = deferredSave();
  (kind === 'payment' ? record : kind === 'withdrawal' ? withdraw : attest).mockReturnValue(save.promise);
  get.mockResolvedValue({ ...recording, settlements: [proof] });
  const router = createMemoryRouter([
    { path: '/checks-payments', element: <RemittanceRecordingPanel center={center} onUpdated={vi.fn()} /> },
    { path: '/other', element: <p>Other page</p> },
  ], { initialEntries: ['/checks-payments?tab=payments', '/checks-payments?tab=taxes-owed'], initialIndex: 1 });
  render(<RouterProvider router={router} />);
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  const canUnload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));

  if (kind === 'payment') {
    await submitPayment();
  } else {
    fireEvent.click(await screen.findByRole('button', { name: kind === 'withdrawal' ? 'Withdraw proof' : 'Attest wage delivery' }));
    expect(canUnload()).toBe(true);
    fireEvent.submit(screen.getByRole('dialog').querySelector('form')!);
  }

  expect(canUnload()).toBe(false);
  expect(confirmPayrollScopeChange()).toBe(false);
  await act(() => router.navigate(-1));
  expect(router.state.location.search).toBe('?tab=taxes-owed');
  await act(() => router.navigate('/other'));
  expect(router.state.location.pathname).toBe('/checks-payments');
  expect(confirm.mock.calls).toEqual(Array.from({ length: 3 }, () => [
    'This is still being saved. If you leave now, check Payment and wage evidence in Taxes owed to see whether it was saved.',
  ]));

  confirm.mockReturnValue(true);
  await act(() => router.navigate('/other'));
  await screen.findByText('Other page');
  await act(async () => save.resolve({ settlement: { unapplied_amount: '0' } }));
  expect(screen.queryByRole('status')).toBeNull();
  expect(fetchCenter).not.toHaveBeenCalled();
});

it('skips fetching remittance recording when the switch is off', () => {
  const { container } = render(<RemittanceRecordingPanel center={{ ...center, remittance_recording_enabled: false }} onUpdated={vi.fn()} />);
  expect(get).not.toHaveBeenCalled();
  expect(container.textContent).toBe('');
});

it('fetches when an older API omits remittance_recording_enabled and silences legacy 404', async () => {
  const legacyCenter: PayrollLiabilityCenter = { ...center, remittance_recording_enabled: undefined };
  get.mockResolvedValueOnce(recording);
  const { rerender } = render(<RemittanceRecordingPanel center={legacyCenter} onUpdated={vi.fn()} />);
  expect(await screen.findByRole('button', { name: 'Record payment' })).toBeTruthy();

  get.mockRejectedValueOnce(new ApiError('Remittance recording is off for this client', 404));
  rerender(<RemittanceRecordingPanel center={{ ...legacyCenter }} onUpdated={vi.fn()} />);
  await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
  expect(screen.queryByRole('button', { name: 'Record payment' })).toBeNull();
  expect(screen.queryByRole('alert')).toBeNull();
});

it('shows an error on a real 404 when remittance recording is switched on and clears it on recovery or disable', async () => {
  const enabledCenter = { ...center, remittance_recording_enabled: true };
  get.mockRejectedValueOnce(new ApiError('Remittance recording is off for this client', 404))
    .mockResolvedValueOnce(recording);
  const { rerender } = render(<RemittanceRecordingPanel center={enabledCenter} onUpdated={vi.fn()} />);
  await waitFor(() => expect(get).toHaveBeenCalledTimes(1));
  expect((await screen.findByRole('alert')).textContent).toContain('Remittance recording is off for this client');

  rerender(<RemittanceRecordingPanel center={{ ...enabledCenter }} onUpdated={vi.fn()} />);
  expect(await screen.findByRole('button', { name: 'Record payment' })).toBeTruthy();
  expect(screen.queryByRole('alert')).toBeNull();

  get.mockRejectedValueOnce(new ApiError('Remittance recording is off for this client', 404));
  rerender(<RemittanceRecordingPanel center={{ ...enabledCenter }} onUpdated={vi.fn()} />);
  expect((await screen.findByRole('alert')).textContent).toContain('Remittance recording is off for this client');

  rerender(<RemittanceRecordingPanel center={{ ...center, remittance_recording_enabled: false }} onUpdated={vi.fn()} />);
  expect(screen.queryByRole('alert')).toBeNull();
});

it('keeps the recording panel visible when a subsequent refresh fails with a non-404 error', async () => {
  const enabledCenter = { ...center, remittance_recording_enabled: true };
  get.mockResolvedValueOnce(recording).mockRejectedValueOnce(new ApiError('Temporary server error', 500));
  const { rerender } = render(<RemittanceRecordingPanel center={enabledCenter} onUpdated={vi.fn()} />);
  expect(await screen.findByRole('button', { name: 'Record payment' })).toBeTruthy();

  rerender(<RemittanceRecordingPanel center={{ ...enabledCenter }} onUpdated={vi.fn()} />);
  await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
  expect((await screen.findByRole('alert')).textContent).toContain('Temporary server error');
  expect(screen.getByRole('button', { name: 'Record payment' })).toBeTruthy();
});

it('removes the withdrawn proof locally even when the center refresh fails in withdraw-only mode', async () => {
  get.mockResolvedValueOnce({ ...recording, withdraw_only: true, periods: [], reservations: [], settlements: [proof] });
  withdraw.mockResolvedValueOnce(undefined);
  fetchCenter.mockRejectedValueOnce(new Error('Network down'));

  render(<RemittanceRecordingPanel center={{ ...center, remittance_recording_enabled: true }} onUpdated={vi.fn()} />);
  fireEvent.click(await screen.findByRole('button', { name: 'Withdraw proof' }));
  const dialog = screen.getByRole('dialog');
  fireEvent.change(within(dialog).getByLabelText('Why are you withdrawing this proof?'), { target: { value: 'duplicate' } });
  fireEvent.click(within(dialog).getByRole('button', { name: 'Withdraw proof' }));

  await waitFor(() => expect(screen.getByRole('status').textContent).toContain('Refresh this page for updated balances.'));
  expect(screen.queryByText(/TEST-ACH/)).toBeNull();
  expect(screen.queryByRole('button', { name: 'Withdraw proof' })).toBeNull();
  expect(get).toHaveBeenCalledTimes(1);
});

it('exposes withdrawal when unresolved proof appears with recording switched off', async () => {
  const onUpdated = vi.fn();
  const { rerender } = render(<RemittanceRecordingPanel center={{ ...center, remittance_recording_enabled: false }} onUpdated={onUpdated} />);
  expect(get).not.toHaveBeenCalled();

  get.mockResolvedValue({ ...recording, withdraw_only: true, periods: [], reservations: [], settlements: [proof] });
  rerender(<RemittanceRecordingPanel center={{ ...center, remittance_recording_enabled: true }} onUpdated={onUpdated} />);
  expect(await screen.findByRole('button', { name: 'Withdraw proof' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Correct evidence' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Record payment' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Attest wage delivery' })).toBeNull();

  withdraw.mockResolvedValue(undefined);
  const afterWithdraw = { ...center, remittance_recording_enabled: false };
  fetchCenter.mockResolvedValue({ payroll_liability_center: afterWithdraw });
  fireEvent.click(screen.getByRole('button', { name: 'Withdraw proof' }));
  const dialog = screen.getByRole('dialog');
  fireEvent.change(within(dialog).getByLabelText('Why are you withdrawing this proof?'), { target: { value: 'duplicate' } });
  fireEvent.click(within(dialog).getByRole('button', { name: 'Withdraw proof' }));
  await waitFor(() => expect(onUpdated).toHaveBeenCalledWith(afterWithdraw));
  rerender(<RemittanceRecordingPanel center={afterWithdraw} onUpdated={onUpdated} />);
  expect(get).toHaveBeenCalledTimes(1);
  expect(screen.getByRole('status').textContent).toContain('Payment proof withdrawn.');
});

it('merges overlapping pages using the latest row for each proof, payroll, and reservation', async () => {
  const payment = recording.reservations[0];
  get.mockResolvedValueOnce({ ...recording, next_page: 2, settlements: [proof] })
    .mockResolvedValueOnce({
      ...recording,
      settlements: [{ ...proof, reference: 'UPDATED-ACH' }],
      reservations: [{ ...payment, payment_method: 'check', check_number: '7000', prepared_at: '2026-10-15' }],
    });

  render(<RemittanceRecordingPanel center={{ ...center, remittance_recording_enabled: true }} onUpdated={vi.fn()} />);
  fireEvent.click(await screen.findByRole('button', { name: 'Load more evidence and payrolls' }));
  await screen.findByText(/UPDATED-ACH/);
  expect(screen.queryByText(/TEST-ACH/)).toBeNull();

  fireEvent.click(screen.getByRole('button', { name: 'Record payment' }));
  fireEvent.change(screen.getByLabelText('Total payment'), { target: { value: '100' } });
  fireEvent.change(screen.getByRole('spinbutton', { name: /Amount for guam income tax withheld/ }), { target: { value: '100' } });
  const prepared = screen.getByRole<HTMLInputElement>('checkbox', { name: /Check #7000.*saved for printing/ });
  expect(prepared.disabled).toBe(true);
  expect(screen.queryByRole('checkbox', { name: /Payment #61/ })).toBeNull();
  expect(screen.getAllByRole('spinbutton', { name: /Amount for guam income tax withheld/ })).toHaveLength(1);
});

it('sends one wage delivery attestation when the form is submitted twice at once', async () => {
  const save = deferredSave();
  attest.mockReturnValue(save.promise);
  get.mockResolvedValue(recording);
  fetchCenter.mockResolvedValue({ payroll_liability_center: center });
  render(<RemittanceRecordingPanel center={center} onUpdated={vi.fn()} />);
  fireEvent.click(await screen.findByRole('button', { name: 'Attest wage delivery' }));
  const form = screen.getByRole('dialog').querySelector('form')!;
  act(() => {
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
  });
  expect(attest).toHaveBeenCalledOnce();
  await act(async () => save.resolve({}));
});
