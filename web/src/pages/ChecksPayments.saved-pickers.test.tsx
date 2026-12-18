// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { PayrollLiabilityCenterObligation } from '@/types';
import { ChecksPayments } from './ChecksPayments';

// The new-payment form, filled in from a saved payee or template, then saved
// through the same create request as a payment typed by hand. Fictional data.
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1 }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ hasCapability: () => false }) }));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => null }));
const obligation = {
  pay_period_id: 4, authority: 'Guam Department of Revenue and Taxation', category: 'guam_income_tax_withheld',
  period_start: '2026-11-16', period_end: '2026-11-30', unreserved_amount: 412.5, entry_ids: [91],
} as unknown as PayrollLiabilityCenterObligation;
vi.mock('@/components/payroll/PayrollLiabilityCenter', () => ({
  PayrollLiabilityCenter: ({ onPrepare }: { onPrepare: (obligations: PayrollLiabilityCenterObligation[]) => void }) => (
    <button type="button" onClick={() => onPrepare([obligation])}>Prepare the FIT obligation</button>
  ),
}));

const json = (data: unknown, status = 200): Response => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
const emptyCenter = { company_id: 7, obligations: [], payments: [], totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, overdue_count: 0 } };
const stamp = { deactivated_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z' };
const templates = [{
  id: 1, name: 'Monthly GRT', check_payee_id: 10, payee_name: 'Treasurer of Guam', payee_active: true, check_type: 'grt',
  payment_period_type: 'month', memo_pattern: 'GRT {Month} {Year}', memo_example: 'GRT November 2026',
  default_description: null, active: true, ...stamp,
}];
const payees = [
  { id: 10, name: 'Treasurer of Guam', default_check_type: 'grt', active: true, ...stamp },
  { id: 11, name: 'Island Power Co', default_check_type: 'vendor', active: true, ...stamp },
];
const prefill = {
  check_payment_template_id: 1, check_payee_id: 10, payable_to: 'Treasurer of Guam', check_type: 'grt',
  payment_period_type: 'month', tax_year: 2026, tax_month: 11, tax_quarter: null,
  memo: 'GRT November 2026', description: null, period_defaulted: true,
};
const created = { id: 77, check_number: '3147', payable_to: 'Treasurer of Guam', amount: 1250, check_type: 'grt', payment_method: 'check', line_items: [], voided: false };

let createBodies: Array<Record<string, unknown>> = [];
let createUrls: string[] = [];
beforeEach(() => {
  Element.prototype.scrollTo = vi.fn() as unknown as typeof Element.prototype.scrollTo;
  window.scrollTo = vi.fn() as unknown as typeof window.scrollTo;
  createBodies = [];
  createUrls = [];
  fetchMock.mockReset();
  fetchMock.mockImplementation(async (url, options) => {
    if (url.includes('/admin/non_employee_checks/next_check_number')) return json({ suggested_check_number: '3147', next_check_number: 3146 });
    if (url.includes('/admin/non_employee_checks') && options?.method === 'POST') {
      createUrls.push(url);
      createBodies.push(JSON.parse(String(options.body)));
      return json({ non_employee_check: created }, 201);
    }
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [] });
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: emptyCenter });
    if (url.includes('/admin/check_payment_templates/1/prefill')) return json({ prefill });
    if (url.includes('/admin/check_payment_templates')) return json({ check_payment_templates: templates, memo_placeholders: [], can_manage: true });
    if (url.includes('/admin/check_payees')) return json({ check_payees: payees, can_manage: true });
    return new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

function renderPage() {
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
}

const picker = () => screen.getByRole('combobox', { name: 'Start from a saved payee or template' });
const textbox = (name: string) => screen.getByRole('textbox', { name }) as HTMLInputElement;
const select = (name: string) => screen.getByRole('combobox', { name }) as HTMLSelectElement;

async function openForm(user: ReturnType<typeof userEvent.setup>) {
  await user.click(await screen.findByRole('button', { name: 'New Payment' }));
  await waitFor(() => expect(textbox('Check number').value).toBe('3147'));
  await waitFor(() => expect(fetchMock.mock.calls.some(([url]) => url.includes('/admin/check_payees'))).toBe(true));
}

async function pick(user: ReturnType<typeof userEvent.setup>, name: RegExp) {
  await user.click(picker());
  await user.click(await screen.findByRole('option', { name }));
}

describe('ChecksPayments saved payee and template pickers', () => {
  it('prefills from a template, keeps every field editable, and saves through the same create request', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    // The lists are read for the client the page is on.
    const listCall = fetchMock.mock.calls.find(([url]) => url.includes('/admin/check_payees'));
    expect((listCall?.[1]?.headers as Record<string, string>)['X-Company-Id']).toBe('7');

    await pick(user, /Monthly GRT/);

    await waitFor(() => expect(textbox('Payable to').value).toBe('Treasurer of Guam'));
    expect(select('Check type').value).toBe('grt');
    expect(select('Tax/reporting period').value).toBe('month');
    expect(textbox('Tax year').value).toBe('2026');
    expect(select('Tax month').value).toBe('11');
    // The memo exactly as the template preview shows it.
    expect(textbox('Memo').value).toBe('GRT November 2026');
    // Templates store no amount or payment method: those stay as they were.
    expect(textbox('Amount').value).toBe('');
    expect(select('Payment method').value).toBe('check');
    expect(screen.getByText(/Filled in Payable to, Check type, Tax\/reporting period and Memo from the template “Monthly GRT”/)).toBeTruthy();
    expect(screen.getByText(/The period is November 2026, the last full month/)).toBeTruthy();
    expect((picker() as HTMLInputElement).value).toBe('Monthly GRT');

    // Every prefilled field can be changed.
    await user.clear(textbox('Memo'));
    await user.type(textbox('Memo'), 'GRT November 2026 (amended)');
    await user.clear(textbox('Payable to'));
    await user.type(textbox('Payable to'), 'Treasurer of Guam - DRT');
    await user.selectOptions(select('Check type'), 'other');
    await user.type(textbox('Amount'), '1250');

    await user.click(screen.getByRole('button', { name: 'Create Payment' }));
    await waitFor(() => expect(createBodies).toHaveLength(1));
    expect(createUrls[0]).toMatch(/\/admin\/non_employee_checks$/);
    const sent = createBodies[0].non_employee_check as Record<string, unknown>;
    expect(sent).toMatchObject({
      payable_to: 'Treasurer of Guam - DRT', check_type: 'other', amount: 1250, payment_method: 'check',
      payment_period_type: 'month', tax_year: 2026, tax_month: 11, memo: 'GRT November 2026 (amended)', check_number: '3147',
    });
    // The pick itself is not sent: the backend has nowhere to record it.
    expect(JSON.stringify(createBodies[0])).not.toMatch(/template|check_payee/);
    expect(createBodies[0].suggested_check_number).toBe('3147');
    // A saved payment closes the form, and a new one starts with no pick.
    await user.click(await screen.findByRole('button', { name: 'New Payment' }));
    expect((picker() as HTMLInputElement).value).toBe('');
    expect(textbox('Memo').value).toBe('');
  });

  it('prefills the name and default type from a saved payee', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Island Power Co/);
    expect(textbox('Payable to').value).toBe('Island Power Co');
    expect(select('Check type').value).toBe('vendor');
    expect(screen.getByText(/Filled in Payable to and Check type from the saved payee “Island Power Co”/)).toBeTruthy();
    await user.type(textbox('Payable to'), ' Ltd');
    expect(textbox('Payable to').value).toBe('Island Power Co Ltd');
  });

  it('clears an untouched pick without asking, putting the form back as it was', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await user.type(textbox('Amount'), '80');
    const monthBefore = select('Tax month').value;
    await pick(user, /Monthly GRT/);
    await waitFor(() => expect(textbox('Memo').value).toBe('GRT November 2026'));

    await user.click(screen.getByRole('button', { name: 'Clear Monthly GRT' }));
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(textbox('Payable to').value).toBe('');
    expect(textbox('Memo').value).toBe('');
    expect(select('Tax month').value).toBe(monthBefore);
    // The amount was typed by hand and the pick never touched it.
    expect(textbox('Amount').value).toBe('80.00');
    expect((picker() as HTMLInputElement).value).toBe('');
  });

  it('asks before a clear would lose changes made after the pick', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Monthly GRT/);
    await waitFor(() => expect(textbox('Memo').value).toBe('GRT November 2026'));
    await user.type(textbox('Memo'), ' - second notice');

    await user.click(screen.getByRole('button', { name: 'Clear Monthly GRT' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Clear “Monthly GRT”?')).toBeTruthy();
    expect(within(dialog).getByText(/Your changes to Memo would be lost/)).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Keep my changes' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(textbox('Memo').value).toBe('GRT November 2026 - second notice');
    expect(textbox('Payable to').value).toBe('Treasurer of Guam');

    await user.click(screen.getByRole('button', { name: 'Clear Monthly GRT' }));
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Clear and lose changes' }));
    await waitFor(() => expect(textbox('Memo').value).toBe(''));
    expect(textbox('Payable to').value).toBe('');
  });

  it('asks before a pick replaces what was typed by hand', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await user.type(textbox('Memo'), 'My own memo');
    await pick(user, /Monthly GRT/);

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Replace what you typed?')).toBeTruthy();
    expect(within(dialog).getByText(/fills in Memo, which you already typed/)).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Keep what I typed' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(textbox('Memo').value).toBe('My own memo');
    expect(textbox('Payable to').value).toBe('');
    expect((picker() as HTMLInputElement).value).toBe('');

    await pick(user, /Monthly GRT/);
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Replace' }));
    await waitFor(() => expect(textbox('Memo').value).toBe('GRT November 2026'));
    expect(textbox('Payable to').value).toBe('Treasurer of Guam');
  });

  it('moves the template memo with the period until the memo is edited', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Monthly GRT/);
    await waitFor(() => expect(textbox('Memo').value).toBe('GRT November 2026'));

    await user.selectOptions(select('Tax month'), '10');
    expect(textbox('Memo').value).toBe('GRT October 2026');
    await user.clear(textbox('Tax year'));
    await user.type(textbox('Tax year'), '2025');
    expect(textbox('Memo').value).toBe('GRT October 2025');

    await user.clear(textbox('Memo'));
    await user.type(textbox('Memo'), 'Late GRT');
    await user.selectOptions(select('Tax month'), '9');
    expect(textbox('Memo').value).toBe('Late GRT');
  });

  it('offers no picker on a payment prepared from payroll liabilities', async () => {
    const user = userEvent.setup();
    renderPage();
    await user.click(await screen.findByRole('button', { name: 'Prepare the FIT obligation' }));
    await screen.findByRole('button', { name: 'Prepare Payment' });
    expect(screen.queryByRole('combobox', { name: 'Start from a saved payee or template' })).toBeNull();
  });
});
