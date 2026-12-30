// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { CorrectionPanel } from './CorrectionPanel';
import { Card } from '@/components/ui/card';
import type { PayPeriod } from '@/types';
const mocks = vi.hoisted(() => ({ preflight: vi.fn(), reopen: vi.fn(), void: vi.fn(), get: vi.fn(), corrected: vi.fn(), company: 2 }));
vi.mock('@/services/api', () => ({ payPeriodsApi: { correctionPreflight: mocks.preflight, reopenUnpaid: mocks.reopen, void: mocks.void, get: mocks.get, correctedHours: mocks.corrected } }));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({
  useOptionalStepUpRequest: () => async (action: 'void' | 'reopen_unpaid', body: object) => {
    const result = await (action === 'void' ? mocks.void : mocks.reopen)(83, body);
    return { ok: true, json: async () => result };
  },
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: mocks.company }) }));
afterEach(() => { cleanup(); mocks.company = 2; });
const period = { id: 83, company_id: 2, status: 'committed', can_void: true, pay_date: '2026-10-10' } as PayPeriod;
const confirmation = "Example Client / 2026-09-20 to 2026-10-03";
const preflight = { eligible: true, blockers: [], employee_checks: [{ id: 10, check_number: '3108', payee: 'Example Employee', amount: 1393.15, status: 'assigned', already_voided: false }], other_payments: [{ id: 11, check_number: '3109', payee: 'Treasurer of Guam', amount: 103.66, status: 'assigned', already_voided: false }], requires_unpaid_acknowledgement: true };
function mount(inCard = false) {
  vi.clearAllMocks();
  mocks.preflight.mockResolvedValue({ correction_preflight: preflight, void_preflight: preflight, confirmation });
  render(<MemoryRouter initialEntries={['/companies/2/pay-runs/83/work']}><Routes><Route path="/companies/2/pay-runs/83/work" element={inCard ? <Card data-testid="filtered-card"><CorrectionPanel payPeriod={period} returnTo="/companies/2/pay-runs" onPayPeriodChange={vi.fn()} /></Card> : <CorrectionPanel payPeriod={period} returnTo="/companies/2/pay-runs" onPayPeriodChange={vi.fn()} />} /><Route path="/companies/2/pay-runs/86/work" element={<p>Replacement draft 86</p>} /></Routes></MemoryRouter>);
}
it('discloses employee and tax checks and creates a connected draft after unpaid acknowledgement', async () => {
  mount();
  mocks.reopen.mockResolvedValue({ source_pay_period: { ...period, correction_status: 'voided' }, correction_run: { id: 86 } });
  fireEvent.click(screen.getByRole('button', { name: 'Reopen unpaid payroll' }));
  expect(await screen.findByText(/Check #3109 · Treasurer of Guam/)).toBeTruthy();
  const confirm = screen.getByRole('button', { name: 'Reopen and create draft' });
  expect((confirm as HTMLButtonElement).disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Reason for reopening'), { target: { value: 'Include the existing saved loan repayment' } });
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.change(screen.getByLabelText(/Type the client and period/), { target: { value: confirmation } });
  fireEvent.click(confirm);
  await waitFor(() => expect(mocks.reopen).toHaveBeenCalledWith(83, { reason: 'Include the existing saved loan repayment', confirmation, unpaid_acknowledgement: true }));
  expect(await screen.findByText('Replacement draft 86')).toBeTruthy();
});
it('blocks reopening when an associated payment is already delivered', async () => {
  mount();
  mocks.preflight.mockResolvedValue({ correction_preflight: { ...preflight, eligible: false, blockers: ['Check #3108 was delivered to the employee.'] } });
  fireEvent.click(screen.getByRole('button', { name: 'Reopen unpaid payroll' }));
  expect(await screen.findByText('Check #3108 was delivered to the employee.')).toBeTruthy();
  expect(screen.queryByLabelText(/Type the client and period/)).toBeNull();
  expect((screen.getByRole('button', { name: 'Reopen and create draft' }) as HTMLButtonElement).disabled).toBe(true);
  expect(mocks.reopen).not.toHaveBeenCalled();
});
it('voids the entire payroll with payment acknowledgement and preserves a failed server action in the dialog', async () => {
  mount();
  mocks.void.mockRejectedValue(new Error('Another operator recorded payment delivery.'));
  fireEvent.click(screen.getByRole('button', { name: 'Void This Pay Period' }));
  expect(await screen.findByText(/Check #3108 · Example Employee/)).toBeTruthy();
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.change(screen.getByLabelText(/Reason for voiding/), { target: { value: 'Correct an unpaid payroll with a missing deduction' } });
  fireEvent.change(screen.getByLabelText(/Type the client and period/), { target: { value: confirmation } });
  fireEvent.click(screen.getByRole('button', { name: 'Void Pay Period' }));
  await waitFor(() => expect(mocks.void).toHaveBeenCalledWith(83, { reason: 'Correct an unpaid payroll with a missing deduction', confirmation, unpaid_acknowledgement: true, acknowledge_later_runs: false }));
  expect(await screen.findByText(/Another operator recorded payment delivery/)).toBeTruthy();
});


it('uses ordinary void eligibility independently from stricter automatic reopening requirements', async () => {
  mount();
  mocks.preflight.mockResolvedValue({ correction_preflight: { ...preflight, eligible: false, blockers: ['The finalized AIRE source cannot be automatically reopened.'] }, void_preflight: preflight, confirmation });
  fireEvent.click(screen.getByRole('button', { name: 'Reopen unpaid payroll' }));
  expect(await screen.findByText('The finalized AIRE source cannot be automatically reopened.')).toBeTruthy();
  expect((screen.getByRole('button', { name: 'Reopen and create draft' }) as HTMLButtonElement).disabled).toBe(true);
  fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
  fireEvent.click(screen.getByRole('button', { name: 'Void This Pay Period' }));
  expect(await screen.findByRole('checkbox')).toBeTruthy();
  expect(screen.queryByText('The finalized AIRE source cannot be automatically reopened.')).toBeNull();
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.change(screen.getByLabelText(/Type the client and period/), { target: { value: confirmation } });
  expect((screen.getByRole('button', { name: 'Void Pay Period' }) as HTMLButtonElement).disabled).toBe(false);
});


it('places the void dialog outside the filtered pay-period card', async () => {
  mount(true);
  fireEvent.click(screen.getByRole('button', { name: 'Void This Pay Period' }));
  const dialog = await screen.findByRole('dialog');
  expect(screen.getByTestId('filtered-card').contains(dialog)).toBe(false);
  expect(dialog.parentElement?.parentElement).toBe(document.body);
  expect(dialog.parentElement?.className).toContain('fixed inset-0');
  expect(dialog.className).toContain('max-h-[calc(100dvh-2rem)]');
  const reason = screen.getByLabelText(/Reason for voiding/);
  expect(reason.closest('.overflow-y-auto')?.className).toContain('min-h-0');
  expect(screen.getByRole('button', { name: 'Cancel' }).parentElement?.className).toContain('shrink-0');
  expect(mocks.void).not.toHaveBeenCalled();
});

it('preserves reason input, keyboard recovery and background scroll when cancelling a portalled dialog', async () => {
  document.documentElement.style.overflow = 'auto';
  mount(true);
  const opener = screen.getByRole('button', { name: 'Void This Pay Period' });
  opener.focus();
  fireEvent.click(opener);
  const dialog = await screen.findByRole('dialog');
  await waitFor(() => expect(document.activeElement).toBe(dialog));
  // The page behind is held still by index.css's screen-only :has([aria-modal="true"]) lock, not an inline
  // style that two overlapping modals could restore in the wrong order or that would clip printing.
  expect(dialog.getAttribute('aria-modal')).toBe('true');
  expect(document.documentElement.style.overflow).toBe('auto');
  const reason = screen.getByLabelText(/Reason for voiding/);
  fireEvent.change(reason, { target: { value: 'Correct the mistaken standalone deduction' } });
  reason.focus();
  expect(document.activeElement).toBe(reason);
  expect((reason as HTMLTextAreaElement).value).toBe('Correct the mistaken standalone deduction');
  const close = screen.getByRole('button', { name: 'Close dialog' });
  const cancel = screen.getByRole('button', { name: 'Cancel' });
  close.focus();
  fireEvent.keyDown(close, { key: 'Tab', shiftKey: true });
  expect(document.activeElement).toBe(cancel);
  fireEvent.keyDown(cancel, { key: 'Tab' });
  expect(document.activeElement).toBe(close);
  fireEvent.keyDown(reason, { key: 'Escape' });
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  expect(document.activeElement).toBe(opener);
  expect(document.documentElement.style.overflow).toBe('auto');
  expect(mocks.void).not.toHaveBeenCalled();
  document.documentElement.style.overflow = '';
});


it('keeps early reason focus and restores the originating panel if the opener disappears', async () => {
  mount(true);
  const opener = screen.getByRole('button', { name: 'Void This Pay Period' });
  const panel = opener.closest<HTMLElement>('[data-correction-panel]')!;
  opener.focus();
  fireEvent.click(opener);
  const reason = screen.getByLabelText(/Reason for voiding/);
  reason.focus();
  await new Promise((resolve) => window.setTimeout(resolve, 20));
  expect(document.activeElement).toBe(reason);
  opener.remove();
  fireEvent.keyDown(reason, { key: 'Escape' });
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  expect(document.activeElement).toBe(panel);
  expect(mocks.void).not.toHaveBeenCalled();
});


it('returns to its own panel when pointer activation did not focus the opener', async () => {
  mount(true);
  const unrelated = document.createElement('input');
  document.body.append(unrelated);
  unrelated.focus();
  const opener = screen.getByRole('button', { name: 'Void This Pay Period' });
  const panel = opener.closest<HTMLElement>('[data-correction-panel]')!;
  fireEvent.click(opener); // Safari pointer/AX activation can leave focus elsewhere.
  const reason = await screen.findByLabelText(/Reason for voiding/);
  fireEvent.keyDown(reason, { key: 'Escape' });
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  expect(document.activeElement).toBe(panel);
  expect(document.activeElement).not.toBe(unrelated);
  expect(mocks.void).not.toHaveBeenCalled();
  unrelated.remove();
});


it('refreshes the parent pay period after source confirmation and exposes refresh failures for retry', async () => {
  vi.clearAllMocks();
  const onChange = vi.fn();
  const linked = { ...period, source_correction_required: false, source_payment_blocker: null };
  mocks.corrected.mockResolvedValue({ corrected_hours: { required: true, status: 'confirmed', items: [] } });
  mocks.get.mockRejectedValueOnce(new Error('Payroll refresh unavailable')).mockResolvedValueOnce({ pay_period: linked });
  render(<MemoryRouter><CorrectionPanel payPeriod={{ ...period, source_correction_required: true }} onPayPeriodChange={onChange} returnTo="/companies/2/pay-runs" /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Refresh connection' }));
  expect((await screen.findByRole('alert')).textContent).toContain('Payroll refresh unavailable');
  expect(onChange).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: 'Refresh connection' }));
  await waitFor(() => expect(mocks.get).toHaveBeenCalledWith(83, 2));
  await waitFor(() => expect(onChange).toHaveBeenCalledExactlyOnceWith(linked));
});

it('ignores a parent period refresh that completes after the operator changes payroll context', async () => {
  vi.clearAllMocks();
  const onChange = vi.fn();
  let resolve!: (value: { pay_period: PayPeriod }) => void;
  mocks.corrected.mockResolvedValue({ corrected_hours: { required: true, status: 'confirmed', items: [] } });
  mocks.get.mockReturnValue(new Promise(yes => { resolve = yes; }));
  const { rerender } = render(<MemoryRouter><CorrectionPanel payPeriod={{ ...period, source_correction_required: true }} onPayPeriodChange={onChange} returnTo="/companies/2/pay-runs" /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Refresh connection' }));
  await waitFor(() => expect(mocks.get).toHaveBeenCalledWith(83, 2));
  mocks.company = 8;
  rerender(<MemoryRouter><CorrectionPanel payPeriod={{ ...period, source_correction_required: true }} onPayPeriodChange={onChange} returnTo="/companies/2/pay-runs" /></MemoryRouter>);
  resolve({ pay_period: { ...period, source_correction_required: false } });
  await Promise.resolve();
  expect(onChange).not.toHaveBeenCalled();
});

it('requires an exact typed match and explicit acknowledgement when later runs will be flagged', async () => {
  mount();
  mocks.preflight.mockResolvedValue({ confirmation, void_preflight: { ...preflight, later_committed_run_ids: [84] } });
  fireEvent.click(screen.getByRole('button', { name: 'Void This Pay Period' }));
  expect(await screen.findByText(/Downloaded PDFs, printed copies, and emails/)).toBeTruthy();
  expect(screen.getByText(/Paid or filed Form 500/)).toBeTruthy();
  fireEvent.change(screen.getByLabelText(/Reason for voiding/), { target: { value: 'Correct duplicate synthetic hours' } });
  fireEvent.click(screen.getByLabelText(/none of the payments listed above/));
  const input = screen.getByLabelText(/Type the client and period/);
  const submit = screen.getByRole<HTMLButtonElement>('button', { name: 'Void Pay Period' });
  fireEvent.change(input, { target: { value: 'VOID' } });
  expect(submit.disabled).toBe(true);
  fireEvent.change(input, { target: { value: confirmation } });
  expect(submit.disabled).toBe(true);
  fireEvent.click(screen.getByLabelText(/later committed payrolls will be flagged/));
  expect(submit.disabled).toBe(false);
});
it('names the person on a direct deposit with no check number, from the run’s own payment method', async () => {
  vi.clearAllMocks();
  const deposits = { ...preflight, employee_checks: [
    { id: 10, check_number: null, payee: 'Example Employee', amount: 812.5, status: null, already_voided: false },
    { id: 12, check_number: null, payee: 'Sample Worker', amount: 640, status: null, already_voided: false },
  ], other_payments: [{ id: 10, check_number: null, payee: 'Treasurer of Guam', amount: 50, status: 'assigned', already_voided: false }] };
  mocks.preflight.mockResolvedValue({ correction_preflight: deposits, void_preflight: deposits, confirmation });
  const withItems = { ...period, payroll_items: [{ id: 10, effective_payment_delivery_method: 'direct_deposit' }, { id: 12, effective_payment_delivery_method: 'paper_check' }] } as unknown as PayPeriod;
  render(<MemoryRouter><CorrectionPanel payPeriod={withItems} returnTo="/companies/2/pay-runs" onPayPeriodChange={vi.fn()} /></MemoryRouter>);
  fireEvent.click(screen.getByRole('button', { name: 'Reopen unpaid payroll' }));
  expect(await screen.findByText(/Direct deposit to Example Employee · \$812\.50/)).toBeTruthy();
  expect(screen.getByText(/Paper check for Sample Worker \(no check number yet\) · \$640\.00/)).toBeTruthy();
  // A tax payment that shares an id with an employee row is not called a deposit.
  expect(screen.getByText(/Payment · Treasurer of Guam · \$50\.00/)).toBeTruthy();
  expect(screen.queryByText(/^Payment · Example Employee/)).toBeNull();
});
