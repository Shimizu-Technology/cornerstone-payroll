// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { NonEmployeeCheck } from '@/types';
import { ChecksPayments } from './ChecksPayments';
import { rowAction, rowActionNames } from '@/test-support/rowActions';

// Fictional payments in the main Payments view and a linked payment.
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
const companyState = vi.hoisted(() => ({ id: 7, viewOnly: false }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: companyState.id, activeOrganizationId: 1, activeCompany: { id: companyState.id, workspace_can_write: !companyState.viewOnly } }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ hasCapability: () => false }) }));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => <p>Register body</p> }));
vi.mock('@/lib/app-scroll', () => ({ appScroller: () => ({ scrollTo: () => undefined }) }));
vi.mock('@/components/payroll/PayrollLiabilityCenter', () => ({
  PayrollLiabilityCenter: ({ center }: { center: { as_of: string } | null }) => <p>Taxes owed as of {center?.as_of ?? 'nothing yet'}</p>,
}));

const json = (data: unknown, status = 200): Response => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
function payment(id: number, payable_to: string, extra: Partial<NonEmployeeCheck> = {}): NonEmployeeCheck {
  return {
    id, pay_period_id: null, company_id: 7, check_number: String(4000 + id), payable_to, amount: 50 + id, check_type: 'vendor',
    payment_period_type: 'none', payment_method: 'check', line_items: [], print_count: 0, printed_at: null, voided: false,
    check_status: 'unprinted', list_status: 'draft', created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', version: 'v1',
    ...extra,
  } as NonEmployeeCheck;
}
const listBody = (rows: NonEmployeeCheck[], { page = 1, totalPages = 1, count = rows.length } = {}) => ({
  non_employee_checks: rows,
  summary: { count, active_count: count, active_amount: rows.reduce((sum, row) => sum + Number(row.amount), 0) },
  pagination: { page, per_page: 25, total_count: count, total_pages: totalPages, next_page: page < totalPages ? page + 1 : null },
});

