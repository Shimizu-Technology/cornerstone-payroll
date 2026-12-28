// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { NonEmployeeCheck } from '@/types';
import { ChecksPayments } from './ChecksPayments';

// Lost check on a printed tax or other payment: the existing Void, with the
// stop-payment reason, then Clone. Fictional demo payments only.
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
const companyState = vi.hoisted(() => ({ id: 7 }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: companyState.id, activeOrganizationId: 1 }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ hasCapability: () => false }) }));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => <p>Register body</p> }));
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
afterEach(() => { cleanup(); vi.unstubAllGlobals(); companyState.id = 7; });

const isList = (url: URL) => url.pathname.endsWith('/admin/non_employee_checks');

function renderPage(path = '/checks-payments') {
  return render(<MemoryRouter initialEntries={[path]}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
}

const LOST_REASON = 'Lost check — stop payment requested at bank';

it('voids a printed check with the stop-payment reason and says to Clone it for the new one', async () => {
  const printed = payment(3, 'Harbor Supply Demo', { printed_at: '2026-12-20T00:00:00Z', check_status: 'printed', list_status: 'printed', print_count: 1 });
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

  await user.click(await screen.findByRole('button', { name: 'Lost check #4003 to Harbor Supply Demo' }));
  expect((screen.getByRole('textbox', { name: 'Void reason' }) as HTMLInputElement).value).toBe(LOST_REASON);
  expect(screen.getByText(/ask the bank to stop payment/).textContent).toContain('Clone');
  expect(screen.queryByText(/can't be cashed|cannot be cashed/i)).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Confirm' }));

  await waitFor(() => expect(sent).toMatchObject({ reason: LOST_REASON }));
  expect(calls.filter(({ method, url }) => method === 'POST' && !url.pathname.endsWith('/void_check'))).toHaveLength(0);
});

it('offers no Lost check on a check that was never printed, a voided one, or an electronic payment', async () => {
  handler = (url) => isList(url) ? json(listBody([
    payment(4, 'Unprinted Demo'),
    payment(5, 'Voided Demo', { printed_at: '2026-12-20T00:00:00Z', voided: true, list_status: 'voided' }),
    payment(6, 'Transfer Demo', { payment_method: 'ach', check_number: undefined, printed_at: undefined }),
  ])) : undefined;
  renderPage();

  await screen.findByText('Unprinted Demo');
  expect(screen.queryByRole('button', { name: /Lost check/ })).toBeNull();
});

it('points to the Paychecks tab when there are no tax or other payments', async () => {
  handler = (url) => isList(url) ? json(listBody([])) : undefined;
  renderPage();
  const empty = (await screen.findByText('No tax or other payments yet.')).parentElement as HTMLElement;
  expect(within(empty).getByText(/Paychecks are printed from each payday/)).toBeTruthy();
  expect(within(empty).getByRole('link', { name: 'open pay periods' }).getAttribute('href')).toBe('/companies/7/pay-runs');
});
