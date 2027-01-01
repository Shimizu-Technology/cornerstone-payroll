// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { NonEmployeeCheck } from '@/types';
import { ChecksPayments } from './ChecksPayments';

const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1 }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ hasCapability: () => false }) }));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => <p>Register body</p> }));
vi.mock('@/components/payroll/PayrollLiabilityCenter', () => ({ PayrollLiabilityCenter: () => <p>Taxes owed body</p> }));
// The More menu as a firm admin sees it; which tab shows it is what's tested here.
vi.mock('@/components/checks/CheckCatchUpLink', () => ({ CatchUpMenu: () => <button type="button">More</button> }));

const json = (data: unknown, status = 200): Response => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
// Fictional demo payments.
const grt: NonEmployeeCheck = {
  id: 51, pay_period_id: null, company_id: 7, check_number: '03145', payable_to: 'Treasurer of Guam', amount: 3156.77,
  check_type: 'grt', payment_period_type: 'month', tax_year: 2026, tax_month: 11, payment_method: 'check', line_items: [],
  print_count: 1, printed_at: '2026-12-10T01:00:00Z', printed_by_name: null, voided: false, check_status: 'printed', list_status: 'printed',
  memo: 'November 2026 GRT', created_by_name: 'Demo Preparer', created_at: '2026-12-09T00:00:00Z', updated_at: '2026-12-10T01:00:00Z', version: 'v1',
} as NonEmployeeCheck;
const fit: NonEmployeeCheck = {
  ...grt, id: 52, check_number: '3146', check_type: 'tax_deposit', amount: 181.25, memo: 'FIT deposit', payment_period_type: 'pay_period',
  pay_period_id: 9, pay_period: { id: 9, start_date: '2026-11-16', end_date: '2026-11-30', pay_date: '2026-12-05' },
  printed_by_name: 'Demo Printer', paid_at: '2026-12-06T02:00:00Z', payment_date: '2026-12-06', paid_by_name: 'Demo Recorder',
  check_status: 'paid', list_status: 'paid', payer: null,
} as NonEmployeeCheck;

let listUrls: string[] = [];
let exportUrls: string[] = [];
beforeEach(() => {
  listUrls = [];
  exportUrls = [];
  fetchMock.mockReset().mockImplementation(async (url) => {
    if (url.includes('/admin/non_employee_checks/export')) {
      exportUrls.push(url);
      return new Response(new Blob(['Payee\n']), { status: 200, headers: { 'Content-Type': 'text/csv', 'Content-Disposition': 'attachment; filename="checks_payments_2026-12-19.csv"' } });
    }
    if (url.includes('/admin/non_employee_checks/next_check_number')) return json({ suggested_check_number: '3147', next_check_number: 3146 });
    if (/\/admin\/non_employee_checks(\?|$)/.test(url)) {
      listUrls.push(url);
      const page = new URL(url, 'http://localhost').searchParams.get('page');
      return json({ non_employee_checks: page === '2' ? [fit] : [grt],
        summary: { count: 27, active_count: 26, active_amount: 41234.5 },
        pagination: { page: Number(page), per_page: 25, total_count: 27, total_pages: 2, next_page: page === '2' ? null : 2 } });
    }
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: { company_id: 7, obligations: [], payments: [], totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, overdue_count: 0 } } });
    return new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', fetchMock);
  vi.stubGlobal('URL', Object.assign(URL, { createObjectURL: () => 'blob:csv', revokeObjectURL: () => undefined }));
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

function Location() {
  const location = useLocation();
  return <output aria-label="Location">{location.pathname + location.search}</output>;
}

function renderPage(path = '/checks-payments') {
  return render(<MemoryRouter initialEntries={[path]}><FeedbackProvider><ChecksPayments /><Location /></FeedbackProvider></MemoryRouter>);
}
const lastList = () => new URL(listUrls[listUrls.length - 1], 'http://localhost').searchParams;

it('opens on Payments, keeps the tab in the URL and says what each tab is for', async () => {
  const user = userEvent.setup();
  renderPage();

  const payments = await screen.findByRole('tab', { name: 'Payments' });
  expect(payments.getAttribute('aria-selected')).toBe('true');
  expect(screen.getByText(/Every check and electronic payment for this client, newest first/)).toBeTruthy();

  await user.click(screen.getByRole('tab', { name: 'Taxes owed' }));
  expect(screen.getByLabelText('Location').textContent).toBe('/checks-payments?tab=taxes-owed');
  expect(screen.getByText('Taxes owed body')).toBeTruthy();
  expect(screen.getByText(/Payroll taxes and withholdings owed to each agency/)).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'New payment' })).toBeNull();

  // Arrow keys move between tabs.
  await user.keyboard('{ArrowRight}');
  expect(screen.getByLabelText('Location').textContent).toBe('/checks-payments?tab=register');
  expect(screen.getByText('Register body')).toBeTruthy();
  expect(screen.getByText(/Every paper check, paychecks included/)).toBeTruthy();
});

it('opens the tab a link names', async () => {
  renderPage('/checks-payments?tab=register');
  expect(await screen.findByText('Register body')).toBeTruthy();
  expect(screen.getByRole('tab', { name: 'Check register' }).getAttribute('aria-selected')).toBe('true');
});

it('clears the linked payday and company when changing tabs', async () => {
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=taxes-owed&payday=29&company=7');
  await user.click(await screen.findByRole('tab', { name: 'Check register' }));
  expect(screen.getByLabelText('Location').textContent).toBe('/checks-payments?tab=register');
  await user.click(screen.getByRole('tab', { name: 'Taxes owed' }));
  expect(screen.getByLabelText('Location').textContent).toBe('/checks-payments?tab=taxes-owed');
});