type Handler = (url: URL, options?: RequestInit) => Promise<Response> | Response | undefined;
let handler: Handler;
let calls: Array<{ url: URL; method: string }> = [];
beforeEach(() => {
  calls = [];
  fetchMock.mockReset().mockImplementation(async (raw, options) => {
    const url = new URL(raw, 'http://localhost');
    calls.push({ url, method: options?.method ?? 'GET' });
    const answer = await handler(url, options);
    if (answer) return answer;
    if (url.pathname.endsWith('/next_check_number')) return json({ suggested_check_number: '4100', next_check_number: 4100 });
    if (url.pathname.endsWith('/payroll_liability_center')) return json({ payroll_liability_center: null });
    return json({}, 404);
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); companyState.id = 7; companyState.viewOnly = false; });

const isList = (url: URL) => url.pathname.endsWith('/admin/non_employee_checks');

function renderPage(path = '/checks-payments') {
  return render(<MemoryRouter initialEntries={[path]}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
}

it('requires a stop-payment answer for a prepared check and sends the reviewed number', async () => {
  const printed = payment(3, 'Harbor Supply Demo', { prepared_at: '2026-12-20T00:00:00Z', check_status: 'prepared', list_status: 'prepared' });
  let sent: Record<string, unknown> | null = null;
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/3/void_check') && options?.method === 'POST') {
      sent = JSON.parse(String(options.body));
      return json({ non_employee_check: { ...printed, voided: true, list_status: 'voided' } });
    }
    if (isList(url)) return json(listBody([printed]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage();

  await user.click(await rowAction('Lost check #4003 to Harbor Supply Demo'));
  expect(screen.queryByRole('textbox', { name: 'Void reason' })).toBeNull();
  expect(screen.getByText(/may already be on paper/)).toBeTruthy();
  expect(screen.getByText(/review the details for the new payment/)).toBeTruthy();
  expect((screen.getByRole('button', { name: 'Confirm' }) as HTMLButtonElement).disabled).toBe(true);
  const no = screen.getByRole('radio', { name: /^No, because/ }) as HTMLInputElement;
  expect(no.checked).toBe(false);
  await user.click(no);
  expect(screen.queryByText(/can't be cashed|cannot be cashed/i)).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Confirm' }));

  await waitFor(() => expect(sent).toEqual({ expected_check_number: '4003', purpose: 'lost_check', bank_stop_payment: 'destroyed_or_never_left' }));
  expect(await screen.findByRole('button', { name: 'Create payment' })).toBeTruthy();
  expect(calls.filter(({ method, url }) => method === 'POST' && !url.pathname.endsWith('/void_check'))).toHaveLength(0);
});

it('opens the new payment for a lost federal income tax check that Taxes owed never tracked', async () => {
  const lost = payment(6, 'Treasurer Demo', { auto_generated_type: 'fit_deposit', prepared_at: '2026-12-20T00:00:00Z', check_status: 'prepared', list_status: 'prepared' });
  const replacement = payment(16, 'Treasurer Demo', { auto_generated_type: 'fit_deposit', check_number: undefined });
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/6/void_check') && options?.method === 'POST') {
      return json({ non_employee_check: { ...lost, voided: true, list_status: 'voided' }, replacement_check: replacement });
    }
    if (isList(url)) return json(listBody([lost]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage();

  await user.click(await rowAction('Lost check #4006 to Treasurer Demo'));
  expect(screen.getByText(/The new payment is for the same amount. Add its check number/)).toBeTruthy();
  expect(screen.queryByText(/use Taxes owed to prepare/)).toBeNull();
  await user.click(screen.getByRole('radio', { name: 'Yes' }));
  await user.click(screen.getByRole('button', { name: 'Confirm' }));

  expect(await screen.findByText(/Check voided. The new payment is for the same amount/)).toBeTruthy();
  expect(screen.getByRole('tab', { name: 'Payments', selected: true })).toBeTruthy();
});

it('asks about outside printing and offers no Lost check or Void for a cleared payment', async () => {
  handler = (url) => isList(url) ? json(listBody([
    payment(4, 'Unprinted Demo'),
    payment(5, 'Cleared Demo', { printed_at: '2026-12-20T00:00:00Z', list_status: 'cleared' }),
  ])) : undefined;
  const user = userEvent.setup();
  renderPage();

  const cleared = (await screen.findByText('Cleared Demo')).closest('[data-payment-id]') as HTMLElement;
  expect(within(cleared).getByText('Cleared')).toBeTruthy();
  expect(rowActionNames(cleared).filter((name) => /Lost check|Void/.test(name))).toEqual([]);
  await user.click(await rowAction(/Lost check #4004/, screen.getByText('Unprinted Demo').closest('[data-payment-id]') as HTMLElement));
  expect(screen.getByText(/Was it printed outside Payroll/)).toBeTruthy();
});

it('keeps Clone off payroll tax reservations and links an existing voided check to Taxes owed', async () => {
  handler = (url) => isList(url) ? json(listBody([
    payment(4, 'Allocated tax demo', { liability_payment: true, voided: true, list_status: 'voided' }),
  ])) : undefined;
  const user = userEvent.setup();
  renderPage();

  await screen.findByText('Allocated tax demo');
  expect(rowActionNames(document.body)).not.toContain('Clone');
  await user.click(await rowAction('View taxes owed'));
  expect(screen.getByRole('tab', { name: 'Taxes owed', selected: true })).toBeTruthy();
});

it('offers no check changes to a view-only person in this company', async () => {
  companyState.viewOnly = true;
  handler = (url) => isList(url) ? json(listBody([payment(4, 'Checked in the same workspace', { list_status: 'prepared' })])) : undefined;
  renderPage();

  await screen.findByText('Checked in the same workspace');
  expect(rowActionNames(document.body)).toEqual(['Preview', 'Voucher']);
});

it('points to the Paychecks tab when there are no tax or other payments', async () => {
  handler = (url) => isList(url) ? json(listBody([])) : undefined;
  renderPage();
  const empty = (await screen.findByText('No tax or other payments yet.')).parentElement as HTMLElement;
  expect(within(empty).getByText(/Paychecks are printed from each payday/)).toBeTruthy();
  expect(within(empty).getByRole('link', { name: 'open pay periods' }).getAttribute('href')).toBe('/companies/7/pay-runs');
});
