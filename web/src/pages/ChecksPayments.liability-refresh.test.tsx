// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { NonEmployeeCheck, PayrollLiabilityCenter as LiabilityCenter } from '@/types';
import { ChecksPayments } from './ChecksPayments';

// Record payment lives in the liability center; here it only reports what
// it saved, as onUpdated does after a recording.
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1 }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ hasCapability: () => false }) }));
const registerVersions = vi.hoisted(() => [] as number[]);
vi.mock('@/components/checks/CheckRegister', () => ({
  CheckRegister: ({ refreshVersion }: { refreshVersion: number }) => { registerVersions.push(refreshVersion); return null; },
}));
const emptyCenter = { company_id: 7, obligations: [], payments: [], totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, overdue_count: 0 } };
vi.mock('@/components/payroll/PayrollLiabilityCenter', () => ({
  PayrollLiabilityCenter: ({ onUpdated }: { onUpdated: (center: LiabilityCenter) => void }) => (
    <button type="button" onClick={() => onUpdated(emptyCenter as unknown as LiabilityCenter)}>Recorded a payment</button>
  ),
}));

const json = (data: unknown): Response => new Response(JSON.stringify(data), { status: 200, headers: { 'Content-Type': 'application/json' } });
// A fictional printed FIT deposit check reserving taxes owed.
const reserved = {
  id: 41, pay_period_id: 4, company_id: 7, check_number: '5020', payable_to: 'Treasurer of Guam', amount: 88,
  check_type: 'tax_deposit', payment_period_type: 'pay_period', payment_method: 'check', line_items: [], print_count: 1,
  printed_at: '2026-12-01T00:00:00Z', voided: false, check_status: 'printed', liability_payment: true,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
} as unknown as NonEmployeeCheck;

let afterRecording: NonEmployeeCheck = reserved;
let recorded = false;
beforeEach(() => {
  registerVersions.length = 0;
  recorded = false;
  fetchMock.mockReset();
  fetchMock.mockImplementation(async (url) => {
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [recorded ? afterRecording : reserved] });
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: emptyCenter });
    return new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

it.each([
  ['marks the check paid', { ...reserved, paid_at: '2026-12-03T00:00:00Z', check_status: 'paid' } as NonEmployeeCheck, 'paid'],
  ['voids the reservation', { ...reserved, voided: true, check_status: 'voided' } as NonEmployeeCheck, 'voided'],
])('reloads the payments and the check register after Record payment %s', async (_label, updated, status) => {
  afterRecording = updated;
  const user = userEvent.setup();
  render(<MemoryRouter initialEntries={['/checks-payments?tab=taxes-owed']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
  await screen.findByRole('button', { name: 'Recorded a payment' });
  const lists = () => fetchMock.mock.calls.filter(([url]) => /\/admin\/non_employee_checks(\?|$)/.test(url)).length;
  await waitFor(() => expect(lists()).toBe(1));

  recorded = true;
  await user.click(screen.getByRole('button', { name: 'Recorded a payment' }));
  await waitFor(() => expect(lists()).toBe(2));

  // The register opens already refreshed, and Payments shows the payment as it is now.
  await user.click(screen.getByRole('tab', { name: 'Check register' }));
  await waitFor(() => expect(Math.max(...registerVersions)).toBeGreaterThan(0));
  await user.click(screen.getByRole('tab', { name: 'Payments' }));
  const row = await waitFor(() => { const found = document.querySelector<HTMLElement>('[data-payment-id="41"]'); expect(found).toBeTruthy(); return found!; });
  expect(within(row).getByText(status === 'paid' ? 'Paid' : 'Voided')).toBeTruthy();
});
