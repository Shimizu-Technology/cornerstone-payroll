// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { PayrollLiabilityCenterObligation } from '@/types';
import { ChecksPayments } from './ChecksPayments';
import { rowAction } from '@/test-support/rowActions';

// The new-payment form, filled in from a saved payee or template, then saved
// through the same create request as a payment typed by hand. Fictional data.
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
const company = vi.hoisted(() => ({ id: 7 }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: company.id, activeOrganizationId: 1 }) }));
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

// A listed payment to clone, and a hook to hold the template prefill back.
const listedCheck = {
  id: 55, company_id: 7, pay_period_id: null, check_number: '3100', payable_to: 'Harbor Finch Supply', amount: 500, check_type: 'vendor',
  payment_method: 'check', payment_period_type: 'none', memo: 'October parts', payment_date: '2026-12-01', check_status: 'pending',
  line_items: [], voided: false, print_count: 0, edit_count: 0, version: '2026-12-01T00:00:00.000000Z', ...stamp,
};
let listed: unknown[] = [];
let prefillGate: Promise<void> | null = null;
let createBodies: Array<Record<string, unknown>> = [];
let createUrls: string[] = [];
beforeEach(() => {
  company.id = 7;
  listed = [];
  prefillGate = null;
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
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: listed });
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: emptyCenter });
    if (url.includes('/admin/check_payment_templates/1/prefill')) {
      if (prefillGate) await prefillGate;
      return json({ prefill });
    }
    if (url.includes('/admin/check_payment_templates')) return json({ check_payment_templates: templates, memo_placeholders: [], can_manage: true });
    if (url.includes('/admin/check_payees')) return json({ check_payees: payees, can_manage: true });
    return new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

function renderPage(path = '/checks-payments') {
  const page = () => <MemoryRouter initialEntries={[path]}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>;
  const view = render(page());
  return { rerender: () => view.rerender(page()) };
}

function holdPrefill() {
  let release!: () => void;
  prefillGate = new Promise<void>((done) => { release = done; });
  return () => release();
}

const picker = () => screen.getByRole('combobox', { name: 'Start from a saved payee or template' });
const textbox = (name: string) => screen.getByRole('textbox', { name }) as HTMLInputElement;
const select = (name: string) => screen.getByRole('combobox', { name }) as HTMLSelectElement;

async function openForm(user: ReturnType<typeof userEvent.setup>) {
  await user.click(await screen.findByRole('button', { name: 'New payment' }));
  await waitFor(() => expect(textbox('Check number').value).toBe('3147'));
  await waitFor(() => expect(fetchMock.mock.calls.some(([url]) => url.includes('/admin/check_payees'))).toBe(true));
}

async function pick(user: ReturnType<typeof userEvent.setup>, name: RegExp) {
  await user.click(picker());
  await user.click(await screen.findByRole('option', { name }));
}