it('asks the server for each page and filter, and shows the server’s count and total for the whole set', async () => {
  const user = userEvent.setup();
  renderPage();

  await screen.findByText('Treasurer of Guam');
  expect(lastList().get('page')).toBe('1');
  expect(lastList().get('per_page')).toBe('25');
  expect(lastList().get('active')).toBe('true');
  // The banner is the server's figure for all 27, not this page's one payment.
  expect(screen.getByText('$41,234.50')).toBeTruthy();
  expect(screen.getByText(/27 payments/)).toBeTruthy();
  expect(screen.getByText(/1 voided or duplicate not counted/)).toBeTruthy();
  expect(screen.getByText('Page 1 of 2')).toBeTruthy();

  await user.click(screen.getByRole('button', { name: /Older/ }));
  await waitFor(() => expect(lastList().get('page')).toBe('2'));
  expect(await screen.findByText('Page 2 of 2')).toBeTruthy();

  // Searching, a status and a date go to the server, and start again at page 1.
  await user.type(screen.getByRole('searchbox', { name: 'Search payments' }), 'GRT');
  await waitFor(() => expect(lastList().get('q')).toBe('GRT'));
  expect(lastList().get('page')).toBe('1');
  await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by status' }), 'printed');
  await waitFor(() => expect(lastList().get('status')).toBe('printed'));
  expect(lastList().get('active')).toBeNull();
  await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by status' }), 'outside_app');
  await waitFor(() => expect(lastList().get('issued_outside_app')).toBe('true'));
  await user.type(screen.getByLabelText('Payments from'), '2026-11-01');
  await waitFor(() => expect(lastList().get('from')).toBe('2026-11-01'));
  expect(screen.getByText(/match these filters/)).toBeTruthy();
});

it('exports every payment the filters match from the server, not the page on screen', async () => {
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Treasurer of Guam');
  await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by type' }), 'grt');
  await waitFor(() => expect(lastList().get('check_type')).toBe('grt'));

  await user.click(screen.getByRole('button', { name: /Export CSV/ }));
  await waitFor(() => expect(exportUrls).toHaveLength(1));
  const sent = new URL(exportUrls[0], 'http://localhost').searchParams;
  expect(sent.get('check_type')).toBe('grt');
  expect(sent.get('active')).toBe('true');
  expect(sent.get('page')).toBeNull();
  expect(sent.get('per_page')).toBeNull();
});

it('opens a row to show why it exists, who printed it and who recorded it paid', async () => {
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Treasurer of Guam');
  const row = () => document.querySelector<HTMLElement>('[data-payment-id="51"]')!;

  // No GRT reminder in the list itself.
  expect(within(row()).queryByText(/GRT workflow reminder/)).toBeNull();
  const toggle = within(row()).getByRole('button', { name: /^Details/ });
  expect(toggle.getAttribute('aria-expanded')).toBe('false');
  await user.click(toggle);
  expect(toggle.getAttribute('aria-expanded')).toBe('true');
  expect(within(row()).getByText('Tax period November 2026')).toBeTruthy();
  expect(within(row()).getByText(/\(staff member not recorded\)/)).toBeTruthy();
  expect(within(row()).getByText('Not paid yet')).toBeTruthy();

  await user.click(screen.getByRole('button', { name: /Older/ }));
  const paid = await waitFor(() => { const found = document.querySelector<HTMLElement>('[data-payment-id="52"]'); expect(found).toBeTruthy(); return found!; });
  await user.click(within(paid).getByRole('button', { name: /^Details/ }));
  const why = within(paid).getByRole('link', { name: /^Pay period ending Nov 30, payday Dec 5, 2026$|^Pay period ending Nov 30, 2026, payday Dec 5, 2026$/ });
  expect(why.getAttribute('href')).toBe('/pay-periods/9');
  expect(within(paid).getByText(/by Demo Printer$/)).toBeTruthy();
  expect(within(paid).getByText(/^Demo Recorder,/)).toBeTruthy();
  expect(within(paid).getByText('Payer not recorded')).toBeTruthy();
});

it('keeps the GRT reminder in the create form', async () => {
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Treasurer of Guam');
  await user.click(screen.getByRole('button', { name: 'New payment' }));
  expect(screen.queryByText('GRT / Business Privilege Tax workflow')).toBeNull();
  await user.selectOptions(screen.getByRole('combobox', { name: 'What is this payment for?' }), 'grt');
  expect(screen.getByText('GRT / Business Privilege Tax workflow')).toBeTruthy();
});

it('explains every status word in one legend', async () => {
  renderPage();
  await screen.findByText('Treasurer of Guam');
  const legend = screen.getByText('What the statuses mean').closest('details')!;
  for (const word of ['Draft', 'Prepared', 'Printed', 'Paid', 'Issued', 'Cleared', 'Replacement needed', 'Duplicate of a paycheck', 'Voided', 'Issued outside the app',
    'Not started', 'Partly prepared', 'Partly paid', 'Late', 'Credit']) {
    expect(within(legend).getAllByText(word).length).toBeGreaterThan(0);
  }
});

it('offers More only on the Payments tab', async () => {
  const user = userEvent.setup();
  renderPage();
  expect(await screen.findByRole('button', { name: 'More' })).toBeTruthy();
  await user.click(screen.getByRole('tab', { name: 'Taxes owed' }));
  expect(screen.queryByRole('button', { name: 'More' })).toBeNull();
  await user.click(screen.getByRole('tab', { name: 'Check register' }));
  expect(screen.queryByRole('button', { name: 'More' })).toBeNull();
});

it('says the Payments total includes drafts and unpaid payments', async () => {
  renderPage();
  expect(await screen.findByText(/total, drafts and unpaid payments included; 1 voided or duplicate not counted/)).toBeTruthy();
});
