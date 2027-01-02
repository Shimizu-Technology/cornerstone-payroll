// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { rowAction, rowActionNames } from '@/test-support/rowActions';
import type { NonEmployeeCheck, PayrollLiabilityCenterObligation } from '@/types';
import { ChecksPayments } from './ChecksPayments';

// Fictional payments and a fictional client. What each payment offers, and how a new one starts.
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
const companyState = vi.hoisted(() => ({ viewOnly: false, demo: false, admin: false }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1, activeCompany: { id: 7, organization_id: 1, demo: companyState.demo, workspace_can_write: !companyState.viewOnly } }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ user: { organization_id: 1 }, hasCapability: (key: string) => companyState.admin && key === 'catch_up_checks' }) }));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => null }));
const owed = (authority: string) => ({
  pay_period_id: 4, authority, category: 'x', period_start: '2026-11-16', period_end: '2026-11-30', unreserved_amount: 500, entry_ids: [91], categories: [{ category: 'retirement_employee', amount: 500 }],
}) as unknown as PayrollLiabilityCenterObligation;
vi.mock('@/components/payroll/PayrollLiabilityCenter', () => ({
  PayrollLiabilityCenter: ({ onPrepare, readOnly }: { readOnly?: boolean; onPrepare: (obligations: PayrollLiabilityCenterObligation[], options?: { paid?: boolean }) => void }) => <>
    <p>{readOnly ? 'Taxes owed, view only' : 'Taxes owed'}</p>
    <button type="button" onClick={() => onPrepare([owed('Guam Department of Revenue and Taxation')])}>Prepare</button>
    <button type="button" onClick={() => onPrepare([owed('United States Treasury')], { paid: true })}>Already paid</button>
    <button type="button" onClick={() => onPrepare([owed('Guam Department of Revenue and Taxation')], { paid: true })}>Already paid DRT</button>
    <button type="button" onClick={() => onPrepare([owed('Demo Benefit Plan')], { paid: true })}>Already paid plan</button>
  </>,
}));

