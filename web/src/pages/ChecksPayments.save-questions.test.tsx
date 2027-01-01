// @vitest-environment jsdom

import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { PayrollLiabilityCenterObligation } from '@/types';
import { ChecksPayments } from './ChecksPayments';

// What the server answers a payment save with, and the order it saw them in.
const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1 }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ hasCapability: () => false }) }));
vi.mock('@/components/checks/CheckRegister', () => ({ CheckRegister: () => null }));
// A fictional unreserved FIT obligation for one pay run.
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
const created = { id: 77, check_number: null, payable_to: 'Island Supply', amount: 50, check_type: 'vendor', payment_method: 'check', line_items: [], voided: false };
const duplicate = {
  code: 'possible_duplicate_payment', error: 'A Vendor check for $25.00 to Island Supply already exists (#3101).',
  existing: { id: 12, check_number: '3101', description: 'the vendor check to Island Supply (#3101)', amount: '25.0', link: { path: '/checks-payments?payment=12', label: 'Open it' } },
  duplicate_token: 'question-1',
};

let createAnswers: Array<() => Promise<Response>> = [];
let createBodies: Array<Record<string, unknown>> = [];
beforeEach(() => {
  // Prepare scrolls the form into view; jsdom has no scrolling.
  Element.prototype.scrollTo = vi.fn() as unknown as typeof Element.prototype.scrollTo;
  window.scrollTo = vi.fn() as unknown as typeof window.scrollTo;
  createAnswers = [];
  createBodies = [];
  fetchMock.mockReset();
  fetchMock.mockImplementation(async (url, options) => {
    if (url.includes('/admin/non_employee_checks/next_check_number')) return json({ suggested_check_number: '3147', next_check_number: 3146 });
    if (url.endsWith('/admin/non_employee_checks') && options?.method === 'POST') {
      createBodies.push(JSON.parse(String(options.body)));
      const answer = createAnswers.shift();
      return answer ? answer() : json({ non_employee_check: created }, 201);
    }
    if (url.includes('/admin/non_employee_checks')) return json({ non_employee_checks: [] });
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: emptyCenter });
    return new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

function renderPage(path = '/checks-payments') {
  render(<MemoryRouter initialEntries={[path]}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
}

async function openVendorForm(user: ReturnType<typeof userEvent.setup>, amount: string) {
  await user.click(await screen.findByRole('button', { name: 'New payment' }));
  await waitFor(() => expect((screen.getByRole('textbox', { name: 'Check number' }) as HTMLInputElement).value).toBe('3147'));
  await user.clear(screen.getByRole('textbox', { name: 'Check number' }));
  await user.selectOptions(screen.getByRole('combobox', { name: 'What is this payment for?' }), 'vendor');
  await user.type(screen.getByRole('textbox', { name: 'Payable to' }), 'Island Supply');
  await user.type(screen.getByRole('textbox', { name: 'Amount' }), amount);
}

it('leaves the check number blank on liability Prepare, offering the suggestion without filling it in', async () => {
  const user = userEvent.setup();
  // Prepare on Taxes owed opens the payment form on Payments.
  renderPage('/checks-payments?tab=taxes-owed');

  await user.click(await screen.findByRole('button', { name: 'Prepare the FIT obligation' }));

  expect(await screen.findByRole('button', { name: 'Use #3147' })).toBeTruthy();
  expect((screen.getByRole('textbox', { name: 'Check number' }) as HTMLInputElement).value).toBe('');
  await user.click(screen.getByRole('button', { name: 'Prepare payment' }));
  await waitFor(() => expect(createBodies).toHaveLength(1));
  const sent = createBodies[0];
  expect((sent.non_employee_check as Record<string, unknown>).check_number).toBeUndefined();
  expect(sent.suggested_check_number).toBeUndefined();
});

it('drops a duplicate question about values changed while the save was pending, so it never authorizes the new amount', async () => {
  let answer!: (response: Response) => void;
  createAnswers.push(() => new Promise<Response>((resolve) => { answer = resolve; }));
  const user = userEvent.setup();
  renderPage();
  await openVendorForm(user, '25');

  await user.click(screen.getByRole('button', { name: 'Create payment' }));
  await waitFor(() => expect(createBodies).toHaveLength(1));
  expect((createBodies[0].non_employee_check as Record<string, unknown>).amount).toBe(25);
  const amount = screen.getByRole('textbox', { name: 'Amount' });
  await user.clear(amount);
  await user.type(amount, '50');
  answer(json(duplicate, 409));

  expect(await screen.findByText(/The form changed while saving/)).toBeTruthy();
  expect(screen.queryByText(duplicate.error)).toBeNull();
  expect(screen.queryByRole('button', { name: 'Create anyway' })).toBeNull();

  // Saving again asks the server fresh, for the 50, with no answer to the old question.
  createAnswers.push(async () => json(duplicate, 409));
  await user.click(screen.getByRole('button', { name: 'Create payment' }));
  await waitFor(() => expect(createBodies).toHaveLength(2));
  expect((createBodies[1].non_employee_check as Record<string, unknown>).amount).toBe(50);
  expect(createBodies[1].duplicate_override_reason).toBeUndefined();
  expect(await screen.findByText(duplicate.error)).toBeTruthy();
});

it('asks again, with every match and an empty reason, when another matching payment arrived after the warning', async () => {
  const newer = { id: 13, check_number: '3102', description: 'the vendor check to Island Supply (#3102)', amount: '25.0', link: { path: '/checks-payments?payment=13', label: 'Open it' } };
  createAnswers.push(async () => json(duplicate, 409));
  createAnswers.push(async () => json({
    ...duplicate, asked_again: true, duplicate_token: 'question-2', existing: newer, matches: [newer, duplicate.existing],
    error: 'The possible duplicates changed since you answered. Nothing was saved. A Vendor check for $25.00 already exists (#3102). 1 more like it exists.',
  }, 409));
  const user = userEvent.setup();
  renderPage();
  await openVendorForm(user, '25');

  await user.click(screen.getByRole('button', { name: 'Create payment' }));
  await user.type(await screen.findByLabelText('Why create another one?'), 'Amended return');
  await user.click(screen.getByRole('button', { name: 'Create anyway' }));

  await waitFor(() => expect(createBodies).toHaveLength(2));
  expect(createBodies[1]).toMatchObject({ duplicate_override_reason: 'Amended return', duplicate_override_token: 'question-1' });
  expect(await screen.findByText(/The possible duplicates changed since you answered/)).toBeTruthy();
  expect((screen.getByLabelText('Why create another one?') as HTMLTextAreaElement).value).toBe('');
  expect(screen.getByRole('link', { name: /Open the vendor check to Island Supply \(#3101\)/ }).getAttribute('href')).toBe('/checks-payments?payment=12');
  expect((screen.getByRole('button', { name: 'Create anyway' }) as HTMLButtonElement).disabled).toBe(true);

  await user.type(screen.getByLabelText('Why create another one?'), 'Amended return, both reviewed');
  await user.click(screen.getByRole('button', { name: 'Create anyway' }));
  await waitFor(() => expect(createBodies).toHaveLength(3));
  expect(createBodies[2]).toMatchObject({ duplicate_override_reason: 'Amended return, both reviewed', duplicate_override_token: 'question-2' });
});

it('clears the counter question and its confirmation when the next check number moved after confirming', async () => {
  createAnswers.push(async () => json({
    code: 'next_check_number_advance_confirmation_required', error: 'Confirm moving the next check number.',
    current_next_check_number: 3146, proposed_next_check_number: 3201,
  }, 409));
  createAnswers.push(async () => json({
    code: 'next_check_number_changed', current_next_check_number: 3150, proposed_next_check_number: null,
    error: "This client's next check number changed to 3150 before you confirmed. Your check numbers were not saved—review the updated list and save again.",
  }, 409));
  const user = userEvent.setup();
  renderPage();
  await openVendorForm(user, '25');
  await user.type(screen.getByRole('textbox', { name: 'Check number' }), '3200');

  await user.click(screen.getByRole('button', { name: 'Create payment' }));
  await user.click(await screen.findByRole('button', { name: 'Confirm and save check numbers' }));
  await waitFor(() => expect(createBodies).toHaveLength(2));
  expect(createBodies[1]).toMatchObject({ confirm_next_check_number_advance: true, expected_next_check_number: 3146, confirmed_next_check_number: 3201 });

  expect(await screen.findByText(/next check number changed to 3150/)).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();

  await user.click(screen.getByRole('button', { name: 'Create payment' }));
  await waitFor(() => expect(createBodies).toHaveLength(3));
  expect(createBodies[2].confirm_next_check_number_advance).toBeUndefined();
  expect(createBodies[2].expected_next_check_number).toBeUndefined();
});

it('warns with Refresh the list when the reload after a create fails, like every other saved change', async () => {
  let saved = false;
  const listing = fetchMock.getMockImplementation()!;
  fetchMock.mockImplementation(async (url, options) => {
    if (url.endsWith('/admin/non_employee_checks') && options?.method === 'POST') saved = true;
    else if (saved && /\/admin\/non_employee_checks(\?|$)/.test(url) && (options?.method ?? 'GET') === 'GET') return json({ error: 'Service unavailable' }, 503);
    return listing(url, options);
  });
  const user = userEvent.setup();
  renderPage();
  await openVendorForm(user, '50');
  await user.click(screen.getByRole('button', { name: 'Create payment' }));
  expect(await screen.findByText(/The change was saved, but the list and totals didn’t refresh/)).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Refresh the list' })).toBeTruthy();
});
