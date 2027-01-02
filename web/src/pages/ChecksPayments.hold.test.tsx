// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ChecksPayments } from './ChecksPayments';

// A tax payment whose payroll is on a payment hold. Fictional client.
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1, activeCompany: { id: 7, organization_id: 1, workspace_can_write: true } }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ user: { organization_id: 1 }, hasCapability: () => false }) }));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => null }));
vi.mock('@/components/payroll/PayrollLiabilityCenter', () => ({ PayrollLiabilityCenter: () => null }));

const SENTENCE = 'Server words about changed time.';
const json = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
const payment = { id: 5, pay_period_id: 8, company_id: 7, check_number: '9050', payable_to: 'Treasurer of Guam', amount: 100, check_type: 'tax_deposit',
  payment_period_type: 'pay_period', payment_method: 'check', line_items: [], print_count: 0, printed_at: null, voided: false, check_status: 'unprinted',
  list_status: 'draft', created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', version: 'v1' };
let shown: typeof payment | Record<string, unknown> = payment;
let refusal: Record<string, unknown> = {};

beforeEach(() => {
  shown = payment;
  Element.prototype.scrollTo = vi.fn() as unknown as typeof Element.prototype.scrollTo;
  fetchMock.mockReset().mockImplementation(async (url) => {
    if (/\/(check_pdf|mark_printed|mark_paid)/.test(url)) return json(refusal, 422);
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [shown], summary: { count: 1, active_count: 1, active_amount: 100 },
      pagination: { page: 1, per_page: 25, total_count: 1, total_pages: 1, next_page: null } });
    return json({}, 404);
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

const lists = () => fetchMock.mock.calls.filter(([url]) => /\/non_employee_checks(\?|$)/.test(url)).length;

async function openRow() {
  const user = userEvent.setup();
  render(<MemoryRouter initialEntries={['/checks-payments?tab=payments']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
  const row = (await screen.findByText('Treasurer of Guam')).closest('[data-payment-id]') as HTMLElement;
  return { user, row };
}

async function refused() {
  const { user, row } = await openRow();
  await user.click(within(row).getByRole('button', { name: /preview/i }));
  return screen.findByRole('alert');
}

it('links a refused tax check to the payroll that is on hold', async () => {
  refusal = { error: SENTENCE, code: 'payroll_source_changed', pay_period_id: 8 };
  const toast = await refused();
  expect(toast.textContent).toContain('Someone changed time after this payroll was committed.');
  expect(within(toast).getByRole('link', { name: 'Open the pay run' }).getAttribute('href')).toBe('/companies/7/pay-runs/8/work#payroll-source-freshness');
});

it('keeps the server’s sentence alone when it names no hold, as with the rule off', async () => {
  refusal = { error: SENTENCE };
  const toast = await refused();
  expect(toast.textContent).toContain(SENTENCE);
  expect(within(toast).queryByRole('link')).toBeNull();
});

const RECORD_LATER = 'If you already sent this payment, record it once the hold is cleared.';

async function recordPaid() {
  shown = { ...payment, printed_at: '2026-12-02T00:00:00Z', print_count: 1, check_status: 'printed', list_status: 'printed' };
  const { user, row } = await openRow();
  const before = lists();
  await user.click(within(row).getByRole('button', { name: /mark paid/i }));
  const dialog = await screen.findByRole('dialog', { name: 'Confirm payment was issued' });
  await user.click(within(dialog).getByRole('button', { name: 'Confirm Paid' }));
  return before;
}

it('says why a payment can’t be marked paid, what to do if it already went out, and links to the hold', async () => {
  refusal = { error: `${SENTENCE} ${RECORD_LATER}`, code: 'payroll_source_changed', pay_period_id: 8 };
  const before = await recordPaid();
  const toast = await screen.findByRole('alert');
  expect(toast.textContent).toContain('Someone changed time after this payroll was committed.');
  expect(toast.textContent).toContain(RECORD_LATER);
  expect(toast.textContent).not.toContain(SENTENCE);
  expect(within(toast).getByRole('link', { name: 'Open the pay run' }).getAttribute('href')).toBe('/companies/7/pay-runs/8/work#payroll-source-freshness');
  expect(screen.queryByRole('dialog')).toBeNull();
  await waitFor(() => expect(lists()).toBeGreaterThan(before));
});

it('keeps any other refusal to mark it paid as it was', async () => {
  refusal = { error: SENTENCE };
  await recordPaid();
  expect((await screen.findAllByText(new RegExp(SENTENCE))).length).toBeGreaterThan(0);
  expect(screen.queryByText(RECORD_LATER)).toBeNull();
  expect(screen.queryByRole('link', { name: 'Open the pay run' })).toBeNull();
  expect(screen.getByRole('dialog', { name: 'Confirm payment was issued' })).toBeTruthy();
});