const json = (data: unknown, status = 200): Response => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
const payment = (id: number, payable_to: string, extra: Partial<NonEmployeeCheck> = {}) => ({
  id, pay_period_id: null, company_id: 7, check_number: String(4000 + id), payable_to, amount: 100, check_type: 'vendor',
  payment_period_type: 'none', payment_method: 'check', line_items: [], print_count: 0, printed_at: null, voided: false,
  check_status: 'unprinted', list_status: 'draft', created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', version: 'v1', ...extra,
}) as NonEmployeeCheck;
let rows: NonEmployeeCheck[] = [];
let sent: Array<Record<string, unknown>> = [];
beforeEach(() => {
  rows = [];
  sent = [];
  Element.prototype.scrollTo = vi.fn() as unknown as typeof Element.prototype.scrollTo;
  window.scrollTo = vi.fn() as unknown as typeof window.scrollTo;
  fetchMock.mockReset().mockImplementation(async (url, options) => {
    if (url.includes('/next_check_number')) return json({ suggested_check_number: '4100', next_check_number: 4100 });
    if (url.endsWith('/admin/non_employee_checks') && options?.method === 'POST') {
      sent.push(JSON.parse(String(options.body)).non_employee_check);
      return json({ non_employee_check: payment(77, 'Harbor Supply Demo') }, 201);
    }
    if (url.includes('/admin/non_employee_checks')) {
      return json({ non_employee_checks: rows, summary: { count: rows.length, active_count: rows.length, active_amount: 100 * rows.length },
        pagination: { page: 1, per_page: 25, total_count: rows.length, total_pages: 1, next_page: null } });
    }
    return json({}, 404);
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); Object.assign(companyState, { viewOnly: false, demo: false, admin: false }); });

const Where = () => { const { pathname, search } = useLocation(); return <output aria-label="Address">{pathname + search}</output>; };
const renderPage = (path = '/checks-payments') => render(<MemoryRouter initialEntries={[path]}><FeedbackProvider><ChecksPayments /><Where /></FeedbackProvider></MemoryRouter>);
const rowOf = async (name: string) => (await screen.findByText(name)).closest('[data-payment-id]') as HTMLElement;
const what = () => screen.getByRole('combobox', { name: 'What is this payment for?' }) as HTMLSelectElement;

it('starts a new payment with nothing chosen, and points at each required field left blank', async () => {
  const user = userEvent.setup();
  renderPage();
  await user.click(await screen.findByRole('button', { name: 'New payment' }));
  expect(what().value).toBe('');
  expect(screen.queryByRole('combobox', { name: 'Tax/reporting period' })?.closest('details')?.open ?? false).toBe(false);

  await user.click(screen.getByRole('button', { name: 'Create payment' }));
  expect(screen.getByText('Choose what this payment is for.')).toBeTruthy();
  expect(screen.getByText('Enter who the payment is to.')).toBeTruthy();
  expect(screen.getByText('Enter the amount.')).toBeTruthy();
  expect(document.activeElement).toBe(what());
  expect(sent).toHaveLength(0);

  await user.selectOptions(what(), 'vendor');
  await user.type(screen.getByRole('textbox', { name: 'Payable to' }), 'Harbor Supply Demo');
  await user.type(screen.getByRole('textbox', { name: 'Amount' }), '100');
  expect(screen.queryByText('Enter the amount.')).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Create payment' }));
  await waitFor(() => expect(sent).toHaveLength(1));
  expect(sent[0]).toMatchObject({ check_type: 'vendor', payable_to: 'Harbor Supply Demo', amount: 100, payment_period_type: 'none' });
});

it('folds the optional fields, and offers the tax period once the payment is for a tax', async () => {
  const user = userEvent.setup();
  renderPage();
  await user.click(await screen.findByRole('button', { name: 'New payment' }));
  const more = screen.getByText(/^More details/).closest('details')!;
  expect(more.open).toBe(false);
  for (const label of ['Due date', 'Confirmation number', 'Reference number', 'Description']) {
    expect(more.contains(screen.getByLabelText(label))).toBe(true);
  }
  for (const required of [what(), screen.getByLabelText('Payable to'), screen.getByLabelText('Amount')]) {
    expect(more.contains(required)).toBe(false);
    expect(required.getAttribute('aria-required')).toBe('true');
  }
  expect(more.contains(screen.getByLabelText('Tax/reporting period'))).toBe(true);
  await user.selectOptions(what(), 'grt');
  expect(more.contains(screen.getByLabelText('Tax/reporting period'))).toBe(false);
  expect((screen.getByLabelText('Tax/reporting period') as HTMLSelectElement).value).toBe('month');
});

it('has one Cancel while the form is open, beside Create payment', async () => {
  const user = userEvent.setup();
  renderPage();
  await user.click(await screen.findByRole('button', { name: 'New payment' }));
  expect(screen.queryByRole('button', { name: 'New payment' })).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Cancel' }));
  expect(screen.queryByRole('button', { name: 'Create payment' })).toBeNull();
  expect(screen.getByRole('button', { name: 'New payment' })).toBeTruthy();
});

it('keeps the choice a tax owed already made, and starts a paid Treasury payment on EFTPS', async () => {
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=taxes-owed');
  await user.click(await screen.findByRole('button', { name: 'Prepare' }));
  await screen.findByRole('button', { name: 'Prepare payment' });
  expect(what().value).toBe('tax_deposit');
  expect(what().selectedOptions[0].textContent).toBe('Income tax payment');
  expect(screen.getByText('Pays the taxes owed for 1 payday')).toBeTruthy();

  await user.click(screen.getByRole('tab', { name: 'Taxes owed' }));
  await user.click(screen.getByRole('button', { name: 'Already paid' }));
  await screen.findByRole('button', { name: 'Prepare payment' });
  expect(what().selectedOptions[0].textContent).toBe('Federal payroll tax payment');
  expect((screen.getByLabelText('Payment method') as HTMLSelectElement).value).toBe('eftps');
  expect(screen.getByText('On the saved payment, choose Mark Paid and enter the confirmation number.')).toBeTruthy();
});

const openPaid = async (user: ReturnType<typeof userEvent.setup>, name: string) => {
  renderPage('/checks-payments?tab=taxes-owed');
  await user.click(await screen.findByRole('button', { name }));
  await screen.findByText('Pays the taxes owed for 1 payday');
};
const steps = () => screen.getByText('Pays the taxes owed for 1 payday').parentElement!.textContent!;
const method = () => screen.getByLabelText('Payment method') as HTMLSelectElement;

it('takes a Guam DRT check already handed over to Catch up past payments, saved with its payday and amount', async () => {
  companyState.admin = true;
  const user = userEvent.setup();
  await openPaid(user, 'Already paid DRT');
  expect(method().value).toBe('check');
  expect(steps()).toContain('Catch up past payments opens with this check ready to pick.');
  expect(steps()).not.toMatch(/Mark Paid|confirmation number/);
  expect(screen.queryByLabelText('Confirmation number')).toBeNull();
  expect(screen.queryByText(/Before printing on live check stock/)).toBeNull();
  await user.type(screen.getByRole('textbox', { name: 'Check number' }), '4410');
  await user.click(screen.getByRole('button', { name: 'Save and continue' }));
  await waitFor(() => expect(screen.getByLabelText('Address').textContent).toBe('/checks-payments/catch-up?payment=77&company=7'));
  expect(sent).toEqual([expect.objectContaining({ check_number: '4410', amount: 500, pay_period_id: 4, liability_entry_ids: [91], payment_method: 'check', confirmation_number: null })]);
});

it('refuses a paid date before the payroll ended, which could not be caught up', async () => {
  companyState.admin = true;
  const user = userEvent.setup();
  await openPaid(user, 'Already paid DRT');
  fireEvent.change(screen.getByLabelText('Payment date'), { target: { value: '2026-11-29' } });
  await user.click(screen.getByRole('button', { name: 'Save and continue' }));
  expect(await screen.findByText('The payment date can’t be before the payroll ended, Nov 30, 2026.')).toBeTruthy();
  expect(sent).toHaveLength(0);
});

it('says a typed confirmation number won’t stay on a check, and can keep it as the reference', async () => {
  companyState.admin = true;
  const user = userEvent.setup();
  await openPaid(user, 'Already paid DRT');
  await user.selectOptions(method(), 'ach');
  await user.type(screen.getByLabelText('Confirmation number'), 'DRT-500-991');
  await user.selectOptions(method(), 'check');
  expect(screen.getByText(/“DRT-500-991” won’t be kept/)).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Keep it as the reference number' }));
  expect(screen.queryByText(/won’t be kept/)).toBeNull();
  await user.click(screen.getByRole('button', { name: 'Save and continue' }));
  await waitFor(() => expect(sent).toEqual([expect.objectContaining({ reference_number: 'DRT-500-991', confirmation_number: null })]));
});

it.each(['Already paid DRT', 'Already paid'])('refuses a paid date still to come (%s)', async (name) => {
  companyState.admin = true;
  const user = userEvent.setup();
  await openPaid(user, name);
  fireEvent.change(screen.getByLabelText('Payment date'), { target: { value: '2199-01-01' } });
  await user.click(screen.getByRole('button', { name: /^(Save and continue|Prepare payment)$/ }));
  expect(await screen.findByText('The payment date can’t be in the future. Enter the day it was paid.')).toBeTruthy();
  expect(sent).toHaveLength(0);
});

it('sends staff who can’t catch up checks to a firm admin, and stays on the saved payment', async () => {
  const user = userEvent.setup();
  await openPaid(user, 'Already paid DRT');
  expect(steps()).toContain('Ask a firm admin to mark it paid in Catch up past payments.');
  await user.click(screen.getByRole('button', { name: 'Prepare payment' }));
  await waitFor(() => expect(screen.getByLabelText('Address').textContent).toContain('payment=77'));
  expect(screen.getByLabelText('Address').textContent).not.toContain('catch-up');
});

it.each([['a check catch-up can’t record', 'Already paid plan', false], ['a client catch-up doesn’t cover', 'Already paid DRT', true]])('gives the steps that work for %s', async (_case, name, demo) => {
  Object.assign(companyState, { admin: true, demo });
  const user = userEvent.setup();
  await openPaid(user, name);
  expect(steps()).toContain('open Print checks and get this check ready');
  expect(steps()).toContain('choose Mark Paid');
  expect(steps()).not.toMatch(/Catch up|confirmation number/);
});

it('mentions a confirmation number only for a method that needs one', async () => {
  const user = userEvent.setup();
  await openPaid(user, 'Already paid DRT');
  for (const electronic of ['ach', 'eftps', 'wire', 'card']) {
    await user.selectOptions(method(), electronic);
    expect(steps()).toContain('enter the confirmation number');
  }
  for (const plain of ['cash', 'other']) {
    await user.selectOptions(method(), plain);
    expect(steps()).toContain('choose Mark Paid.');
    expect(steps()).not.toContain('confirmation number');
  }
});

it('gives each payment one main action, and the rest under More', async () => {
  rows = [
    payment(1, 'Draft Demo', { check_number: null } as unknown as Partial<NonEmployeeCheck>),
    payment(2, 'Numbered Demo'),
    payment(3, 'Printed Demo', { printed_at: '2026-12-10T00:00:00Z', check_status: 'printed', list_status: 'printed' }),
    payment(4, 'Electronic Demo', { payment_method: 'ach', check_number: null } as unknown as Partial<NonEmployeeCheck>),
    payment(5, 'Paid Demo', { printed_at: '2026-12-10T00:00:00Z', paid_at: '2026-12-11T00:00:00Z', check_status: 'paid', list_status: 'paid' }),
  ];
  renderPage();
  await screen.findByText('Draft Demo');
  const main: Record<string, string> = {};
  for (const row of rows) {
    const element = await rowOf(row.payable_to);
    main[row.payable_to] = rowActionNames(element)[0];
    // The main action, More and Details; nothing else competes with them.
    expect(element.querySelectorAll('button').length).toBe(3);
  }
  expect(main).toEqual({ 'Draft Demo': 'Add check number', 'Numbered Demo': 'Preview', 'Printed Demo': 'Mark Paid', 'Electronic Demo': 'Mark Paid', 'Paid Demo': 'Preview' });
});

it('offers only what can change on a paid payment', async () => {
  rows = [payment(5, 'Paid Demo', { printed_at: '2026-12-10T00:00:00Z', paid_at: '2026-12-11T00:00:00Z', check_status: 'paid', list_status: 'paid' })];
  const user = userEvent.setup();
  renderPage();
  expect(rowActionNames(await rowOf('Paid Demo'))).toEqual(['Preview', 'Voucher', 'Edit memo and notes', 'Clone', expect.stringMatching(/^Lost check/), 'Void']);
  await user.click(await rowAction('Edit memo and notes'));
  expect(await screen.findByText(/^Paid\. Void it to change the amount\./)).toBeTruthy();
});

it('uses plain words for a payroll tax payment', async () => {
  const end = new Date(Date.now() - 5 * 86_400_000);
  rows = [payment(6, 'Treasurer of Guam', { check_type: 'tax_deposit', pay_period_id: 4, payment_period_type: 'pay_period',
    pay_period: { id: 4, start_date: '2026-12-01', end_date: end.toISOString().slice(0, 10), pay_date: '2026-12-31' } } as unknown as Partial<NonEmployeeCheck>)];
  renderPage();
  const row = await rowOf('Treasurer of Guam');
  const day = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', month: 'short', day: 'numeric' }).format(end);
  expect(row.textContent).toContain(`Pay period ending ${day}`);
  expect(row.textContent).toContain('Income tax payment');
  expect(document.body.textContent).not.toMatch(/\bPPE\b|FIT \/ Tax|supersed|reconcil/i);
});

it('offers a view-only person nothing that changes a payment', async () => {
  companyState.viewOnly = true;
  rows = [
    payment(1, 'Draft Demo', { check_number: null } as unknown as Partial<NonEmployeeCheck>),
    payment(3, 'Printed Demo', { printed_at: '2026-12-10T00:00:00Z', check_status: 'printed', list_status: 'printed' }),
  ];
  const user = userEvent.setup();
  renderPage();
  expect(rowActionNames(await rowOf('Printed Demo'))).toEqual(['Preview', 'Voucher']);
  expect(rowActionNames(await rowOf('Draft Demo'))[0]).toBe('Voucher');
  expect(screen.queryByRole('button', { name: 'New payment' })).toBeNull();
  await user.click(screen.getByRole('tab', { name: 'Taxes owed' }));
  expect(screen.getByText('Taxes owed, view only')).toBeTruthy();
});
