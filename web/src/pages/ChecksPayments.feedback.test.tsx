// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Link, MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { NonEmployeeCheck } from '@/types';
import { ChecksPayments } from './ChecksPayments';
import { rowAction, rowActionNames } from '@/test-support/rowActions';

const fetchMock = vi.fn<(url: string, options?: RequestInit) => Promise<Response>>();

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 7, activeOrganizationId: 1 }),
}));
vi.mock('@/contexts/AuthContext', () => ({
  useOptionalAuth: () => ({ hasCapability: () => false }),
}));
const registerVersions = vi.hoisted(() => [] as number[]);
vi.mock('@/components/checks/CheckRegister', () => ({
  CheckRegister: ({ refreshVersion }: { refreshVersion: number }) => { registerVersions.push(refreshVersion); return null; },
}));

const json = (data: unknown, status = 200): Response => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
// A fictional printed vendor check.
const printed: NonEmployeeCheck = {
  id: 31, pay_period_id: null, company_id: 7, check_number: '5012', payable_to: 'Reef Supply Co', amount: 125,
  check_type: 'vendor', payment_period_type: 'month', payment_method: 'check', line_items: [], print_count: 1,
  printed_at: '2026-12-01T00:00:00Z', voided: false, check_status: 'printed', created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', version: '2026-12-01T00:00:00.000000Z',
} as NonEmployeeCheck;
const linked = { ...printed, supersession: { payroll_item_id: 8, payroll_check_number: '5012', reason: 'Same paper check', linked_at: '2026-12-02T00:00:00Z' } };

beforeEach(() => {
  registerVersions.length = 0;
  fetchMock.mockReset();
  vi.stubGlobal('fetch', fetchMock);
});
afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

it('clears an earlier list load error when the list reloads after linking a payroll duplicate', async () => {
  let listCalls = 0;
  fetchMock.mockImplementation(async (url) => {
    if (url.includes('/payroll_matches')) return json({ payroll_matches: [{ payroll_item_id: 8, employee_name: 'Mia Santos', pay_period_id: 4, pay_date: '2026-12-01', check_number: '5012', net_pay: 125 }] });
    if (url.includes('/supersede_with_payroll_item')) return json({ non_employee_check: linked });
    if (url.includes('/admin/non_employee_checks')) {
      listCalls += 1;
      if (listCalls === 2) return json({ error: 'Checks did not load.' }, 500);
      return json({ non_employee_checks: [listCalls === 1 ? printed : linked] });
    }
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: { company_id: 7, obligations: [], payments: [], totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, overdue_count: 0 } } });
    return new Response(null, { status: 404 });
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  expect(await rowAction('Link payroll duplicate')).toBeTruthy();
  await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by status' }), 'all');
  expect(await screen.findByText('Checks did not load.')).toBeTruthy();
  await user.click(await rowAction('Link payroll duplicate'));

  const dialog = screen.getByRole('dialog');
  await user.type(within(dialog).getByLabelText('Why are these the same physical check?'), 'Verified the same paper check number and amount.');
  await user.click(within(dialog).getByRole('checkbox'));
  await user.click(within(dialog).getByRole('button', { name: 'Link duplicate' }));

  await waitFor(() => expect(screen.getByText(/Check linked to the payroll check it duplicated/)).toBeTruthy());
  expect(screen.queryByText('Checks did not load.')).toBeNull();
});

// A fictional unprinted GRT draft (no check number yet).
const draft: NonEmployeeCheck = {
  ...printed, id: 32, check_number: null, payable_to: 'Treasurer of Guam', check_type: 'grt', print_count: 0,
  printed_at: undefined, check_status: 'pending',
} as unknown as NonEmployeeCheck;

