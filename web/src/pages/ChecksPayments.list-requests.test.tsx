// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Link, MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { NonEmployeeCheck } from '@/types';
import { ChecksPayments } from './ChecksPayments';

// The Payments list and a linked payment against requests that answer late,
// fail, or change what the list holds. Fictional demo payments only.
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
const listCalls = () => calls.filter(({ url, method }) => method === 'GET' && isList(url));
function deferred() {
  let resolve!: (response: Response) => void;
  const promise = new Promise<Response>((done) => { resolve = done; });
  return { promise, resolve };
}

function renderPage(path = '/checks-payments', extra: React.ReactNode = null) {
  return render(<MemoryRouter initialEntries={[path]}><FeedbackProvider><ChecksPayments />{extra}</FeedbackProvider></MemoryRouter>);
}

it('keeps the latest search when an older search answers last', async () => {
  const older = deferred();
  handler = (url) => {
    if (!isList(url)) return undefined;
    const q = url.searchParams.get('q');
    if (q === 'harbor') return older.promise;
    if (q === 'reef') return json(listBody([payment(2, 'Reef Repairs Demo')]));
    return json(listBody([payment(1, 'Harbor Supply Demo'), payment(2, 'Reef Repairs Demo')]));
  };
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Harbor Supply Demo');

  const search = screen.getByRole('searchbox', { name: 'Search payments' });
  await user.type(search, 'harbor');
  await waitFor(() => expect(listCalls().some(({ url }) => url.searchParams.get('q') === 'harbor')).toBe(true));
  await user.clear(search);
  await user.type(search, 'reef');
  await waitFor(() => expect(screen.queryByText('Harbor Supply Demo')).toBeNull());
  expect(screen.getByText('Reef Repairs Demo')).toBeTruthy();

  await act(async () => { older.resolve(json(listBody([payment(1, 'Harbor Supply Demo')]))); });
  expect(screen.queryByText('Harbor Supply Demo')).toBeNull();
  expect(screen.getByText('Reef Repairs Demo')).toBeTruthy();
  expect(screen.getByText(/1 payment match/)).toBeTruthy();
});

