// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { NonEmployeeCheck } from '@/types';
import { ChecksPayments } from './ChecksPayments';

const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1 }),
}));
vi.mock('@/contexts/AuthContext', () => ({
  useOptionalAuth: () => ({ hasCapability: () => false }),
}));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => null }));

const json = (data: unknown, status = 200): Response => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
// A fictional printed vendor check.
const printed: NonEmployeeCheck = {
  id: 31, pay_period_id: null, company_id: 7, check_number: '5012', payable_to: 'Reef Supply Co', amount: 125,
  check_type: 'vendor', payment_period_type: 'month', payment_method: 'check', line_items: [], print_count: 1,
  printed_at: '2026-12-01T00:00:00Z', voided: false, check_status: 'printed', created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
} as NonEmployeeCheck;
const linked = { ...printed, supersession: { payroll_item_id: 8, payroll_check_number: '5012', reason: 'Same paper check', linked_at: '2026-12-02T00:00:00Z' } };

beforeEach(() => {
  fetchMock.mockReset();
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

it('clears an earlier list load error when the list reloads after linking a payroll duplicate', async () => {
  let listCalls = 0;
  fetchMock.mockImplementation(async (url) => {
    if (url.includes('/payroll_matches')) return json({ payroll_matches: [{ payroll_item_id: 8, employee_name: 'Mia Santos', pay_period_id: 4, pay_date: '2026-12-01', check_number: '5012', net_pay: 125 }] });
    if (url.includes('/supersede_with_payroll_item')) return json({ non_employee_check: linked });
    if (url.includes('/admin/non_employee_checks')) {
      listCalls += 1;
      if (listCalls === 2) return json({ error: 'Checks did not load.' }, 500);
      return json({ non_employee_checks: [listCalls === 1 ? printed : linked] });
    }
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: { company_id: 7, obligations: [], payments: [], totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, overdue_count: 0 } } });
    return new Response(null, { status: 404 });
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await screen.findByRole('button', { name: 'Link payroll duplicate' });
  await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by status' }), 'all');
  expect(await screen.findByText('Checks did not load.')).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Link payroll duplicate' }));

  const dialog = screen.getByRole('dialog');
  await user.type(within(dialog).getByLabelText('Why are these the same physical check?'), 'Verified the same paper check number and amount.');
  await user.click(within(dialog).getByRole('checkbox'));
  await user.click(within(dialog).getByRole('button', { name: 'Link duplicate' }));

  await waitFor(() => expect(screen.getByText(/Check linked to the payroll check it duplicated/)).toBeTruthy());
  expect(screen.queryByText('Checks did not load.')).toBeNull();
});

// A fictional unprinted GRT draft (no check number yet).
const draft: NonEmployeeCheck = {
  ...printed, id: 32, check_number: null, payable_to: 'Treasurer of Guam', check_type: 'grt', print_count: 0,
  printed_at: undefined, check_status: 'pending',
} as unknown as NonEmployeeCheck;

function routeFetch(checks: NonEmployeeCheck[], extra?: (url: string, options?: RequestInit) => Response | null) {
  fetchMock.mockImplementation(async (url, options) => {
    const handled = extra?.(url, options);
    if (handled) return handled;
    if (url.includes('/admin/non_employee_checks/next_check_number')) return json({ suggested_check_number: '3147', next_check_number: 3146 });
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: checks });
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: { company_id: 7, obligations: [], payments: [], totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, overdue_count: 0 } } });
    return new Response(null, { status: 404 });
  });
}

it('labels Delete and asks in place before deleting', async () => {
  let deleted = false;
  routeFetch([draft], (_url, options) => {
    if (options?.method === 'DELETE') { deleted = true; return json({ message: 'deleted' }); }
    return null;
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await user.click(await screen.findByRole('button', { name: 'Delete' }));
  const question = screen.getByRole('group', { name: 'Delete the payment to Treasurer of Guam?' });
  await user.click(within(question).getByRole('button', { name: 'Keep it' }));
  expect(deleted).toBe(false);

  await user.click(screen.getByRole('button', { name: 'Delete' }));
  await user.click(screen.getByRole('button', { name: 'Delete payment' }));
  await waitFor(() => expect(deleted).toBe(true));
});

it('shows a numberless draft as a draft and keeps it from being previewed or printed', async () => {
  routeFetch([draft]);
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  expect(await screen.findByText('Draft · no check number yet')).toBeTruthy();
  expect((screen.getByRole('button', { name: 'Preview' }) as HTMLButtonElement).disabled).toBe(true);
  expect((screen.getByRole('button', { name: 'Mark Printed' }) as HTMLButtonElement).disabled).toBe(true);
});

it('fills a new paper payment with the suggested next number', async () => {
  routeFetch([printed]);
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await screen.findByText('Reef Supply Co');
  await user.click(screen.getByRole('button', { name: 'New Payment' }));
  await waitFor(() => expect((screen.getByRole('textbox', { name: 'Check number' }) as HTMLInputElement).value).toBe('3147'));
  expect(screen.getByText(/Suggested next check number/)).toBeTruthy();
  await user.clear(screen.getByRole('textbox', { name: 'Check number' }));
  expect(screen.getByRole('button', { name: 'Use #3147' })).toBeTruthy();
});

it('opens one payment from a link and can show all again', async () => {
  routeFetch([printed, draft]);
  const user = userEvent.setup();
  render(<MemoryRouter initialEntries={['/checks-payments?payment=32']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  expect(await screen.findByText(/Showing one payment from a link: Treasurer of Guam/)).toBeTruthy();
  expect(screen.queryByText('Reef Supply Co')).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Show all payments' }));
  expect(await screen.findByText('Reef Supply Co')).toBeTruthy();
});