// linkable: every payment of the client, when the list shows only some of them.
function routeFetch(checks: NonEmployeeCheck[], extra?: (url: string, options?: RequestInit) => Response | null, linkable?: NonEmployeeCheck[]) {
  fetchMock.mockImplementation(async (url, options) => {
    const handled = extra?.(url, options);
    if (handled) return handled;
    if (url.includes('/admin/non_employee_checks/next_check_number')) return json({ suggested_check_number: '3147', next_check_number: 3146 });
    // One payment read on its own, as a payment link does.
    const one = url.match(/\/admin\/non_employee_checks\/(\d+)(\?|$)/);
    if (one) {
      const found = (linkable ?? checks).find((check) => check.id === Number(one[1]));
      return found ? json({ non_employee_check: found }) : json({ error: 'Not found' }, 404);
    }
    // The paged list, as the API answers when the page asks for a page.
    if (url.includes('/admin/non_employee_checks')) {
      const active = checks.filter((check) => !check.voided && !check.supersession);
      return json({ non_employee_checks: checks,
        summary: { count: checks.length, active_count: active.length, active_amount: active.reduce((sum, check) => sum + Number(check.amount), 0) },
        pagination: { page: 1, per_page: 25, total_count: checks.length, total_pages: 1, next_page: null } });
    }
    if (url.endsWith('/admin/payroll_liability_center')) return json({ payroll_liability_center: { company_id: 7, obligations: [], payments: [], totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, overdue_count: 0 } } });
    return new Response(null, { status: 404 });
  });
}

const rowOf = (id: number) => document.querySelector<HTMLElement>(`[data-payment-id="${id}"]`)!;