it('shows the list while a linked payment loads, and offers a retry when the lookup fails rather than calling it missing', async () => {
  const linked = deferred();
  let lookups = 0;
  handler = (url) => {
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')], { totalPages: 2, count: 26 }));
    if (url.pathname.endsWith('/non_employee_checks/9')) {
      lookups += 1;
      return lookups === 1 ? linked.promise : json({ non_employee_check: payment(9, 'Coral Office Supply Demo') });
    }
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=9');
  // The list doesn't wait for the linked payment.
  expect(await screen.findByText('Harbor Supply Demo')).toBeTruthy();

  await act(async () => { linked.resolve(json({ error: 'Service unavailable' }, 503)); });
  const problem = await screen.findByText(/The linked payment couldn’t be loaded/);
  expect(screen.queryByText(/isn’t in this client’s payments/)).toBeNull();

  await user.click(within(problem.parentElement as HTMLElement).getByRole('button', { name: 'Try again' }));
  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  expect(within(pinned).getAllByText('Coral Office Supply Demo').length).toBeGreaterThan(0);
  expect(within(pinned).getByText(/It isn’t on this page of the list/)).toBeTruthy();
  expect(screen.queryByText(/couldn’t be loaded/)).toBeNull();
});

it('says a linked payment is missing only when the server answers 404', async () => {
  handler = (url) => {
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')]));
    if (url.pathname.endsWith('/non_employee_checks/9')) return json({ error: 'Not found' }, 404);
    return undefined;
  };
  renderPage('/checks-payments?tab=payments&payment=9');
  expect(await screen.findByText(/The linked payment isn’t in this client’s payments/)).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
});

it('keeps the latest link when an earlier link’s lookup answers last', async () => {
  const first = deferred();
  handler = (url) => {
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')]));
    if (url.pathname.endsWith('/non_employee_checks/9')) return first.promise;
    if (url.pathname.endsWith('/non_employee_checks/10')) return json({ non_employee_check: payment(10, 'Reef Repairs Demo') });
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=9', <Link to="/checks-payments?tab=payments&payment=10">Open the other payment</Link>);
  await screen.findByText('Harbor Supply Demo');
  await user.click(screen.getByRole('link', { name: 'Open the other payment' }));
  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  expect(within(pinned).getAllByText('Reef Repairs Demo').length).toBeGreaterThan(0);

  await act(async () => { first.resolve(json({ non_employee_check: payment(9, 'Coral Office Supply Demo') })); });
  expect(within(screen.getByRole('region', { name: 'Payment from a link' })).getAllByText('Reef Repairs Demo').length).toBeGreaterThan(0);
  expect(screen.queryAllByText('Coral Office Supply Demo')).toHaveLength(0);
});

it('reloads the filtered page after Mark Printed, and says so when that reload fails', async () => {
  let printed = false;
  let failReload = false;
  const draft = payment(3, 'Harbor Supply Demo');
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/3/mark_printed') && options?.method === 'POST') {
      printed = true;
      return json({ non_employee_check: { ...draft, printed_at: '2026-12-18T01:00:00Z', check_status: 'printed', list_status: 'printed' } });
    }
    if (isList(url)) {
      if (failReload && printed) return json({ error: 'Service unavailable' }, 503);
      // Under the Draft filter the printed payment leaves the list.
      return json(listBody(printed && url.searchParams.get('status') === 'draft' ? [] : [draft]));
    }
    return undefined;
  };
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Harbor Supply Demo');
  await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by status' }), 'draft');
  await waitFor(() => expect(listCalls().at(-1)?.url.searchParams.get('status')).toBe('draft'));
  const before = listCalls().length;

  await user.click(await screen.findByRole('button', { name: 'Mark Printed' }));
  await waitFor(() => expect(listCalls().length).toBe(before + 1));
  expect(listCalls().at(-1)?.url.searchParams.get('status')).toBe('draft');
  await waitFor(() => expect(screen.queryByText('Harbor Supply Demo')).toBeNull());
  expect(screen.getByText(/0 payments match these filters/)).toBeTruthy();

  // Now the save works but the reload after it fails.
  printed = false;
  failReload = true;
  await user.selectOptions(screen.getByRole('combobox', { name: 'Filter payments by status' }), 'all');
  await user.click(await screen.findByRole('button', { name: 'Mark Printed' }));
  expect(await screen.findByText(/The change was saved, but the list and totals didn’t refresh/)).toBeTruthy();
  failReload = false;
  await user.click(screen.getByRole('button', { name: 'Refresh the list' }));
  await waitFor(() => expect(screen.queryByText(/didn’t refresh/)).toBeNull());
});

it('warns when the reload after a delete fails, and goes back a page when a delete empties the last one', async () => {
  const onLastPage = payment(5, 'Island Freight Demo');
  let deleted = false;
  let failReload = false;
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/5') && options?.method === 'DELETE') {
      deleted = true;
      return json({ message: 'Deleted' });
    }
    if (isList(url)) {
      if (failReload) return json({ error: 'Service unavailable' }, 503);
      const page = Number(url.searchParams.get('page'));
      if (!deleted) return json(listBody(page === 2 ? [onLastPage] : [payment(1, 'Harbor Supply Demo')], { page, totalPages: 2, count: 26 }));
      return json(listBody(page === 2 ? [] : [payment(1, 'Harbor Supply Demo')], { page, totalPages: 1, count: 25 }));
    }
    return undefined;
  };
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Harbor Supply Demo');
  await user.click(screen.getByRole('button', { name: /Older/ }));
  await screen.findByText('Island Freight Demo');

  await user.click(screen.getByRole('button', { name: 'Delete payment' }));
  await user.click(within(screen.getByRole('group', { name: 'Delete the payment to Island Freight Demo?' })).getByRole('button', { name: 'Delete payment' }));
  // Page 2 is gone, so the list moves to page 1.
  await waitFor(() => expect(listCalls().at(-1)?.url.searchParams.get('page')).toBe('1'));
  expect(await screen.findByText('Harbor Supply Demo')).toBeTruthy();
  expect(screen.getByText(/25 payments/)).toBeTruthy();

  // A delete whose reload fails keeps the success and says the totals may be stale.
  deleted = false;
  handler = ((original) => (url: URL, options?: RequestInit) => {
    if (url.pathname.endsWith('/non_employee_checks/1') && options?.method === 'DELETE') {
      failReload = true;
      return json({ message: 'Deleted' });
    }
    return original(url, options);
  })(handler);
  await user.click(screen.getByRole('button', { name: 'Delete payment' }));
  await user.click(within(screen.getByRole('group', { name: 'Delete the payment to Harbor Supply Demo?' })).getByRole('button', { name: 'Delete payment' }));
  expect(await screen.findByText(/The change was saved, but the list and totals didn’t refresh/)).toBeTruthy();
  expect(screen.getAllByText('Check deleted.').length).toBeGreaterThan(0);
});