describe('ChecksPayments saved payee and template pickers', () => {
  it('takes back the month GRT brought when the saved payee is cleared', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Island Power Co/);
    expect(select('Tax/reporting period').value).toBe('none');
    await user.selectOptions(select('What is this payment for?'), 'grt');
    expect(select('Tax/reporting period').value).toBe('month');
    await user.click(screen.getByRole('button', { name: /^Clear/ }));
    await user.click(await screen.findByRole('button', { name: 'Clear and lose changes' }));
    expect(select('What is this payment for?').value).toBe('');
    expect(select('Tax/reporting period').value).toBe('none');
  });

  it('keeps the monthly period when a saved GRT payee replaces a GRT template', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Monthly GRT/);
    await waitFor(() => expect(textbox('Memo').value).toBe('GRT November 2026'));
    await pick(user, /^Treasurer of Guam/);
    expect(textbox('Memo').value).toBe('');
    expect(select('What is this payment for?').value).toBe('grt');
    expect(select('Tax/reporting period').value).toBe('month');
  });

  it('keeps a month changed by hand when a saved GRT payee replaces a GRT template', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Monthly GRT/);
    await waitFor(() => expect(textbox('Memo').value).toBe('GRT November 2026'));
    await user.selectOptions(select('Tax month'), '9');
    await pick(user, /^Treasurer of Guam/);
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(select('Tax/reporting period').value).toBe('month');
    expect(select('Tax month').value).toBe('9');
  });

  it('keeps a period the person chose when the saved payee is cleared', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Island Power Co/);
    await user.selectOptions(select('What is this payment for?'), 'grt');
    await user.selectOptions(select('Tax/reporting period'), 'quarter');
    await user.click(screen.getByRole('button', { name: /^Clear/ }));
    await user.click(await screen.findByRole('button', { name: 'Clear and lose changes' }));
    expect(select('Tax/reporting period').value).toBe('quarter');
  });

  it('prefills from a template, keeps every field editable, and saves through the same create request', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    // The lists are read for the client the page is on.
    const listCall = fetchMock.mock.calls.find(([url]) => url.includes('/admin/check_payees'));
    expect((listCall?.[1]?.headers as Record<string, string>)['X-Company-Id']).toBe('7');

    await pick(user, /Monthly GRT/);

    await waitFor(() => expect(textbox('Payable to').value).toBe('Treasurer of Guam'));
    expect(select('What is this payment for?').value).toBe('grt');
    expect(select('Tax/reporting period').value).toBe('month');
    expect(textbox('Tax year').value).toBe('2026');
    expect(select('Tax month').value).toBe('11');
    // The memo exactly as the template preview shows it.
    expect(textbox('Memo').value).toBe('GRT November 2026');
    // Templates store no amount or payment method: those stay as they were.
    expect(textbox('Amount').value).toBe('');
    expect(select('Payment method').value).toBe('check');
    expect(screen.getByText(/Filled in Payable to, What it’s for, Tax\/reporting period and Memo from the template “Monthly GRT”/)).toBeTruthy();
    expect(screen.getByText(/The period is November 2026, the last full month/)).toBeTruthy();
    expect((picker() as HTMLInputElement).value).toBe('Monthly GRT');

    // Every prefilled field can be changed.
    await user.clear(textbox('Memo'));
    await user.type(textbox('Memo'), 'GRT November 2026 (amended)');
    await user.clear(textbox('Payable to'));
    await user.type(textbox('Payable to'), 'Treasurer of Guam - DRT');
    await user.selectOptions(select('What is this payment for?'), 'other');
    await user.type(textbox('Amount'), '1250');

    await user.click(screen.getByRole('button', { name: 'Create payment' }));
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
    await user.click(await screen.findByRole('button', { name: 'New payment' }));
    expect((picker() as HTMLInputElement).value).toBe('');
    expect(textbox('Memo').value).toBe('');
  });

  it('prefills the name and default type from a saved payee', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Island Power Co/);
    expect(textbox('Payable to').value).toBe('Island Power Co');
    expect(select('What is this payment for?').value).toBe('vendor');
    expect(screen.getByText(/Filled in Payable to and What it’s for from the saved payee “Island Power Co”/)).toBeTruthy();
    await user.type(textbox('Payable to'), ' Ltd');
    expect(textbox('Payable to').value).toBe('Island Power Co Ltd');
  });

  it('clears an untouched pick without asking, putting the form back as it was', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await user.type(textbox('Amount'), '80');
    await pick(user, /Monthly GRT/);
    await waitFor(() => expect(textbox('Memo').value).toBe('GRT November 2026'));

    await user.click(screen.getByRole('button', { name: 'Clear Monthly GRT' }));
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(textbox('Payable to').value).toBe('');
    expect(textbox('Memo').value).toBe('');
    expect(select('What is this payment for?').value).toBe('');
    expect(screen.queryByRole('combobox', { name: 'Tax month' })).toBeNull();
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
    // Focus comes back to the picker, but its list stays closed over the filled fields.
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    await new Promise((done) => setTimeout(done, 200));
    expect(document.activeElement).toBe(picker());
    expect(screen.queryByRole('listbox')).toBeNull();
    expect(picker().getAttribute('aria-expanded')).toBe('false');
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

  it('says the period the form has now after the tax month changes, not the one the template filled in', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Monthly GRT/);
    await waitFor(() => expect(screen.getByText(/The period is November 2026, the last full month/)).toBeTruthy());

    await user.selectOptions(select('Tax month'), '10');
    expect(screen.queryByText(/The period is November 2026/)).toBeNull();
    expect(screen.getByText(/You changed the period to October 2026\./)).toBeTruthy();

    // Back to the template's month, the note says so again.
    await user.selectOptions(select('Tax month'), '11');
    expect(screen.getByText(/The period is November 2026, the last full month/)).toBeTruthy();
    expect(screen.queryByText(/You changed the period/)).toBeNull();
  });

  it('gives Payable to and Memo two columns, with Memo up beside the payee fields', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    // Two of the four columns at laptop widths, so a payee name isn't cut off.
    expect(textbox('Payable to').closest('.md\\:col-span-2')).not.toBeNull();
    expect(textbox('Memo').closest('.md\\:col-span-2')).not.toBeNull();
    await user.selectOptions(select('What is this payment for?'), 'grt');
    // Memo comes after what the payment is for, ahead of the method, period and dates,
    // so a template's memo is in view when it fills in.
    const order = (element: Element) => Array.from(document.querySelectorAll('input, select, textarea')).indexOf(element);
    expect(order(textbox('Memo'))).toBeGreaterThan(order(select('What is this payment for?')));
    expect(order(textbox('Memo'))).toBeLessThan(order(select('Payment method')));
    expect(order(textbox('Memo'))).toBeLessThan(order(select('Tax month')));
  });

  it('closes the form when the client changes, so nothing picked for one client is saved for another', async () => {
    const user = userEvent.setup();
    const view = renderPage();
    await openForm(user);
    await pick(user, /Island Power Co/);
    expect(textbox('Payable to').value).toBe('Island Power Co');

    company.id = 8;
    view.rerender();
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Create payment' })).toBeNull());
    await user.click(screen.getByRole('button', { name: 'New payment' }));
    expect(textbox('Payable to').value).toBe('');
    expect((picker() as HTMLInputElement).value).toBe('');
  });

  it('never fills a cloned payment with a template that was still loading', async () => {
    listed = [listedCheck];
    const release = holdPrefill();
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await pick(user, /Monthly GRT/);
    expect(await screen.findByText('Filling in from “Monthly GRT”…')).toBeTruthy();

    await user.click(await rowAction('Clone'));
    await waitFor(() => expect(textbox('Payable to').value).toBe('Harbor Finch Supply'));
    release();
    await new Promise((done) => setTimeout(done, 20));
    expect(textbox('Payable to').value).toBe('Harbor Finch Supply');
    expect(textbox('Memo').value).toBe('October parts');
    expect(select('What is this payment for?').value).toBe('vendor');
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('drops a template still loading when Create is pressed, so the save is not changed underneath', async () => {
    const release = holdPrefill();
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await user.selectOptions(select('What is this payment for?'), 'vendor');
    await user.type(textbox('Payable to'), 'Harbor Finch Supply');
    await user.type(textbox('Amount'), '42');
    await pick(user, /Monthly GRT/);
    expect(await screen.findByText('Filling in from “Monthly GRT”…')).toBeTruthy();
    // The picker keeps focus while it loads, held instead of disabled.
    expect((picker() as HTMLInputElement).readOnly).toBe(true);
    expect(picker().getAttribute('aria-disabled')).toBe('true');

    await user.click(screen.getByRole('button', { name: 'Create payment' }));
    release();
    await waitFor(() => expect(createBodies).toHaveLength(1));
    expect(createBodies[0].non_employee_check).toMatchObject({ payable_to: 'Harbor Finch Supply', amount: 42 });
    await new Promise((done) => setTimeout(done, 20));
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('picks a template with the keyboard and asks before replacing a month picked by hand', async () => {
    const user = userEvent.setup();
    renderPage();
    await openForm(user);
    await user.selectOptions(select('What is this payment for?'), 'grt');
    await user.selectOptions(select('Tax month'), '9');
    picker().focus();
    await user.keyboard('t');
    await waitFor(() => expect(screen.getAllByRole('option').length).toBeGreaterThan(0));
    await user.clear(picker());
    await user.type(picker(), 'monthly');
    await user.keyboard('{Enter}');

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/fills in Tax month, which you already typed/)).toBeTruthy();
    expect(dialog.getAttribute('aria-describedby')).toBe('saved-pick-confirm-description');
    await user.click(within(dialog).getByRole('button', { name: 'Replace' }));
    await waitFor(() => expect(select('Tax month').value).toBe('11'));
    expect(textbox('Memo').value).toBe('GRT November 2026');
  });

  it('offers no picker on a payment prepared from payroll liabilities', async () => {
    const user = userEvent.setup();
    renderPage('/checks-payments?tab=taxes-owed');
    await user.click(await screen.findByRole('button', { name: 'Prepare the FIT obligation' }));
    await screen.findByRole('button', { name: 'Prepare payment' });
    expect(screen.queryByRole('combobox', { name: 'Start from a saved payee or template' })).toBeNull();
  });
});
