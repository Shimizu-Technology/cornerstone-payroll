// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ChecksPayments } from './ChecksPayments';

const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1 }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ hasCapability: () => false }) }));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => null }));
vi.mock('@/components/payroll/PayrollLiabilityCenter', () => ({ PayrollLiabilityCenter: () => <p>The list of taxes owed</p> }));

const json = (data: unknown): Response => new Response(JSON.stringify(data), { status: 200, headers: { 'Content-Type': 'application/json' } });
const payday = (id: number, pay_date: string, unreserved_amount: number) => ({
  entry_ids: [id], authority: 'Guam Department of Revenue and Taxation', status: 'outstanding', pay_date, unreserved_amount,
  amount: unreserved_amount, outstanding_amount: unreserved_amount, period_end: pay_date,
});
const center = { company_id: 7, obligations: [payday(1, '2026-12-03', 100), payday(2, '2026-12-17', 150)], payments: [],
  totals: { calculated_amount: 250, prepared_amount: 0, paid_amount: 0, outstanding_amount: 250, overdue_count: 0 } };

beforeEach(() => {
  fetchMock.mockReset();
  fetchMock.mockImplementation(async (url) => {
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [] });
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: center });
    return new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

it('shows what is owed, for which paydays, and asks about an amount that matches nothing', async () => {
  const user = userEvent.setup();
  render(<MemoryRouter initialEntries={['/checks-payments']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
  await user.click(await screen.findByRole('button', { name: /New payment/ }));
  await user.selectOptions(screen.getByLabelText(/^What is this payment for/), 'tax_deposit');
  fireEvent.change(screen.getByLabelText(/^Payable to/), { target: { value: 'Treasurer of Guam' } });
  expect(await screen.findByText('$250.00')).toBeTruthy();
  expect(screen.getByText(/Payroll shows \$250\.00 owed to .* for Dec 3, 2026 and Dec 17, 2026\./)).toBeTruthy();

  const amount = screen.getByLabelText(/^Amount/);
  fireEvent.change(amount, { target: { value: '200' } });
  expect(screen.getByText('This is $50.00 less than is owed, and it doesn’t match a payday, month or quarter.')).toBeTruthy();
  // Paying one payday, or all of them, is ordinary.
  for (const value of ['150', '250']) {
    fireEvent.change(amount, { target: { value } });
    expect(screen.queryByText(/than is owed/)).toBeNull();
  }

  await user.click(screen.getByRole('button', { name: 'Choose from taxes owed' }));
  expect(screen.getByText('The list of taxes owed')).toBeTruthy();
});

it('says taxes in an unpaid payment are still owed, never that nothing is', async () => {
  fetchMock.mockImplementation(async (url) => {
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [] });
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: { ...center,
      obligations: [{ ...payday(1, '2026-12-03', 0), status: 'prepared', outstanding_amount: 100 }] } });
    return new Response(null, { status: 404 });
  });
  const user = userEvent.setup();
  render(<MemoryRouter initialEntries={['/checks-payments']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
  await user.click(await screen.findByRole('button', { name: /New payment/ }));
  await user.selectOptions(screen.getByLabelText(/^What is this payment for/), 'tax_deposit');
  fireEvent.change(screen.getByLabelText(/^Payable to/), { target: { value: 'Treasurer of Guam' } });
  expect(await screen.findByText(/\$100\.00 owed to .* is already in a payment that isn’t marked paid\./)).toBeTruthy();
  expect(document.getElementById('new-payment-owed')!.textContent).toBe('Owed: $100.00, with $100.00 already in a payment');
  expect(screen.queryByText(/nothing owed/)).toBeNull();
  fireEvent.change(screen.getByLabelText(/^Amount/), { target: { value: '100' } });
  expect(screen.getByText(/Check Payments before you save another\./)).toBeTruthy();
});

it('tells what is in an unpaid payment apart from what still needs one', async () => {
  fetchMock.mockImplementation(async (url) => {
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [] });
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: { ...center,
      obligations: [{ ...payday(1, '2026-12-17', 200), status: 'partially_prepared', outstanding_amount: 500 }] } });
    return new Response(null, { status: 404 });
  });
  const user = userEvent.setup();
  render(<MemoryRouter initialEntries={['/checks-payments']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
  await user.click(await screen.findByRole('button', { name: /New payment/ }));
  await user.selectOptions(screen.getByLabelText(/^What is this payment for/), 'tax_deposit');
  fireEvent.change(screen.getByLabelText(/^Payable to/), { target: { value: 'Treasurer of Guam' } });
  expect((await screen.findByText(/^Payroll shows/)).textContent)
    .toBe('Payroll shows $200.00 owed to Guam Department of Revenue and Taxation that isn’t in a payment yet, for the payday Dec 17, 2026.');
  expect(screen.getByText(/^Another \$300\.00 owed to them is already in a payment that isn’t marked paid\./)).toBeTruthy();
  expect(document.getElementById('new-payment-owed')!.textContent).toBe('Owed: $500.00, with $300.00 already in a payment');
});