it('keeps the latest Taxes owed when an earlier load answers last', async () => {
  const first = deferred();
  let centers = 0;
  const draft = payment(3, 'Harbor Supply Demo');
  handler = (url, options) => {
    if (url.pathname.endsWith('/payroll_liability_center')) {
      centers += 1;
      return centers === 1 ? first.promise : json({ payroll_liability_center: { company_id: 7, as_of: '2026-12-19', obligations: [], payments: [], totals: {} } });
    }
    if (url.pathname.endsWith('/non_employee_checks/3/mark_printed') && options?.method === 'POST') {
      return json({ non_employee_check: { ...draft, printed_at: '2026-12-18T01:00:00Z', list_status: 'printed' } });
    }
    if (isList(url)) return json(listBody([draft]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage();
  // Mark Printed reloads Taxes owed while the first load is still out.
  await user.click(await screen.findByRole('button', { name: 'Mark Printed' }));
  await waitFor(() => expect(centers).toBe(2));
  await user.click(screen.getByRole('tab', { name: 'Taxes owed' }));
  expect(await screen.findByText('Taxes owed as of 2026-12-19')).toBeTruthy();

  await act(async () => { first.resolve(json({ payroll_liability_center: { company_id: 7, as_of: '2026-12-01', obligations: [], payments: [], totals: {} } })); });
  expect(screen.getByText('Taxes owed as of 2026-12-19')).toBeTruthy();
  expect(screen.queryByText('Taxes owed as of 2026-12-01')).toBeNull();
});

it('offers a retry in place when the list fails to load, and never shows an old count or total as current', async () => {
  let fail = false;
  handler = (url) => {
    if (!isList(url)) return undefined;
    if (fail) return json({ error: 'Service unavailable' }, 503);
    const page = Number(url.searchParams.get('page'));
    return json(listBody([payment(page, page === 2 ? 'Island Freight Demo' : 'Harbor Supply Demo')], { page, totalPages: 2, count: 26 }));
  };
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Harbor Supply Demo');
  expect(screen.getByText(/26 payments/)).toBeTruthy();

  fail = true;
  await user.click(screen.getByRole('button', { name: /Older/ }));
  const problem = await screen.findByText(/The payments list didn’t load, so what’s below may be out of date/);
  expect(screen.queryByText(/26 payments/)).toBeNull();
  expect(screen.getByText('Count and total not available until the list loads.')).toBeTruthy();

  fail = false;
  await user.click(within(problem.parentElement as HTMLElement).getByRole('button', { name: 'Try again' }));
  expect(await screen.findByText('Island Freight Demo')).toBeTruthy();
  expect(screen.getByText(/26 payments/)).toBeTruthy();
  expect(screen.queryByText(/didn’t load/)).toBeNull();
});

it('says nothing was found only when the list actually loaded empty', async () => {
  let fail = true;
  handler = (url) => {
    if (!isList(url)) return undefined;
    return fail ? json({ error: 'Service unavailable' }, 503) : json(listBody([]));
  };
  const user = userEvent.setup();
  renderPage();
  const problem = await screen.findByText(/The payments list didn’t load/);
  expect(screen.queryByText('No tax or other payments yet.')).toBeNull();
  expect(screen.queryByText('0 payments')).toBeNull();
  fail = false;
  await user.click(within(problem.parentElement as HTMLElement).getByRole('button', { name: 'Try again' }));
  expect(await screen.findByText('No tax or other payments yet.')).toBeTruthy();
});

it('warns with Refresh the list when the reload after a void fails', async () => {
  let voided = false;
  const draft = payment(3, 'Harbor Supply Demo');
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/3/void_check') && options?.method === 'POST') {
      voided = true;
      return json({ non_employee_check: { ...draft, voided: true, list_status: 'voided' } });
    }
    if (isList(url)) return voided ? json({ error: 'Service unavailable' }, 503) : json(listBody([draft]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage();
  await screen.findByText('Harbor Supply Demo');
  await user.click(screen.getByRole('button', { name: 'Void' }));
  await user.type(screen.getByPlaceholderText('Void reason'), 'Spoiled');
  await user.click(screen.getByRole('button', { name: 'Confirm' }));
  expect(await screen.findByText(/The change was saved, but the list and totals didn’t refresh/)).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Refresh the list' })).toBeTruthy();
});

it('drops a payments CSV that answers after the client changed', async () => {
  const exported = deferred();
  handler = (url) => {
    if (url.pathname.endsWith('/non_employee_checks/export')) return exported.promise;
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')]));
    return undefined;
  };
  const createObjectURL = vi.fn(() => 'blob:x');
  vi.stubGlobal('URL', Object.assign(URL, { createObjectURL, revokeObjectURL: () => undefined }));
  const user = userEvent.setup();
  const view = renderPage();
  await screen.findByText('Harbor Supply Demo');
  await user.click(screen.getByRole('button', { name: /Export CSV/ }));
  await waitFor(() => expect(calls.some(({ url }) => url.pathname.endsWith('/non_employee_checks/export'))).toBe(true));

  companyState.id = 8;
  // The same tree as renderPage, so the page stays mounted across the switch.
  view.rerender(<MemoryRouter initialEntries={['/checks-payments']}><FeedbackProvider><ChecksPayments />{null}</FeedbackProvider></MemoryRouter>);
  await act(async () => { exported.resolve(new Response('a,b\n', { status: 200, headers: { 'Content-Type': 'text/csv' } })); });
  await act(async () => { await new Promise((done) => setTimeout(done, 20)); });
  expect(createObjectURL).not.toHaveBeenCalled();
});

it('refreshes the payment a link opened after it is voided, so its card never shows it as still paid', async () => {
  let voided = false;
  const slowLookup = deferred();
  const paid = payment(3, 'Harbor Supply Demo', { check_status: 'paid', list_status: 'paid', printed_at: '2026-12-10T01:00:00Z', paid_at: '2026-12-11T01:00:00Z', payment_date: '2026-12-11' });
  const afterVoid = { ...paid, voided: true, voided_at: '2026-12-19T01:00:00Z', void_reason: 'Spoiled', check_status: 'voided', list_status: 'voided' };
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/3/void_check') && options?.method === 'POST') {
      voided = true;
      return json({ non_employee_check: afterVoid });
    }
    // The lookup after the void is slow: the card mustn't show the paid copy meanwhile.
    if (url.pathname.endsWith('/non_employee_checks/3')) return voided ? slowLookup.promise : json({ non_employee_check: paid });
    // Under the Active filter the voided payment leaves the list.
    if (isList(url)) return json(listBody(voided ? [] : [paid]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=3');
  await user.click(await screen.findByRole('button', { name: 'Void' }));
  await user.type(screen.getByPlaceholderText('Void reason'), 'Spoiled');
  await user.click(screen.getByRole('button', { name: 'Confirm' }));

  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  await waitFor(() => expect(within(pinned).queryByRole('button', { name: 'Void' })).toBeNull());
  expect(within(pinned).queryByRole('button', { name: 'Edit' })).toBeNull();
  expect(within(pinned).getAllByText(/Voided/i).length).toBeGreaterThan(0);
  // The void form closes with the void, not after the reload.
  expect(screen.queryByPlaceholderText('Void reason')).toBeNull();
  await act(async () => { slowLookup.resolve(json({ non_employee_check: afterVoid })); });
  expect(within(screen.getByRole('region', { name: 'Payment from a link' })).queryByRole('button', { name: 'Void' })).toBeNull();
});

it('reads the linked payment again when Mark Printed is refused because the payment changed', async () => {
  let renumbered = false;
  const draft = payment(3, 'Harbor Supply Demo');
  const lookups: string[] = [];
  handler = (url, options) => {
    if (url.pathname.endsWith('/non_employee_checks/3/mark_printed') && options?.method === 'POST') {
      renumbered = true;
      return json({ code: 'check_changed', error: 'Check #4003 (now #4010) changed.', changed: [{ id: 3, shown_number: '4003', current_number: '4010' }] }, 409);
    }
    if (url.pathname.endsWith('/non_employee_checks/3')) {
      lookups.push(renumbered ? 'after' : 'before');
      return json({ non_employee_check: renumbered ? { ...draft, check_number: '4010' } : draft });
    }
    // The list's page no longer holds the linked payment.
    if (isList(url)) return json(listBody(renumbered ? [] : [draft]));
    return undefined;
  };
  const user = userEvent.setup();
  renderPage('/checks-payments?tab=payments&payment=3');
  await user.click(await screen.findByRole('button', { name: 'Mark Printed' }));
  await waitFor(() => expect(lookups).toContain('after'));
  const pinned = await screen.findByRole('region', { name: 'Payment from a link' });
  expect(within(pinned).getAllByText(/4010/).length).toBeGreaterThan(0);
});

it('moves focus into the Mark Paid dialog as it opens, and back to Mark Paid when it closes', async () => {
  const printed = payment(3, 'Harbor Supply Demo', { printed_at: '2026-12-10T01:00:00Z', check_status: 'printed', list_status: 'printed' });
  handler = (url) => (isList(url) ? json(listBody([printed])) : undefined);
  renderPage();
  const trigger = await screen.findByRole('button', { name: 'Mark Paid' });
  // A scripted click: the button never takes focus, and no animation frame
  // runs before focus is checked (a background tab may never run one).
  const frames = vi.spyOn(window, 'requestAnimationFrame').mockImplementation(() => 0);
  try {
    act(() => { fireEvent.click(trigger); });
    const dialog = screen.getByRole('dialog', { name: 'Confirm payment was issued' });
    expect(dialog.contains(document.activeElement)).toBe(true);
    expect(document.activeElement).toBe(within(dialog).getByLabelText('Payment date'));
  } finally {
    frames.mockRestore();
  }
  act(() => { fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Cancel' })); });
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Mark Paid' })));
});

it('frees Export on a client switch mid-export, and never saves a payments CSV abandoned by switching away and back', async () => {
  const exports: Array<ReturnType<typeof deferred>> = [];
  handler = (url) => {
    if (url.pathname.endsWith('/non_employee_checks/export')) {
      const pending = deferred();
      exports.push(pending);
      return pending.promise;
    }
    if (isList(url)) return json(listBody([payment(1, 'Harbor Supply Demo')]));
    return undefined;
  };
  const createObjectURL = vi.fn(() => 'blob:x');
  vi.stubGlobal('URL', Object.assign(URL, { createObjectURL, revokeObjectURL: () => undefined }));
  const user = userEvent.setup();
  // The same tree as renderPage, so the page stays mounted across the switch.
  const page = () => <MemoryRouter initialEntries={['/checks-payments']}><FeedbackProvider><ChecksPayments />{null}</FeedbackProvider></MemoryRouter>;
  const view = renderPage();
  await screen.findByText('Harbor Supply Demo');
  await user.click(screen.getByRole('button', { name: /Export CSV/ }));
  await waitFor(() => expect(exports).toHaveLength(1));
  expect((screen.getByRole('button', { name: /Exporting/ }) as HTMLButtonElement).disabled).toBe(true);

  // Client B: its Export isn't stuck behind client A's unfinished file.
  companyState.id = 8;
  view.rerender(page());
  await waitFor(() => expect((screen.getByRole('button', { name: /Export CSV/ }) as HTMLButtonElement).disabled).toBe(false));

  // Back to client A: the file asked for before the switch is still not saved.
  companyState.id = 7;
  view.rerender(page());
  await act(async () => { exports[0].resolve(new Response('a,b\n', { status: 200, headers: { 'Content-Type': 'text/csv' } })); });
  await act(async () => { await new Promise((done) => setTimeout(done, 20)); });
  expect(createObjectURL).not.toHaveBeenCalled();
});