it('labels Delete and asks in place before deleting', async () => {
  let deleted = false;
  routeFetch([draft], (_url, options) => {
    if (options?.method === 'DELETE') { deleted = true; return json({ message: 'deleted' }); }
    return null;
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  const opener = await rowAction('Delete the payment to Treasurer of Guam');
  expect(opener.textContent).toBe('Delete');
  await user.click(opener);
  const question = screen.getByRole('group', { name: 'Delete the payment to Treasurer of Guam?' });
  expect(document.activeElement).toBe(question);
  await user.click(within(question).getByRole('button', { name: 'Keep it' }));
  // Back on the row's More button, where Delete was chosen.
  expect(document.activeElement).toBe(screen.getByRole('button', { name: /^More actions for/ }));
  expect(deleted).toBe(false);

  await user.click(await rowAction(/^Delete the payment/));
  await user.click(within(screen.getByRole('group', { name: 'Delete the payment to Treasurer of Guam?' })).getByRole('button', { name: 'Delete payment' }));
  await waitFor(() => expect(deleted).toBe(true));
});

it('shows a numberless draft as a draft and keeps it from being previewed or printed', async () => {
  routeFetch([draft]);
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  expect(await screen.findByText('Draft · no check number yet')).toBeTruthy();
  // The next step is its number. Preview and Mark Printed stay listed, and say why they wait.
  expect(rowActionNames(rowOf(32))[0]).toBe('Add check number');
  expect((await rowAction(/^Preview/)).getAttribute('aria-disabled')).toBe('true');
  expect((await rowAction(/^Mark Printed/)).getAttribute('aria-disabled')).toBe('true');
  expect((await rowAction(/^Mark Printed/)).textContent).toContain('Add a check number before printing');
});

it('fills a new paper payment with the suggested next number', async () => {
  routeFetch([printed]);
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await screen.findByText('Reef Supply Co');
  await user.click(screen.getByRole('button', { name: 'New payment' }));
  await waitFor(() => expect((screen.getByRole('textbox', { name: 'Check number' }) as HTMLInputElement).value).toBe('3147'));
  expect(screen.getByText(/Suggested next check number/)).toBeTruthy();
  await user.clear(screen.getByRole('textbox', { name: 'Check number' }));
  expect(screen.getByRole('button', { name: 'Use #3147' })).toBeTruthy();
});

it('opens a linked payment in its place in the list, with its details open', async () => {
  routeFetch([printed, draft]);
  render(<MemoryRouter initialEntries={['/checks-payments?tab=payments&payment=32']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await waitFor(() => expect(rowOf(32)?.getAttribute('data-linked-payment')).toBe('true'));
  expect(screen.getByText('Reef Supply Co')).toBeTruthy();
  expect(within(rowOf(32)).getByRole('button', { name: /Hide details/ }).getAttribute('aria-expanded')).toBe('true');
  expect(within(rowOf(32)).getByText('Why it exists')).toBeTruthy();
  expect(screen.queryByRole('region', { name: 'Payment from a link' })).toBeNull();
});

it('keeps a number the person cleared while the suggestion was still loading', async () => {
  let answer!: (response: Response) => void;
  routeFetch([printed]);
  const routed = fetchMock.getMockImplementation()!;
  fetchMock.mockImplementation((url, options) => (url.includes('/next_check_number')
    ? new Promise<Response>((resolve) => { answer = resolve; })
    : routed(url, options)));
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await screen.findByText('Reef Supply Co');
  await user.click(screen.getByRole('button', { name: 'New payment' }));
  const field = screen.getByRole('textbox', { name: 'Check number' }) as HTMLInputElement;
  await user.type(field, '9');
  await user.clear(field);
  answer(json({ suggested_check_number: '3147', next_check_number: 3146 }));

  expect(await screen.findByRole('button', { name: 'Use #3147' })).toBeTruthy();
  expect(field.value).toBe('');
});

it('opens a linked payment above the list when the filters or pages leave it out, and closes it', async () => {
  // The list (one page, or filtered) has only the vendor check; the link names the GRT draft.
  routeFetch([printed], undefined, [printed, draft]);
  const user = userEvent.setup();
  render(<MemoryRouter initialEntries={['/checks-payments?tab=payments&payment=32']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  expect(within(pinned).getAllByText('Treasurer of Guam').length).toBeGreaterThan(0);
  expect(within(pinned).getByText(/isn’t on this page of the list/)).toBeTruthy();
  expect(within(pinned).getByText('Why it exists')).toBeTruthy();

  await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by type' }), 'vendor');
  await waitFor(() => expect(fetchMock.mock.calls.some(([url]) => url.includes('check_type=vendor'))).toBe(true));
  expect(await within(screen.getByRole('region', { name: 'Payment from a link' })).findByText(/isn’t on this page of the list/)).toBeTruthy();

  await user.click(within(screen.getByRole('region', { name: 'Payment from a link' })).getByRole('button', { name: 'Close' }));
  await waitFor(() => expect(screen.queryByRole('region', { name: 'Payment from a link' })).toBeNull());
  expect(screen.getByText('Reef Supply Co')).toBeTruthy();
});

it('says so when a linked payment is not this client\u2019s', async () => {
  routeFetch([printed]);
  render(<MemoryRouter initialEntries={['/checks-payments?tab=payments&payment=999']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
  expect(await screen.findByText('The linked payment isn\u2019t in this client\u2019s payments.')).toBeTruthy();
});

it('never labels a paid check without a number as a draft', async () => {
  const paid = { ...draft, id: 33, paid_at: '2026-12-02T00:00:00Z', check_status: 'paid' } as NonEmployeeCheck;
  routeFetch([paid]);
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  expect(await screen.findByText('No check number')).toBeTruthy();
  expect(screen.queryByText('Draft · no check number yet')).toBeNull();
  expect(screen.queryByText('draft')).toBeNull();
  // There is no check to preview: the server refuses a numberless check's PDF.
  const preview = await rowAction(/^Preview/);
  expect(preview.getAttribute('aria-disabled')).toBe('true');
  expect(preview.textContent).toContain('Paid without a check number, so there is no check to preview');
});

it('previews a paid check without a number when it was recorded through the paper-check catch-up', async () => {
  const caughtUp = { ...draft, id: 34, paid_at: '2026-12-02T00:00:00Z', check_status: 'paid', caught_up: true } as NonEmployeeCheck;
  const pdfUrls: string[] = [];
  routeFetch([caughtUp], (url) => {
    if (!url.includes('/check_pdf')) return null;
    pdfUrls.push(url);
    return new Response(new Blob(['%PDF-1.4']), { status: 200, headers: { 'Content-Type': 'application/pdf' } });
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  expect(await screen.findByText('No check number')).toBeTruthy();
  const preview = await rowAction('Preview');
  expect(preview.getAttribute('aria-disabled')).toBeNull();
  await user.click(preview);
  // The server renders it with the HISTORICAL RECORD / NOT NEGOTIABLE watermark.
  await waitFor(() => expect(pdfUrls.some((url) => url.includes('/admin/non_employee_checks/34/check_pdf'))).toBe(true));
});

it('shows a payment that reserves taxes owed as reserving them, not as prepared for printing', async () => {
  const reserved = { ...draft, id: 35, check_type: 'tax_deposit', liability_payment: true } as NonEmployeeCheck;
  routeFetch([reserved]);
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  expect(await screen.findByText('Draft · no check number yet')).toBeTruthy();
  expect(within(rowOf(35)).getByText('Draft')).toBeTruthy();
  expect(within(rowOf(35)).getByText('Reserves taxes owed')).toBeTruthy();
  expect(within(rowOf(35)).queryByText('Prepared')).toBeNull();
});

it('reloads the check register after a check is marked printed', async () => {
  const unprinted = { ...printed, id: 34, printed_at: undefined, print_count: 0, check_status: 'unprinted' } as unknown as NonEmployeeCheck;
  routeFetch([unprinted], (url, options) => (url.endsWith('/34/mark_printed') && options?.method === 'POST'
    ? json({ non_employee_check: { ...printed, id: 34 } }) : null));
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await user.click(await rowAction('Mark Printed'));
  await screen.findByText('Check marked printed.');
  // The register (its own tab) opens with the new print.
  await user.click(screen.getByRole('tab', { name: 'Check register' }));
  await waitFor(() => expect(Math.max(...registerVersions)).toBeGreaterThan(0));
});

it('marks printed only the check as reviewed, and shows the current number when it changed', async () => {
  // A fictional prepared check, reviewed as #2900; someone else saved #2901 since.
  const reviewed = { ...printed, id: 35, check_number: '2900', printed_at: undefined, print_count: 0, check_status: 'unprinted',
    updated_at: '2026-12-10T01:02:03.456Z', version: '2026-12-10T01:02:03.456789Z' } as unknown as NonEmployeeCheck;
  const renumbered = { ...reviewed, check_number: '2901', updated_at: '2026-12-10T01:05:00.000Z', version: '2026-12-10T01:05:00.000001Z' } as NonEmployeeCheck;
  let listCalls = 0;
  const bodies: Array<Record<string, unknown>> = [];
  routeFetch([reviewed], (url, options) => {
    if (url.endsWith('/35/mark_printed') && options?.method === 'POST') {
      bodies.push(JSON.parse(String(options.body)));
      return json({ code: 'check_changed', error: 'Check #2900 (now #2901) changed after you reviewed it. Nothing was done.',
        changed: [{ id: 35, shown_number: '2900', current_number: '2901' }], non_employee_check: renumbered }, 409);
    }
    if (/\/admin\/non_employee_checks(\?|$)/.test(url)) { listCalls += 1; return json({ non_employee_checks: [listCalls === 1 ? reviewed : renumbered] }); }
    return null;
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  expect(await screen.findByText(/#2900/)).toBeTruthy();
  await user.click(await rowAction('Mark Printed'));

  await waitFor(() => expect(bodies).toHaveLength(1));
  // The saved version to the microsecond, not the millisecond updated_at.
  expect(bodies[0]).toEqual({ expected_check_number: '2900', expected_version: '2026-12-10T01:02:03.456789Z' });
  expect(await screen.findByText(/Check #2900 \(now #2901\) changed after you reviewed it, so nothing was marked printed/)).toBeTruthy();
  await waitFor(() => expect(listCalls).toBe(2));
  // The reloaded list shows #2901 too, beside the message naming it.
  await waitFor(() => expect(screen.getAllByText(/#2901/).length).toBeGreaterThan(1));
  expect(screen.getByText(/The list now shows what is saved; check it again/)).toBeTruthy();
});

it('previews only the check as listed, and reloads and names it when it was renumbered since', async () => {
  // A fictional check listed as #2900; someone renumbered it #2901 before Preview.
  const listed = { ...printed, id: 36, check_number: '2900', printed_at: undefined, print_count: 0, check_status: 'unprinted',
    version: '2026-12-10T01:02:03.456789Z' } as unknown as NonEmployeeCheck;
  const renumbered = { ...listed, check_number: '2901', version: '2026-12-10T01:05:00.000001Z' } as NonEmployeeCheck;
  let listCalls = 0;
  const pdfUrls: string[] = [];
  routeFetch([listed], (url) => {
    if (url.includes('/36/check_pdf')) {
      pdfUrls.push(url);
      return json({ code: 'check_changed', error: 'This check changed.', changed: [{ id: 36, shown_number: '2900', current_number: '2901' }] }, 409);
    }
    if (/\/admin\/non_employee_checks(\?|$)/.test(url)) { listCalls += 1; return json({ non_employee_checks: [listCalls === 1 ? listed : renumbered] }); }
    return null;
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await user.click(await rowAction('Preview'));

  await waitFor(() => expect(pdfUrls).toHaveLength(1));
  const sent = new URL(pdfUrls[0], 'http://localhost').searchParams;
  expect(sent.get('expected_check_number')).toBe('2900');
  expect(sent.get('expected_version')).toBe('2026-12-10T01:02:03.456789Z');
  expect(await screen.findByText(/Check #2900 \(now #2901\) changed after you reviewed it, so nothing was printed/)).toBeTruthy();
  await waitFor(() => expect(listCalls).toBe(2));
});

it('shows the payment as it is now when deleting it is refused', async () => {
  let listCalls = 0;
  const voided = { ...draft, voided: true, check_number: '3109', check_status: 'voided' } as NonEmployeeCheck;
  routeFetch([draft], (url, options) => {
    if (options?.method === 'DELETE') return json({ error: 'A voided check stays in payment history so its check number can\u2019t be used again.' }, 422);
    if (/\/admin\/non_employee_checks(\?|$)/.test(url)) { listCalls += 1; return json({ non_employee_checks: [listCalls === 1 ? draft : voided] }); }
    return null;
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await user.click(await rowAction(/^Delete the payment/));
  await user.click(within(screen.getByRole('group', { name: 'Delete the payment to Treasurer of Guam?' })).getByRole('button', { name: 'Delete payment' }));

  expect(await screen.findByText(/stays in payment history/)).toBeTruthy();
  await waitFor(() => expect(listCalls).toBe(2));
  expect(rowActionNames(rowOf(32))).not.toContain('Delete');
});

it('confirms paid only the check as the dialog showed it, and closes and names it when it was renumbered since', async () => {
  // A fictional printed check shown as #2900 in Confirm Paid; someone renumbered it #2901 since.
  const shown = { ...printed, id: 37, check_number: '2900', version: '2026-12-10T01:02:03.456789Z~a1' } as NonEmployeeCheck;
  const renumbered = { ...shown, check_number: '2901', version: '2026-12-10T01:05:00.000001Z~a1' } as NonEmployeeCheck;
  let listCalls = 0;
  const bodies: Array<Record<string, unknown>> = [];
  routeFetch([shown], (url, options) => {
    if (url.endsWith('/37/mark_paid') && options?.method === 'POST') {
      bodies.push(JSON.parse(String(options.body)));
      return json({ code: 'check_changed', error: 'Check #2900 (now #2901) changed.', changed: [{ id: 37, shown_number: '2900', current_number: '2901' }],
        non_employee_check: renumbered }, 409);
    }
    if (/\/admin\/non_employee_checks(\?|$)/.test(url)) { listCalls += 1; return json({ non_employee_checks: [listCalls === 1 ? shown : renumbered] }); }
    return null;
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await user.click(await rowAction('Mark Paid'));
  const dialog = await screen.findByRole('dialog');
  // The dialog names the check number being confirmed.
  expect(within(dialog).getByText(/check #2900/)).toBeTruthy();
  await user.click(within(dialog).getByRole('button', { name: 'Confirm Paid' }));

  await waitFor(() => expect(bodies).toHaveLength(1));
  expect(bodies[0]).toEqual(expect.objectContaining({ expected_check_number: '2900', expected_version: '2026-12-10T01:02:03.456789Z~a1' }));
  expect(await screen.findByText(/Check #2900 \(now #2901\) changed after you reviewed it, so nothing was marked paid/)).toBeTruthy();
  await waitFor(() => expect(listCalls).toBe(2));
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
});

it('asks for the voucher of the payment as listed, and reloads and names it when it changed since', async () => {
  const listed = { ...printed, id: 38, check_number: '2900', version: '2026-12-10T01:02:03.456789Z~b2' } as NonEmployeeCheck;
  const renumbered = { ...listed, check_number: '2901', version: '2026-12-10T01:05:00.000001Z~b2' } as NonEmployeeCheck;
  let listCalls = 0;
  const voucherUrls: string[] = [];
  routeFetch([listed], (url) => {
    if (url.includes('/38/voucher_pdf')) {
      voucherUrls.push(url);
      return json({ code: 'check_changed', error: 'This check changed.', changed: [{ id: 38, shown_number: '2900', current_number: '2901' }] }, 409);
    }
    if (/\/admin\/non_employee_checks(\?|$)/.test(url)) { listCalls += 1; return json({ non_employee_checks: [listCalls === 1 ? listed : renumbered] }); }
    return null;
  });
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await user.click(await rowAction('Voucher'));

  await waitFor(() => expect(voucherUrls).toHaveLength(1));
  const sent = new URL(voucherUrls[0], 'http://localhost').searchParams;
  expect(sent.get('expected_check_number')).toBe('2900');
  expect(sent.get('expected_version')).toBe('2026-12-10T01:02:03.456789Z~b2');
  expect(await screen.findByText(/Check #2900 \(now #2901\) changed after you reviewed it/)).toBeTruthy();
  await waitFor(() => expect(listCalls).toBe(2));
});

it('shows who confirmed a caught-up payment from the catch-up, and who recorded it, as on the catch-up history', async () => {
  const caughtUp = { ...printed, id: 35, paid_at: '2026-12-02T00:00:00Z', check_status: 'paid', caught_up: true,
    paid_by_name: 'Demo Admin', catch_up: { id: 9, confirmed_by: 'client' } } as NonEmployeeCheck;
  const markedPaid = { ...printed, id: 36, payable_to: 'Harbor Tools', paid_at: '2026-12-02T00:00:00Z', check_status: 'paid', paid_by_name: 'Demo Admin' } as NonEmployeeCheck;
  routeFetch([caughtUp, markedPaid]);
  const user = userEvent.setup();
  render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

  await screen.findByText('Harbor Tools');
  await user.click(within(rowOf(35)).getByRole('button', { name: /^Details/ }));
  await user.click(within(rowOf(36)).getByRole('button', { name: /^Details/ }));
  // The catch-up says who confirmed it; Recorded by is the staff member who recorded it.
  expect(within(rowOf(35)).getByText(/Confirmed by Client through Catch up past payments/)).toBeTruthy();
  expect(within(rowOf(35)).getByText(/^Demo Admin,/)).toBeTruthy();
  // An ordinary Mark Paid: recorded by the person who marked it; the payer isn't evidenced.
  expect(within(rowOf(36)).getByText(/^Demo Admin,/)).toBeTruthy();
  expect(within(rowOf(36)).queryByText(/Confirmed by/)).toBeNull();
  expect(within(rowOf(36)).getByText('Payer not recorded')).toBeTruthy();
});

it('scrolls to and highlights a linked payment once', async () => {
  const scrolled: Element[] = [];
  const original = Element.prototype.scrollIntoView;
  Element.prototype.scrollIntoView = function (this: Element) { scrolled.push(this); };
  try {
    routeFetch([printed, draft]);
    const user = userEvent.setup();
    render(<MemoryRouter initialEntries={['/checks-payments?tab=payments&payment=32']}><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);

    await waitFor(() => expect(scrolled.length).toBeGreaterThan(0));
    const row = document.querySelector('[data-linked-payment]');
    expect(scrolled.every(element => element === row)).toBe(true);
    expect(row?.textContent).toContain('Treasurer of Guam');
    expect(row?.className).toContain('ring-primary-400');

    // Reloading the list after an action doesn't pull the page back.
    const count = scrolled.length;
    const lists = () => fetchMock.mock.calls.filter(([url]) => /\/admin\/non_employee_checks(\?|$)/.test(url)).length;
    const listed = lists();
    await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by status' }), 'all');
    await waitFor(() => expect(lists()).toBeGreaterThan(listed));
    await waitFor(() => expect(screen.queryByText('Loading checks...')).toBeNull());
    expect(document.querySelector('[data-linked-payment]')).toBeTruthy();
    expect(scrolled.length).toBe(count);
  } finally {
    Element.prototype.scrollIntoView = original;
  }
});

it('does not scroll when the page opens without a payment link', async () => {
  const scrolled = vi.fn();
  const original = Element.prototype.scrollIntoView;
  Element.prototype.scrollIntoView = scrolled;
  try {
    routeFetch([printed]);
    render(<MemoryRouter><FeedbackProvider><ChecksPayments /></FeedbackProvider></MemoryRouter>);
    await screen.findByText('Reef Supply Co');
    expect(scrolled).not.toHaveBeenCalled();
  } finally {
    Element.prototype.scrollIntoView = original;
  }
});

it('lands on a new payment link from its own lookup, without reloading the list', async () => {
  const landedWithRow: (string | null | undefined)[] = [];
  const original = Element.prototype.scrollIntoView;
  Element.prototype.scrollIntoView = function () { landedWithRow.push(document.querySelector('[data-linked-payment]')?.textContent); };
  let answer!: (response: Response) => void;
  let lists = 0;
  const offPage = { ...printed, id: 40, payable_to: 'Coral Office Supply Demo' } as NonEmployeeCheck;
  routeFetch([printed, draft], undefined, [printed, draft, offPage]);
  // Lists answer at once; the lookup of payment 40 waits until the test answers it.
  const routed = fetchMock.getMockImplementation()!;
  fetchMock.mockImplementation((url, options) => {
    if (/\/admin\/non_employee_checks(\?|$)/.test(url)) lists += 1;
    return /\/admin\/non_employee_checks\/40$/.test(url)
      ? new Promise<Response>((resolve) => { answer = resolve; })
      : routed(url, options);
  });
  try {
    const user = userEvent.setup();
    render(<MemoryRouter initialEntries={['/checks-payments?payment=31']}><FeedbackProvider>
      <Link to="/checks-payments?payment=32">Open the GRT draft</Link>
      <Link to="/checks-payments?payment=40">Open an older payment</Link><ChecksPayments />
    </FeedbackProvider></MemoryRouter>);
    // An older link without tab= opens Payments too.
    await waitFor(() => expect(landedWithRow).toHaveLength(1));
    expect(landedWithRow[0]).toContain('Reef Supply Co');
    const listsBefore = lists;

    // A payment on this page: lands at once, the list isn't fetched again.
    await user.click(screen.getByRole('link', { name: 'Open the GRT draft' }));
    await waitFor(() => expect(landedWithRow).toHaveLength(2));
    expect(landedWithRow[1]).toContain('Treasurer of Guam');

    // A payment off this page: waits for its own lookup before landing.
    await user.click(screen.getByRole('link', { name: 'Open an older payment' }));
    await waitFor(() => expect(answer).toBeTypeOf('function'));
    expect(landedWithRow).toHaveLength(2);
    answer(json({ non_employee_check: offPage }));
    await waitFor(() => expect(landedWithRow).toHaveLength(3));
    expect(landedWithRow[2]).toContain('Coral Office Supply Demo');
    expect(lists).toBe(listsBefore);
  } finally {
    Element.prototype.scrollIntoView = original;
  }
});
