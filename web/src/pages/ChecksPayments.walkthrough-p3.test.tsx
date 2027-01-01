// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Suspense, use } from 'react';
import { Link, MemoryRouter, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { NonEmployeeCheck } from '@/types';
import { ChecksPayments } from './ChecksPayments';
import { rowAction, rowActionNames } from '@/test-support/rowActions';

// Walkthrough fixes on the Payments list: catch-up payments, landing on a new
// payment, and the payment a link opened. Fictional demo payments only.
// (Harness shared with ChecksPayments.list-requests.test.tsx.)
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
function deferred() {
  let resolve!: (response: Response) => void;
  const promise = new Promise<Response>((done) => { resolve = done; });
  return { promise, resolve };
}

function renderPage(path = '/checks-payments', extra: React.ReactNode = null, wrap: (page: React.ReactNode) => React.ReactNode = (page) => page) {
  return render(<MemoryRouter initialEntries={[path]}><FeedbackProvider>{wrap(<ChecksPayments />)}{extra}</FeedbackProvider></MemoryRouter>);
}

function Location() {
  const location = useLocation();
  return <p data-testid="location">{location.search}</p>;
}

it('offers Void but not Delete on a payment with catch-up history, even after the catch-up was reversed', async () => {
  handler = (url) => (isList(url) ? json(listBody([
    payment(1, 'Harbor Supply Demo'),
    payment(2, 'Reef Repairs Demo', { catch_up_history: true }),
  ])) : undefined);
  renderPage();
  const plain = (await screen.findByText('Harbor Supply Demo')).closest('[data-payment-id]') as HTMLElement;
  const reversed = screen.getByText('Reef Repairs Demo').closest('[data-payment-id]') as HTMLElement;
  expect(rowActionNames(plain)).toContain('Delete');
  expect(rowActionNames(reversed)).not.toContain('Delete');
  expect(rowActionNames(reversed)).toContain('Void');
});

it('does not offer Mark Printed on a payment caught up as issued outside the app', async () => {
  const caughtUp = payment(2, 'Reef Repairs Demo', {
    caught_up: true, issued_outside_app: true, paid_at: '2026-12-10T01:00:00Z', payment_date: '2026-12-10',
    check_status: 'paid', list_status: 'paid', catch_up: { id: 5, confirmed_by: 'client' }, catch_up_history: true,
  });
  handler = (url) => (isList(url) ? json(listBody([payment(1, 'Harbor Supply Demo'), caughtUp])) : undefined);
  renderPage();
  const plain = (await screen.findByText('Harbor Supply Demo')).closest('[data-payment-id]') as HTMLElement;
  const outside = screen.getByText('Reef Repairs Demo').closest('[data-payment-id]') as HTMLElement;
  expect(rowActionNames(plain)).toContain('Mark Printed');
  expect(rowActionNames(outside)).not.toContain('Mark Printed');
});

it('lands on a new payment after Create Payment, outlined, even when it is not on this page of the list', async () => {
  const created = payment(77, 'Lagoon Paper Demo', { check_type: 'grt', check_number: '4100' });
  handler = (url, options) => {
    if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return json({ non_employee_check: created }, 201);
    if (url.pathname.endsWith('/non_employee_checks/77')) return json({ non_employee_check: created });
    // The list's first page is full of older payments.
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments', <Location />);
  await screen.findByText('Harbor Supply Demo');
  await user.click(screen.getByRole('button', { name: 'New payment' }));
  await user.selectOptions(screen.getByRole('combobox', { name: 'What is this payment for?' }), 'grt');
  await user.type(screen.getByRole('textbox', { name: 'Payable to' }), 'Lagoon Paper Demo');
  await user.type(screen.getByRole('textbox', { name: 'Amount' }), '127');
  await user.click(screen.getByRole('button', { name: 'Create payment' }));

  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  expect(within(pinned).getByText(/Your new payment\. It isn’t on this page of the list\./)).toBeTruthy();
  expect(within(pinned).getAllByText('Lagoon Paper Demo').length).toBeGreaterThan(0);
  expect(pinned.querySelector('[data-linked-payment]')).not.toBeNull();
  expect(screen.getByTestId('location').textContent).toContain('payment=77');
  // Close takes the new payment's card away, as it does for a link.
  await user.click(within(pinned).getByRole('button', { name: 'Close' }));
  await waitFor(() => expect(screen.queryByRole('region', { name: 'Payment from a link' })).toBeNull());
});

it('puts a saved change on the linked payment’s card before its first read answers, and drops that older read', async () => {
  const firstRead = deferred();
  const laterRead = deferred();
  let reads = 0;
  let printed = false;
  const draft = payment(3, 'Harbor Supply Demo');
  const afterPrint = { ...draft, printed_at: '2026-12-18T01:00:00Z', check_status: 'printed', list_status: 'printed' } as NonEmployeeCheck;
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/3/mark_printed') && options?.method === 'POST') {
      printed = true;
      return json({ non_employee_check: afterPrint });
    }
    if (url.pathname.endsWith('/non_employee_checks/3')) {
      reads += 1;
      return reads === 1 ? firstRead.promise : laterRead.promise;
    }
    // After the print, the payment is no longer on this page of the list.
    if (isList(url)) return json(listBody(printed ? [] : [draft]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=3');
  await user.click(await rowAction('Mark Printed'));

  // Neither read has answered, and the card already shows the printed copy.
  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  expect(rowActionNames(pinned)).toContain('Mark Paid');
  expect(rowActionNames(pinned)).not.toContain('Mark Printed');
  await act(async () => { firstRead.resolve(json({ non_employee_check: draft })); });
  expect(rowActionNames(screen.getByRole('region', { name: 'Payment from a link' }))).not.toContain('Mark Printed');
  await act(async () => { laterRead.resolve(json({ non_employee_check: afterPrint })); });
  expect(rowActionNames(screen.getByRole('region', { name: 'Payment from a link' }))).not.toContain('Mark Printed');
});

it('reads the payment linked now, not the one linked when a refused change started', async () => {
  const refusal = deferred();
  const lookups: number[] = [];
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/1/mark_printed') && options?.method === 'POST') return refusal.promise;
    const linked = url.pathname.match(/\/non_employee_checks\/(\d+)$/);
    if (linked && options?.method !== 'POST') {
      const id = Number(linked[1]);
      lookups.push(id);
      return json({ non_employee_check: id === 9 ? payment(9, 'Coral Office Supply Demo') : payment(10, 'Reef Repairs Demo') });
    }
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=9', <Link to="/checks-payments?tab=payments&payment=10">Open the other payment</Link>);
  await screen.findByRole('region', { name: 'Payment from a link' });
  const listed = screen.getByText('Harbor Supply Demo').closest('[data-payment-id]') as HTMLElement;
  await user.click(await rowAction('Mark Printed', listed));

  // The link changes while Mark Printed is on its way.
  await user.click(screen.getByRole('link', { name: 'Open the other payment' }));
  await waitFor(() => expect(within(screen.getByRole('region', { name: 'Payment from a link' })).getAllByText('Reef Repairs Demo').length).toBeGreaterThan(0));
  const before = lookups.length;

  await act(async () => {
    refusal.resolve(json({ code: 'check_changed', error: 'Check #4001 (now #4011) changed.', changed: [{ id: 1, shown_number: '4001', current_number: '4011' }] }, 409));
  });
  await waitFor(() => expect(lookups.length).toBeGreaterThan(before));
  expect(lookups.slice(before)).not.toContain(9);
  const pinned = screen.getByRole('region', { name: 'Payment from a link' });
  expect(within(pinned).getAllByText('Reef Repairs Demo').length).toBeGreaterThan(0);
  expect(screen.queryAllByText('Coral Office Supply Demo')).toHaveLength(0);
});

async function createPayment(user: ReturnType<typeof userEvent.setup>, payee: string) {
  await user.click(screen.getByRole('button', { name: 'New payment' }));
  await user.selectOptions(screen.getByRole('combobox', { name: 'What is this payment for?' }), 'grt');
  await user.type(screen.getByRole('textbox', { name: 'Payable to' }), payee);
  await user.type(screen.getByRole('textbox', { name: 'Amount' }), '127');
  await user.click(screen.getByRole('button', { name: 'Create payment' }));
}

it('waits for the list before saying a new payment isn’t on this page, so one on page 1 never flashes that banner', async () => {
  const created = payment(77, 'Lagoon Paper Demo');
  const reload = deferred();
  let posted = false;
  handler = (url, options) => {
    if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') {
      posted = true;
      return json({ non_employee_check: created }, 201);
    }
    // The reload after the create is slow, and has the new payment on page 1.
    if (isList(url)) return posted ? reload.promise : json(listBody([payment(1, 'Harbor Supply Demo')]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Harbor Supply Demo');
  await createPayment(user, 'Lagoon Paper Demo');
  await waitFor(() => expect(posted).toBe(true));
  expect(screen.queryByRole('region', { name: 'Payment from a link' })).toBeNull();
  expect(screen.queryByText(/Your new payment/)).toBeNull();

  await act(async () => { reload.resolve(json(listBody([created, payment(1, 'Harbor Supply Demo')]))); });
  const row = await waitFor(() => {
    const found = document.querySelector('[data-linked-payment]');
    expect(found).not.toBeNull();
    return found as HTMLElement;
  });
  expect(row.getAttribute('data-payment-id')).toBe('77');
  expect(screen.queryByRole('region', { name: 'Payment from a link' })).toBeNull();
});

it('reads neither the payment linked before nor the new one after Create Payment, and keeps the new one’s card', async () => {
  const created = payment(77, 'Lagoon Paper Demo');
  const reads: number[] = [];
  let posted = false;
  handler = (url, options) => {
    if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') {
      posted = true;
      return json({ non_employee_check: created }, 201);
    }
    const one = url.pathname.match(/\/non_employee_checks\/(\d+)$/);
    if (one) {
      reads.push(Number(one[1]));
      // A read of the new payment would fail: it must not wipe the card.
      return Number(one[1]) === 9 ? json({ non_employee_check: payment(9, 'Coral Office Supply Demo') }) : json({ error: 'Service unavailable' }, 503);
    }
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=9');
  await screen.findByRole('region', { name: 'Payment from a link' });
  const before = reads.length;
  await createPayment(user, 'Lagoon Paper Demo');
  await waitFor(() => expect(posted).toBe(true));
  const pinned = await screen.findByText(/Your new payment\. It isn’t on this page of the list\./);
  // Let any reads the create could start come and go.
  await act(async () => { await new Promise((done) => setTimeout(done, 50)); });
  expect(reads.slice(before)).toEqual([]);
  expect(pinned).toBeTruthy();
  expect(within(screen.getByRole('region', { name: 'Payment from a link' })).getAllByText('Lagoon Paper Demo').length).toBeGreaterThan(0);
  expect(screen.queryByText(/couldn’t be loaded/)).toBeNull();
});

it('says "Opened from a link" when the new payment is opened again from a link after Close', async () => {
  const created = payment(77, 'Lagoon Paper Demo');
  handler = (url, options) => {
    if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return json({ non_employee_check: created }, 201);
    if (url.pathname.endsWith('/non_employee_checks/77')) return json({ non_employee_check: created });
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments', <Link to="/checks-payments?tab=payments&payment=77">Open the new payment</Link>);
  await screen.findByText('Harbor Supply Demo');
  await createPayment(user, 'Lagoon Paper Demo');
  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  await user.click(within(pinned).getByRole('button', { name: 'Close' }));
  await waitFor(() => expect(screen.queryByRole('region', { name: 'Payment from a link' })).toBeNull());

  await user.click(screen.getByRole('link', { name: 'Open the new payment' }));
  const reopened = await screen.findByRole('region', { name: 'Payment from a link' });
  expect(within(reopened).getByText('Opened from a link. It isn’t on this page of the list.')).toBeTruthy();
  expect(within(reopened).queryByText(/Your new payment/)).toBeNull();
});

it('never moves the next client’s page, or another tab, to a payment created for the client before', async () => {
  for (const leave of ['client', 'tab'] as const) {
    const answer = deferred();
    const reads: string[] = [];
    handler = (url, options) => {
      if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return answer.promise;
      if (/\/non_employee_checks\/\d+$/.test(url.pathname)) reads.push(url.pathname);
      if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')], { totalPages: 2, count: 26 }));
      return undefined;
    };
    const user = userEvent.setup();
    // The same tree as renderPage, so the page stays mounted across the switch.
    const page = () => <MemoryRouter initialEntries={['/checks-payments?tab=payments&payment=5']}><FeedbackProvider><ChecksPayments /><Location /></FeedbackProvider></MemoryRouter>;
    const view = render(page());
    await screen.findByText('Harbor Supply Demo');
    await createPayment(user, 'Lagoon Paper Demo');
    await waitFor(() => expect(calls.some(({ method }) => method === 'POST')).toBe(true));

    if (leave === 'client') {
      companyState.id = 8;
      view.rerender(page());
    } else {
      await user.click(screen.getByRole('tab', { name: 'Taxes owed' }));
    }
    const before = screen.getByTestId('location').textContent;
    const readsBefore = reads.length;
    await act(async () => { answer.resolve(json({ non_employee_check: payment(77, 'Lagoon Paper Demo') }, 201)); });
    await act(async () => { await new Promise((done) => setTimeout(done, 20)); });

    expect(screen.getByTestId('location').textContent).toBe(before);
    expect(screen.getByTestId('location').textContent).not.toContain('payment=77');
    expect(reads.slice(readsBefore).some((path) => path.endsWith('/77'))).toBe(false);
    expect(screen.queryByText(/Your new payment/)).toBeNull();
    cleanup();
    companyState.id = 7;
  }
});

// A page that stays mounted across a client switch, as the app's does.
function switchablePage() {
  const page = () => <MemoryRouter initialEntries={['/checks-payments?tab=payments']}><FeedbackProvider><ChecksPayments /><Location /></FeedbackProvider></MemoryRouter>;
  const view = render(page());
  return { view, switchTo: (id: number) => { companyState.id = id; view.rerender(page()); } };
}
const posts = () => calls.filter(({ method }) => method === 'POST').length;
const reloads = () => calls.filter(({ url, method }) => method === 'GET'
  && (isList(url) || /\/non_employee_checks\/\d+$/.test(url.pathname) || url.pathname.endsWith('/payroll_liability_center'))).length;
const settle = () => act(async () => { await new Promise((done) => setTimeout(done, 30)); });

it('sends one create for a double click, and lands on that payment', async () => {
  const answer = deferred();
  handler = (url, options) => {
    if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return answer.promise;
    if (url.pathname.endsWith('/non_employee_checks/77')) return json({ non_employee_check: payment(77, 'Lagoon Paper Demo') });
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments', <Location />);
  await screen.findByText('Harbor Supply Demo');
  await user.click(screen.getByRole('button', { name: 'New payment' }));
  await user.selectOptions(screen.getByRole('combobox', { name: 'What is this payment for?' }), 'grt');
  await user.type(screen.getByRole('textbox', { name: 'Payable to' }), 'Lagoon Paper Demo');
  await user.type(screen.getByRole('textbox', { name: 'Amount' }), '127');
  const create = screen.getByRole('button', { name: 'Create payment' });
  // Both clicks before React renders the disabled button.
  act(() => { create.click(); create.click(); });
  await settle();
  expect(posts()).toBe(1);
  await act(async () => { answer.resolve(json({ non_employee_check: payment(77, 'Lagoon Paper Demo') }, 201)); });
  await screen.findByText(/Your new payment/);
  expect(screen.getByTestId('location').textContent).toContain('payment=77');
  expect(posts()).toBe(1);
});

it('leaves the next client’s open form alone, and reloads nothing, when the last client’s create answers', async () => {
  for (const outcome of ['created', 'failed'] as const) {
    const answer = deferred();
    handler = (url, options) => {
      if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return answer.promise;
      if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')]));
      return undefined;
    };
    const user = userEvent.setup();
    const { switchTo } = switchablePage();
    await screen.findByText('Harbor Supply Demo');
    await createPayment(user, 'Lagoon Paper Demo');
    await waitFor(() => expect(posts()).toBe(1));

    // The next client, with its own payment being typed.
    switchTo(8);
    await settle();
    await user.click(screen.getByRole('button', { name: 'New payment' }));
    await user.selectOptions(screen.getByRole('combobox', { name: 'What is this payment for?' }), 'grt');
    await user.type(screen.getByRole('textbox', { name: 'Payable to' }), 'Coral Office Demo');
    const create = screen.getByRole<HTMLButtonElement>('button', { name: 'Create payment' });
    expect(create.disabled).toBe(false);
    const reloadsBefore = reloads();
    // Whatever this harness already shows (a mocked side load may fail) stays as it was.
    const alertsBefore = screen.queryAllByRole('alert').map((alert) => alert.textContent);

    await act(async () => {
      answer.resolve(outcome === 'created'
        ? json({ non_employee_check: payment(77, 'Lagoon Paper Demo') }, 201)
        : json({ error: 'Payable to looks wrong for the last client' }, 422));
    });
    await settle();

    // The form is as the person left it, still open and ready to save.
    expect((screen.getByRole('textbox', { name: 'Payable to' }) as HTMLInputElement).value).toBe('Coral Office Demo');
    expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Create payment' }).disabled).toBe(false);
    expect(reloads()).toBe(reloadsBefore);
    expect(screen.queryByText(/looks wrong for the last client/)).toBeNull();
    expect(screen.queryAllByRole('alert').map((alert) => alert.textContent)).toEqual(alertsBefore);
    expect(screen.getByTestId('location').textContent).not.toContain('payment=77');
    cleanup();
    companyState.id = 7;
    calls = [];
  }
});

it('lands nowhere when the client switches away and back before the create answers', async () => {
  const answer = deferred();
  handler = (url, options) => {
    if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return answer.promise;
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const user = userEvent.setup();
  const { switchTo } = switchablePage();
  await screen.findByText('Harbor Supply Demo');
  await createPayment(user, 'Lagoon Paper Demo');
  await waitFor(() => expect(posts()).toBe(1));
  switchTo(8);
  await settle();
  switchTo(7);
  await settle();
  // Back on the first client, a new form can be saved: the old create is not this view's.
  await user.click(screen.getByRole('button', { name: 'New payment' }));
  await user.selectOptions(screen.getByRole('combobox', { name: 'What is this payment for?' }), 'grt');
  await user.type(screen.getByRole('textbox', { name: 'Payable to' }), 'Coral Office Demo');
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Create payment' }).disabled).toBe(false);
  const reloadsBefore = reloads();

  await act(async () => { answer.resolve(json({ non_employee_check: payment(77, 'Lagoon Paper Demo') }, 201)); });
  await settle();
  expect(screen.getByTestId('location').textContent).not.toContain('payment=77');
  expect(screen.queryByText(/Your new payment/)).toBeNull();
  expect((screen.getByRole('textbox', { name: 'Payable to' }) as HTMLInputElement).value).toBe('Coral Office Demo');
  expect(reloads()).toBe(reloadsBefore);
});

it('reloads and reads nothing when the create answers after the page has closed', async () => {
  for (const outcome of ['created', 'failed'] as const) {
    const answer = deferred();
    handler = (url, options) => {
      if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return answer.promise;
      if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')]));
      return undefined;
    };
    const errors = vi.spyOn(console, 'error').mockImplementation(() => {});
    const user = userEvent.setup();
    const { view } = switchablePage();
    await screen.findByText('Harbor Supply Demo');
    await createPayment(user, 'Lagoon Paper Demo');
    await waitFor(() => expect(posts()).toBe(1));
    view.unmount();
    const reloadsBefore = reloads();
    await act(async () => {
      answer.resolve(outcome === 'created' ? json({ non_employee_check: payment(77, 'Lagoon Paper Demo') }, 201) : json({ error: 'Down' }, 503));
    });
    await settle();
    expect(reloads()).toBe(reloadsBefore);
    expect(errors).not.toHaveBeenCalled();
    errors.mockRestore();
    calls = [];
  }
});

it('closes the link, and never reads or calls missing, a linked payment that was just deleted', async () => {
  let deleted = false;
  const reads: string[] = [];
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/94') && options?.method === 'DELETE') { deleted = true; return json({}); }
    if (url.pathname.endsWith('/non_employee_checks/94')) {
      reads.push(url.pathname);
      return deleted ? json({ error: 'Not found' }, 404) : json({ non_employee_check: payment(94, 'Tide Pool Demo') });
    }
    if (isList(url)) return json(listBody(deleted ? [payment(1, 'Harbor Supply Demo')] : [payment(1, 'Harbor Supply Demo'), payment(94, 'Tide Pool Demo')]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?payment=94', <Location />);
  const card = (await screen.findAllByText('Tide Pool Demo'))[0].closest('[data-payment-id]') as HTMLElement;
  const readsBefore = reads.length;
  await user.click(await rowAction(/^Delete the payment/, card));
  const confirm = await within(card).findByRole('group', { name: 'Delete the payment to Tide Pool Demo?' });
  await user.click(within(confirm).getByRole('button', { name: 'Delete payment' }));

  await waitFor(() => expect(screen.getByTestId('location').textContent).not.toContain('payment='));
  await waitFor(() => expect(screen.queryByText('Tide Pool Demo')).toBeNull());
  expect(screen.queryByText(/isn’t in this client’s payments/)).toBeNull();
  expect(reads.length).toBe(readsBefore);
});

it('keeps the new payment’s card when another change’s reload runs before the new link renders', async () => {
  const created = payment(77, 'Lagoon Paper Demo');
  const draft = payment(1, 'Harbor Supply Demo');
  const afterPrint = { ...draft, printed_at: '2026-12-18T01:00:00Z', check_status: 'printed', list_status: 'printed' } as NonEmployeeCheck;
  const createAnswer = deferred();
  const printAnswer = deferred();
  const reads: number[] = [];
  handler = (url, options) => {
    if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return createAnswer.promise;
    if (url.pathname.endsWith('/non_employee_checks/1/mark_printed') && options?.method === 'POST') return printAnswer.promise;
    const one = url.pathname.match(/\/non_employee_checks\/(\d+)$/);
    if (one && options?.method !== 'POST') {
      reads.push(Number(one[1]));
      return json({ non_employee_check: Number(one[1]) === 77 ? created : afterPrint });
    }
    // The new payment is not on this page of the list.
    if (isList(url)) return json(listBody([draft], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments', <Location />);
  const listed = (await screen.findByText('Harbor Supply Demo')).closest('[data-payment-id]') as HTMLElement;
  await user.click(await rowAction('Mark Printed', listed));
  await createPayment(user, 'Lagoon Paper Demo');

  // Both answers land before React renders the new link: the print's reload
  // of the linked payment runs while the old link (none) is still rendered.
  await act(async () => {
    createAnswer.resolve(json({ non_employee_check: created }, 201));
    await new Promise((done) => setTimeout(done, 0));
    printAnswer.resolve(json({ non_employee_check: afterPrint }));
    await new Promise((done) => setTimeout(done, 0));
  });

  await waitFor(() => expect(screen.getByTestId('location').textContent).toContain('payment=77'));
  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  await act(async () => { await new Promise((done) => setTimeout(done, 50)); });
  expect(within(screen.getByRole('region', { name: 'Payment from a link' })).getAllByText('Lagoon Paper Demo').length).toBeGreaterThan(0);
  expect(pinned).toBeTruthy();
  // Any read is of the payment linked now, never of no link or the old one.
  expect(reads.every((id) => id === 77)).toBe(true);
});

it('keeps the other query params when the deleted payment’s link closes', async () => {
  let deleted = false;
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/94') && options?.method === 'DELETE') { deleted = true; return json({}); }
    if (url.pathname.endsWith('/non_employee_checks/94')) return json({ non_employee_check: payment(94, 'Tide Pool Demo') });
    if (isList(url)) return json(listBody(deleted ? [payment(1, 'Harbor Supply Demo')] : [payment(1, 'Harbor Supply Demo'), payment(94, 'Tide Pool Demo')]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=94', <Location />);
  const card = (await screen.findAllByText('Tide Pool Demo'))[0].closest('[data-payment-id]') as HTMLElement;
  await user.click(await rowAction(/^Delete the payment/, card));
  const confirm = await within(card).findByRole('group', { name: 'Delete the payment to Tide Pool Demo?' });
  await user.click(within(confirm).getByRole('button', { name: 'Delete payment' }));

  await waitFor(() => expect(screen.getByTestId('location').textContent).not.toContain('payment='));
  expect(screen.getByTestId('location').textContent).toContain('tab=payments');
});

it('keeps the open link when a different payment is deleted', async () => {
  let deleted = false;
  const reads: number[] = [];
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/1') && options?.method === 'DELETE') { deleted = true; return json({}); }
    const one = url.pathname.match(/\/non_employee_checks\/(\d+)$/);
    if (one && options?.method !== 'DELETE') {
      reads.push(Number(one[1]));
      return json({ non_employee_check: payment(94, 'Tide Pool Demo') });
    }
    // The linked payment is not on this page of the list.
    if (isList(url)) return json(listBody(deleted ? [payment(2, 'Reef Repairs Demo')] : [payment(1, 'Harbor Supply Demo'), payment(2, 'Reef Repairs Demo')], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=94', <Location />);
  await screen.findByRole('region', { name: 'Payment from a link' });
  const card = screen.getByText('Harbor Supply Demo').closest('[data-payment-id]') as HTMLElement;
  await user.click(await rowAction(/^Delete the payment/, card));
  const confirm = await within(card).findByRole('group', { name: 'Delete the payment to Harbor Supply Demo?' });
  await user.click(within(confirm).getByRole('button', { name: 'Delete payment' }));

  await waitFor(() => expect(screen.queryByText('Harbor Supply Demo')).toBeNull());
  expect(screen.getByTestId('location').textContent).toContain('payment=94');
  expect(within(screen.getByRole('region', { name: 'Payment from a link' })).getAllByText('Tide Pool Demo').length).toBeGreaterThan(0);
  expect(reads.every((id) => id === 94)).toBe(true);
});

it('keeps the link and the URL when deleting the linked payment fails', async () => {
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/94') && options?.method === 'DELETE') return json({ error: 'Check was printed meanwhile.' }, 422);
    if (url.pathname.endsWith('/non_employee_checks/94')) return json({ non_employee_check: payment(94, 'Tide Pool Demo') });
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo'), payment(94, 'Tide Pool Demo')]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=94', <Location />);
  const card = (await screen.findAllByText('Tide Pool Demo'))[0].closest('[data-payment-id]') as HTMLElement;
  await user.click(await rowAction(/^Delete the payment/, card));
  const confirm = await within(card).findByRole('group', { name: 'Delete the payment to Tide Pool Demo?' });
  await user.click(within(confirm).getByRole('button', { name: 'Delete payment' }));

  expect(await screen.findByText('Check was printed meanwhile.')).toBeTruthy();
  expect(screen.getByTestId('location').textContent).toContain('payment=94');
  expect(screen.getByTestId('location').textContent).toContain('tab=payments');
  expect(document.querySelector('[data-linked-payment]')?.getAttribute('data-payment-id')).toBe('94');
  expect(screen.queryByText(/isn’t in this client’s payments/)).toBeNull();
});

it('drops a first read of the linked payment still on its way when that payment is deleted', async () => {
  const firstRead = deferred();
  let deleted = false;
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/94') && options?.method === 'DELETE') { deleted = true; return json({}); }
    if (url.pathname.endsWith('/non_employee_checks/94')) return firstRead.promise;
    if (isList(url)) return json(listBody(deleted ? [payment(1, 'Harbor Supply Demo')] : [payment(1, 'Harbor Supply Demo'), payment(94, 'Tide Pool Demo')]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=94', <Location />);
  const card = (await screen.findAllByText('Tide Pool Demo'))[0].closest('[data-payment-id]') as HTMLElement;
  await user.click(await rowAction(/^Delete the payment/, card));
  const confirm = await within(card).findByRole('group', { name: 'Delete the payment to Tide Pool Demo?' });
  await user.click(within(confirm).getByRole('button', { name: 'Delete payment' }));
  await waitFor(() => expect(screen.getByTestId('location').textContent).not.toContain('payment='));

  // The read started before the delete answers late, with a 404.
  await act(async () => { firstRead.resolve(json({ error: 'Not found' }, 404)); });
  expect(screen.queryByText('Tide Pool Demo')).toBeNull();
  expect(screen.queryByText(/isn’t in this client’s payments/)).toBeNull();
});

// React Router sets the URL in a transition: the urgent render of a create or
// delete runs first with the old link still in the URL, and must not put the
// old link back where a later reload reads it. In a browser the transition
// commits later; under act() it would commit at once, so this gate holds it
// open: it suspends the transition's render while the URL matches, until
// released (a suspended transition keeps the old URL on screen). It wraps
// the page, so the held transition never renders the page itself: in a
// browser the urgent render commits, and a reload can run, before the
// transition renders the page at all.
const tick = () => new Promise((done) => setTimeout(done, 0));
function transitionGate(match: (search: string) => boolean) {
  let release!: () => void;
  const promise = new Promise<void>((done) => { release = done; });
  let open = true;
  function Gate({ children }: { children: React.ReactNode }) {
    const { search } = useLocation();
    if (open && match(search)) use(promise);
    return children;
  }
  return {
    wrap: (page: React.ReactNode) => <Suspense fallback={null}><Gate>{page}</Gate></Suspense>,
    release: () => { open = false; release(); },
  };
}

it('keeps the new payment’s card when the urgent render after Create Payment flushes before another change’s reload', async () => {
  const created = payment(77, 'Lagoon Paper Demo');
  const draft = payment(1, 'Harbor Supply Demo');
  const afterPrint = { ...draft, printed_at: '2026-12-18T01:00:00Z', check_status: 'printed', list_status: 'printed' } as NonEmployeeCheck;
  const createAnswer = deferred();
  const printAnswer = deferred();
  const reads: number[] = [];
  handler = (url, options) => {
    if (url.pathname.endsWith('/admin/non_employee_checks') && options?.method === 'POST') return createAnswer.promise;
    if (url.pathname.endsWith('/non_employee_checks/1/mark_printed') && options?.method === 'POST') return printAnswer.promise;
    const one = url.pathname.match(/\/non_employee_checks\/(\d+)$/);
    if (one && options?.method !== 'POST') {
      const id = Number(one[1]);
      reads.push(id);
      return json({ non_employee_check: id === 77 ? created : id === 9 ? payment(9, 'Coral Office Supply Demo') : afterPrint });
    }
    if (isList(url)) return json(listBody([draft], { totalPages: 2, count: 26 }));
    return undefined;
  };
  const gate = transitionGate((search) => search.includes('payment=77'));
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=9', <Location />, gate.wrap);
  await screen.findByRole('region', { name: 'Payment from a link' });
  const listed = screen.getByText('Harbor Supply Demo').closest('[data-payment-id]') as HTMLElement;
  await user.click(await rowAction('Mark Printed', listed));
  await createPayment(user, 'Lagoon Paper Demo');
  const readsBefore = reads.length;

  // The create answers; its urgent render commits with payment=9 still in the URL.
  await act(async () => { createAnswer.resolve(json({ non_employee_check: created }, 201)); await tick(); });
  await act(async () => { await tick(); });
  expect(screen.queryByRole('textbox', { name: 'Payable to' })).toBeNull();
  expect(screen.getByTestId('location').textContent).toContain('payment=9');
  // The print answers before the new link commits, and reloads the linked payment.
  await act(async () => { printAnswer.resolve(json({ non_employee_check: afterPrint })); await tick(); });
  await act(async () => { gate.release(); await tick(); });
  await act(async () => { await new Promise((done) => setTimeout(done, 50)); });

  expect(screen.getByTestId('location').textContent).toContain('payment=77');
  expect(reads.slice(readsBefore)).not.toContain(9);
  const pinned = screen.getByRole('region', { name: 'Payment from a link' });
  expect(within(pinned).getAllByText('Lagoon Paper Demo').length).toBeGreaterThan(0);
  expect(screen.queryAllByText('Coral Office Supply Demo')).toHaveLength(0);
});

it('reads nothing for a deleted linked payment when the urgent render after the delete flushes before another change’s reload', async () => {
  const draft = payment(1, 'Harbor Supply Demo');
  const afterPrint = { ...draft, printed_at: '2026-12-18T01:00:00Z', check_status: 'printed', list_status: 'printed' } as NonEmployeeCheck;
  const deleteAnswer = deferred();
  const printAnswer = deferred();
  let deleted = false;
  const reads: number[] = [];
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/94') && options?.method === 'DELETE') return deleteAnswer.promise.then((answer) => { deleted = true; return answer; });
    if (url.pathname.endsWith('/non_employee_checks/1/mark_printed') && options?.method === 'POST') return printAnswer.promise;
    const one = url.pathname.match(/\/non_employee_checks\/(\d+)$/);
    if (one && options?.method !== 'POST' && options?.method !== 'DELETE') {
      const id = Number(one[1]);
      reads.push(id);
      if (id === 94) return deleted ? json({ error: 'Not found' }, 404) : json({ non_employee_check: payment(94, 'Tide Pool Demo') });
      return json({ non_employee_check: afterPrint });
    }
    if (isList(url)) return json(listBody(deleted ? [draft] : [draft, payment(94, 'Tide Pool Demo')]));
    return undefined;
  };
  const gate = transitionGate((search) => !search.includes('payment='));
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=94', <Location />, gate.wrap);
  const card = (await screen.findAllByText('Tide Pool Demo'))[0].closest('[data-payment-id]') as HTMLElement;
  const listed = screen.getByText('Harbor Supply Demo').closest('[data-payment-id]') as HTMLElement;
  await user.click(await rowAction('Mark Printed', listed));
  await user.click(await rowAction(/^Delete the payment/, card));
  const confirm = await within(card).findByRole('group', { name: 'Delete the payment to Tide Pool Demo?' });
  await user.click(within(confirm).getByRole('button', { name: 'Delete payment' }));
  const readsBefore = reads.length;

  // The delete answers; its urgent render commits with payment=94 still in the URL.
  await act(async () => { deleteAnswer.resolve(json({})); await tick(); });
  await act(async () => { await tick(); });
  expect(screen.getByTestId('location').textContent).toContain('payment=94');
  // The print answers before the closed link commits, and reloads the linked payment.
  await act(async () => { printAnswer.resolve(json({ non_employee_check: afterPrint })); await tick(); });
  await act(async () => { gate.release(); await tick(); });
  await act(async () => { await new Promise((done) => setTimeout(done, 50)); });

  expect(screen.getByTestId('location').textContent).not.toContain('payment=');
  expect(reads.slice(readsBefore)).not.toContain(94);
  expect(screen.queryByText(/isn’t in this client’s payments/)).toBeNull();
});
