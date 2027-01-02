// @vitest-environment jsdom

import { cleanup, render, screen, within } from '@testing-library/react';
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
let refusal: Record<string, unknown> = {};

beforeEach(() => {
  Element.prototype.scrollTo = vi.fn() as unknown as typeof Element.prototype.scrollTo;
  fetchMock.mockReset().mockImplementation(async (url) => {
    if (url.includes('/check_pdf')) return json(refusal, 422);
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [payment], summary: { count: 1, active_count: 1, active_amount: 100 },
      pagination: { page: 1, per_page: 25, total_count: 1, total_pages: 1, next_page: null } });
    return json({}, 404);
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

async function refused() {
  const user = userEvent.setup();
  render(<MemoryRouter initialEntries={['/checks-payments?tab=payments']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
  const row = (await screen.findByText('Treasurer of Guam')).closest('[data-payment-id]') as HTMLElement;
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
