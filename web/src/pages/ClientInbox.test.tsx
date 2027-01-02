// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter, useLocation } from 'react-router';
import { ClientInbox } from './ClientInbox';
import type { CompanyListItem } from '@/services/api';
import { mergeInboxRows, type InboxRow, type RunBoardRow } from '@/services/clientInbox';
const mocks = vi.hoisted(() => ({ user: { id: 1, organization_id: 1 } as { id: number; organization_id: number; organization_name?: string }, activeOrganizationName: undefined as string | undefined, list: vi.fn(), counts: vi.fn(), hrTasks: vi.fn(), runBoard: vi.fn(), payPeriodReadiness: vi.fn(), switchCompany: vi.fn(), companies: [] as CompanyListItem[] }));
vi.mock('@/services/clientInbox', async original => ({ ...await original<object>(), clientInboxApi: { list: mocks.list, counts: mocks.counts, hrTasks: mocks.hrTasks, runBoard: mocks.runBoard, payPeriodReadiness: mocks.payPeriodReadiness } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.user }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ companies: mocks.companies, switchCompany: mocks.switchCompany, activeOrganizationName: mocks.activeOrganizationName }) }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));
const row = (kind: InboxRow['kind'], id = 1): InboxRow => ({ id, key: `${kind}:${id}`, kind, company_id: 2, company_name: 'Second client', title: `${kind} item ${id}`, activity_at: '2026-11-12T00:00:00Z', unread: true, waiting: true });
function Destination() {
  const location = useLocation();
  return <output data-testid="destination">{location.pathname + location.search}</output>;
}
beforeEach(() => {
  vi.clearAllMocks();
  mocks.user = { id: 1, organization_id: 1 };
  mocks.activeOrganizationName = undefined;
  mocks.companies = [{ id: 2, organization_id: 1, name: 'Second client', active: true, payroll_environment: 'live' } as CompanyListItem];
  HTMLElement.prototype.scrollTo = vi.fn(function (this: HTMLElement, options?: ScrollToOptions | number, y?: number) { this.scrollTop = typeof options === 'number' ? y || 0 : options?.top || 0; });
  mocks.list.mockResolvedValue({ data: [row('message')], meta: { next_cursor: null } });
  mocks.counts.mockResolvedValue({ data: { unread_count: 310, unread_messages: 210, unread_documents: 100, waiting_count: 320 } });
  mocks.hrTasks.mockResolvedValue({ data: [], groups: [], counts: { overdue: 0, due_this_week: 0, waiting_on_client: 0 }, meta: { next_cursor: null, per_page: 25, as_of: '2026-12-04' } });
  mocks.payPeriodReadiness.mockResolvedValue({ data: [], meta: { lead_days: 5 } });
  mocks.switchCompany.mockReturnValue(true);
});
afterEach(cleanup);

it.each(['employee_verification', 'lifecycle_activation_blocked'])('normalizes unavailable %s deep links out of the URL before loading and hides locked counts', async kind => {
  mocks.list.mockImplementation(({ kind: requestedKind }) => Promise.resolve({
    data: requestedKind === 'employee_verification' || requestedKind === 'lifecycle_activation_blocked' ? [] : [row('message')],
    meta: { next_cursor: null },
  }));
  render(<MemoryRouter initialEntries={[`/app/client-inbox?kind=${kind}&status=all`]}><ClientInbox /><Destination /></MemoryRouter>);
  await screen.findByText('message item 1');
  expect(mocks.list).not.toHaveBeenCalledWith(expect.objectContaining({ kind }));
  expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ kind: undefined, status: 'all' }));
  expect((screen.getByLabelText('Kind') as HTMLSelectElement).value).toBe('');
  expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?status=all');
  expect(screen.queryByRole('option', { name: 'Employee updates to verify' })).toBeNull();
  expect(screen.queryByRole('option', { name: 'Blocked mode switches' })).toBeNull();
  expect(screen.queryByText(/\d+ to verify/)).toBeNull();
});

it.each([
  ['employee_verification', { client_managed_employee_lifecycle: true }],
  ['employee_verification', { staff_employee_lifecycle_available: true }],
  ['lifecycle_activation_blocked', { has_blocked_lifecycle_activation: true }],
] as const)('keeps available %s deep links in the URL, API request, and Kind selector', async (kind, flags) => {
  Object.assign(mocks.companies[0], flags);
  mocks.list.mockImplementation(({ kind: requestedKind }) => Promise.resolve({
    data: [row(requestedKind === kind ? kind : 'message')],
    meta: { next_cursor: null },
  }));
  render(<MemoryRouter initialEntries={[`/app/client-inbox?kind=${kind}&status=all`]}><ClientInbox /><Destination /></MemoryRouter>);
  await screen.findByText(`${kind} item 1`);
  expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ kind, status: 'all' }));
  expect((screen.getByLabelText('Kind') as HTMLSelectElement).value).toBe(kind);
  expect(screen.getByTestId('destination').textContent).toBe(`/app/client-inbox?kind=${kind}&status=all`);
});

it('offers the blocked switch filter from another kind before any blocked row is loaded', async () => {
  mocks.companies[0].has_blocked_lifecycle_activation = true;
  mocks.list.mockImplementation(({ kind }) => Promise.resolve({
    data: [row(kind === 'lifecycle_activation_blocked' ? kind : 'message')], meta: { next_cursor: null },
  }));
  render(<MemoryRouter initialEntries={['/app/client-inbox?kind=message']}><ClientInbox /></MemoryRouter>);
  await screen.findByText('message item 1');
  expect(screen.queryByText('lifecycle_activation_blocked item 1')).toBeNull();
  expect(screen.getByRole('option', { name: 'Blocked mode switches' })).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Kind'), { target: { value: 'lifecycle_activation_blocked' } });
  expect(await screen.findByText('lifecycle_activation_blocked item 1')).toBeTruthy();
});
it('deduplicates refresh/page overlap by kind and id, replacing stale row data', () => {
  expect(mergeInboxRows([row('message'), row('document')], [{ ...row('message'), waiting: false }, row('document', 2)])).toEqual([{ ...row('message'), waiting: false }, row('document'), row('document', 2)]);
});
it('shows a Demo chip on demo inbox rows and marks demo companies in the client picker', async () => {
  mocks.companies = [
    { id: 2, organization_id: 1, name: 'Second client', active: true, payroll_environment: 'live', demo: false } as CompanyListItem,
    { id: 7, organization_id: 1, name: 'Sunset Grill', active: true, payroll_environment: 'live', demo: true } as CompanyListItem,
  ];
  mocks.list.mockResolvedValue({
    data: [
      row('message', 1),
      { ...row('document', 2), company_id: 7, company_name: 'Sunset Grill', demo: true },
    ],
    meta: { next_cursor: null },
  });
  render(<MemoryRouter><ClientInbox /></MemoryRouter>);
  await screen.findByText('document item 2');
  expect(screen.getAllByText('Demo')).toHaveLength(1);
  expect(screen.getByRole('option', { name: 'Sunset Grill · Demo' })).toBeTruthy();
  expect(screen.getByRole('option', { name: 'Second client' })).toBeTruthy();
});
it('shows server-wide counts and only switches company when opening a row', async () => {
  render(<MemoryRouter initialEntries={['/app/client-inbox?kind=message']}><ClientInbox /><Destination /></MemoryRouter>);
  await screen.findByText('message item 1');
  expect(screen.getByText('310')).toBeTruthy();
  expect(screen.getByText('310').closest('p')!.textContent!.startsWith('310 unread')).toBeTruthy();
  expect(mocks.switchCompany).not.toHaveBeenCalled();
  expect(screen.queryByText('Demo')).toBeNull();
  fireEvent.change(screen.getByLabelText('Status'), { target: { value: 'unread' } });
  await waitFor(() => expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'unread' })));
  expect(mocks.switchCompany).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: /message item 1/ }));
  expect(mocks.switchCompany).toHaveBeenCalledWith(2);
  const destination = screen.getByTestId('destination').textContent!;
  expect(destination).toContain('/companies/2/client-messages?');
  expect(new URLSearchParams(destination.split('?')[1]).get('thread_id')).toBe('1');
  expect(new URLSearchParams(destination.split('?')[1]).get('inbox')).toContain('/app/client-inbox?');
});
it('refreshes live work without duplicate rows and drops newly inaccessible companies', async () => {
  mocks.list.mockResolvedValueOnce({ data: [row('message')], meta: { next_cursor: 'next' } });
  render(<MemoryRouter><ClientInbox /></MemoryRouter>);
  await screen.findByText('message item 1');
  mocks.list.mockResolvedValueOnce({ data: [row('message'), row('document')], meta: { next_cursor: null } });
  fireEvent.click(screen.getByRole('button', { name: 'Load more' }));
  await screen.findByText('document item 1');
  expect(screen.getAllByText('message item 1')).toHaveLength(1);
  mocks.list.mockResolvedValueOnce({ data: [], meta: { next_cursor: null } });
  await act(async () => { window.dispatchEvent(new Event('portal-work-changed')); });
  await screen.findByText('You’re caught up. No messages, files or requests are waiting on staff.');
  expect(screen.queryByText('message item 1')).toBeNull();
});

it('refreshes every loaded page atomically and preserves scroll during a live burst', async () => {
  const meta = (next: string | null) => ({ next_cursor: next });
  mocks.list.mockImplementation(({ cursor }) => Promise.resolve(cursor ? { data: [row('document', 2)], meta: meta(null) } : { data: [row('message')], meta: meta('page2') }));
  render(<MemoryRouter initialEntries={['/app/client-inbox?client=2']}><main style={{ overflowY: 'auto' }}><ClientInbox /></main></MemoryRouter>);
  await screen.findByText('message item 1');
  fireEvent.click(screen.getByRole('button', { name: 'Load more' }));
  await screen.findByText('document item 2');
  const main = screen.getByRole('main');
  main.scrollTop = 700;
  fireEvent.scroll(main);
  const before = mocks.list.mock.calls.length;
  mocks.list.mockImplementation(({ cursor }) => Promise.resolve(cursor ? { data: [row('document', 2)], meta: meta(null) } : { data: [row('message', 3), row('message')], meta: meta('fresh-page2') }));
  act(() => { for (let n = 0; n < 5; n++) window.dispatchEvent(new Event('portal-work-changed')); });
  await screen.findByText('message item 3');
  expect(screen.getByText('document item 2')).toBeTruthy();
  expect(screen.getAllByText('message item 1')).toHaveLength(1);
  expect(mocks.list.mock.calls.length - before).toBe(2);
  expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ cursor: 'fresh-page2' }));
  expect(main.scrollTop).toBe(700);
});

it('removes an obsolete pagination cursor after a failed first-page refresh', async () => {
  mocks.list.mockResolvedValueOnce({ data: [row('message')], meta: { next_cursor: 'obsolete' } });
  render(<MemoryRouter initialEntries={['/app/client-inbox?kind=document']}><ClientInbox /></MemoryRouter>);
  await screen.findByText('message item 1');
  mocks.list.mockRejectedValueOnce(new Error('Access changed'));
  fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
  await screen.findByRole('alert');
  expect(screen.queryByRole('button', { name: 'Load more' })).toBeNull();
  expect(screen.queryByText('message item 1')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Retry' }));
  await screen.findByText('message item 1');
  expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ cursor: undefined }));
});

it('stops automatic scroll restoration after a page failure and retries that cursor only on request', async () => {
  let short = false;
  let failPage!: (error: Error) => void;
  mocks.list.mockImplementation(({ cursor }) => {
    if (cursor === 'restore3') return new Promise((_resolve, reject) => { failPage = reject; });
    if (cursor === 'fresh2') return Promise.resolve({ data: [row('message', 4)], meta: { next_cursor: 'restore3' } });
    if (cursor) return Promise.resolve({ data: [row('message', 2)], meta: { next_cursor: 'old3' } });
    return Promise.resolve({ data: [row('message', short ? 3 : 1)], meta: { next_cursor: short ? 'fresh2' : 'old2' } });
  });
  render(<MemoryRouter initialEntries={['/app/client-inbox?client=2&status=all']}><main style={{ overflowY: 'auto' }}><ClientInbox /></main></MemoryRouter>);
  await screen.findByText('message item 1');
  const main = screen.getByRole('main');
  Object.defineProperty(main, 'scrollHeight', { configurable: true, get: () => short ? 500 : 3000 });
  Object.defineProperty(main, 'clientHeight', { configurable: true, value: 500 });
  fireEvent.click(screen.getByRole('button', { name: 'Load more' }));
  await screen.findByText('message item 2');
  main.scrollTop = 1400;
  fireEvent.scroll(main);
  short = true;
  act(() => window.dispatchEvent(new Event('portal-work-changed')));
  await waitFor(() => expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ cursor: 'restore3' })));
  await act(async () => failPage(new Error('Page temporarily unavailable')));
  await screen.findByRole('alert');
  expect(mocks.list).toHaveBeenCalledTimes(5);
  expect(screen.getByText('message item 3')).toBeTruthy();
  expect((screen.getByRole('button', { name: 'Load more' }) as HTMLButtonElement).disabled).toBe(false);
  fireEvent.click(screen.getByRole('button', { name: 'Retry' }));
  expect(mocks.list).toHaveBeenCalledTimes(6);
  expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ cursor: 'restore3' }));
});

it('opens pay-period submissions on the period page for that client', async () => {
  mocks.list.mockResolvedValue({ data: [{ ...row('payroll_submission', 7), title: 'Payroll Nov 2–15, 2026' }], meta: { next_cursor: null } });
  render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);
  const button = await screen.findByRole('button', { name: /Payroll Nov 2–15, 2026/ });
  expect(button.textContent).toContain('Second client · Pay period files');
  fireEvent.click(button);
  expect(mocks.switchCompany).toHaveBeenCalledWith(2);
  const destination = screen.getByTestId('destination').textContent!;
  expect(destination.split('?')[0]).toBe('/companies/2/payroll-submissions/7');
  expect(new URLSearchParams(destination.split('?')[1]).get('inbox')).toBe('/app/client-inbox');
});

it('opens payroll review decisions on the company-scoped pay-run work view with return_to pointing back to the filtered inbox', async () => {
  mocks.list.mockResolvedValue({
    data: [{
      ...row('payroll_review', 19),
      pay_period_id: 44,
      title: 'Payroll approved · Nov 1–14, 2026',
      state: 'approved',
      state_label: 'Approved — ready to commit',
      unread: false,
    }],
    meta: { next_cursor: null },
  });
  render(<MemoryRouter initialEntries={['/app/client-inbox?kind=payroll_review&status=waiting']}><ClientInbox /><Destination /></MemoryRouter>);
  const button = await screen.findByRole('button', { name: /Payroll approved · Nov 1–14, 2026/ });
  expect(button.textContent).toContain('Second client · Payroll review');
  expect(button.textContent).toContain('Approved — ready to commit');
  fireEvent.click(button);
  expect(mocks.switchCompany).toHaveBeenCalledWith(2);
  const destination = screen.getByTestId('destination').textContent!;
  expect(destination.split('?')[0]).toBe('/companies/2/pay-runs/44/work');
  expect(new URLSearchParams(destination.split('?')[1]).get('return_to')).toBe('/app/client-inbox?kind=payroll_review&status=waiting');
});

it('clearly labels practice work before opening it', async () => {
  mocks.list.mockResolvedValue({ data: [{ ...row('message'), practice_copy: true }], meta: { next_cursor: null } });
  render(<MemoryRouter><ClientInbox /></MemoryRouter>);
  expect(await screen.findByText('Second client · Practice copy · Message')).toBeTruthy();
});

it('offers only ready open practice copies and sends the selected company id', async () => {
  const practice = { id: 3, organization_id: 1, name: 'Ready sandbox', active: true,
    payroll_environment: 'migration_rehearsal', test_workspace: true, test_workspace_purpose: 'sandbox',
    migration_rehearsal_status: 'ready' } as CompanyListItem;
  mocks.companies.push(practice,
    { ...practice, id: 4, name: 'Archived sandbox', test_workspace_archived_at: '2026-11-12' },
    { ...practice, id: 5, name: 'Expired sandbox', test_workspace_expired: true },
    { ...practice, id: 6, name: 'Inactive sandbox', active: false },
    { ...practice, id: 7, name: 'Pending sandbox', migration_rehearsal_status: 'pending' },
    { ...practice, id: 8, name: 'Sealed sandbox', test_workspace_sealed_at: '2026-11-12' });
  render(<MemoryRouter><ClientInbox /></MemoryRouter>);
  await screen.findByText('message item 1');
  expect(screen.getByRole('option', { name: 'Ready sandbox · Practice copy' })).toBeTruthy();
  for (const name of ['Archived', 'Expired', 'Inactive', 'Pending', 'Sealed']) {
    expect(screen.queryByRole('option', { name: new RegExp(name) })).toBeNull();
  }
  fireEvent.change(screen.getByLabelText('Client'), { target: { value: '3' } });
  await waitFor(() => expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ company_id: 3 })));
});

it('includes a demo company in the client filter dropdown', async () => {
  mocks.companies.push({
    id: 9, organization_id: 1, name: 'Harbor Finch Kitchen', active: true,
    payroll_environment: 'live', test_workspace: false, demo: true,
  } as CompanyListItem);
  render(<MemoryRouter><ClientInbox /></MemoryRouter>);
  await screen.findByText('message item 1');
  expect(screen.getByRole('option', { name: 'Harbor Finch Kitchen · Demo' })).toBeTruthy();
});

it.each([
  ['employee_verification', '/companies/2/verifications', 'item_id'],
  ['lifecycle_activation_blocked', '/companies/2/operating-profile', null],
] as const)('opens an inbox %s entry in its company and preserves the inbox return', async (kind, path, itemParameter) => {
  mocks.list.mockResolvedValue({ data: [row(kind, 45)], meta: { next_cursor: null } });
  mocks.counts.mockResolvedValue({ data: { waiting_count: 1, pending_verifications: 1 } });
  render(<MemoryRouter initialEntries={['/app/client-inbox?status=waiting']}><ClientInbox /><Destination /></MemoryRouter>);
  expect(await screen.findByText(/1 employee update to check/)).toBeTruthy();
  fireEvent.click(await screen.findByRole('button', { name: new RegExp(`${kind} item 45`) }));
  expect(mocks.switchCompany).toHaveBeenCalledWith(2);
  const [destination, query] = screen.getByTestId('destination').textContent!.split('?');
  expect(destination).toBe(path);
  const params = new URLSearchParams(query);
  if (itemParameter) expect(params.get(itemParameter)).toBe('45');
  expect(params.get('inbox')).toBe('/app/client-inbox?status=waiting');
});

it('hides HR tasks and normalizes ?kind=hr_task out of the URL when no live non-demo client has hr.checklists on', async () => {
  mocks.companies.push({
    id: 7, organization_id: 1, name: 'Sunset Grill', active: true,
    payroll_environment: 'live', demo: true, hr_checklists_enabled: true,
  } as CompanyListItem);
  render(<MemoryRouter initialEntries={['/app/client-inbox?kind=hr_task&owner=client']}><ClientInbox /><Destination /></MemoryRouter>);
  await screen.findByText('message item 1');
  expect(mocks.hrTasks).not.toHaveBeenCalled();
  expect(mocks.list).not.toHaveBeenCalledWith(expect.objectContaining({ kind: 'hr_task' }));
  expect(screen.queryByRole('tab', { name: 'HR tasks' })).toBeNull();
  expect(screen.queryByRole('option', { name: 'HR tasks' })).toBeNull();
  expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox');
});

it('shows the grouped HR task queue with separate counts, filters, pagination merging, and opens employee pay-setup', async () => {
  mocks.companies = [
    { id: 2, organization_id: 1, name: 'Alpha Pacific Foods', active: true, payroll_environment: 'live', demo: false, hr_checklists_enabled: true } as CompanyListItem,
    { id: 3, organization_id: 1, name: 'Bravo Marine Supply', active: true, payroll_environment: 'live', demo: false, hr_checklists_enabled: true } as CompanyListItem,
    { id: 4, organization_id: 1, name: 'Off Client', active: true, payroll_environment: 'live', demo: false } as CompanyListItem,
    { id: 7, organization_id: 1, name: 'Sunset Grill', active: true, payroll_environment: 'live', demo: true, hr_checklists_enabled: true } as CompanyListItem,
  ];
  const task1 = {
    id: 101, company_id: 2, company_name: 'Alpha Pacific Foods', employee_id: 55, employee_name: 'Elena Santos',
    task_key: 'i9_section_2', label: 'Record paper I-9 Section 2', lifecycle_kind: 'onboarding' as const,
    owner_party: 'client' as const, owner_label: 'Waiting on client', due_on: '2026-12-02',
    due_basis: 'Paper I-9 Section 2 internal target', due_date_label: 'Section 2 internal target', due_bucket: 'overdue' as const, due_label: 'Overdue',
    updated_at: '2026-12-01T10:00:00Z',
  };
  const task2 = {
    id: 102, company_id: 2, company_name: 'Alpha Pacific Foods', employee_id: 56, employee_name: 'David Borja',
    task_key: 'client_portal_access', label: 'Review client portal access', lifecycle_kind: 'offboarding' as const,
    owner_party: 'cornerstone' as const, owner_label: 'Cornerstone', due_on: '2026-12-06',
    due_basis: null, due_date_label: 'Due', due_bucket: 'due_this_week' as const, due_label: 'Due in the next 7 days',
    updated_at: '2026-12-01T12:00:00Z',
  };
  mocks.hrTasks.mockImplementation(({ cursor }) => Promise.resolve(cursor ? {
    data: [task2],
    groups: [{ company_id: 2, company_name: 'Alpha Pacific Foods', overdue_count: 1, due_this_week_count: 1, waiting_on_client_count: 1, tasks: [task2] }],
    meta: { next_cursor: null, per_page: 1, as_of: '2026-12-04' },
  } : {
    data: [task1],
    groups: [{ company_id: 2, company_name: 'Alpha Pacific Foods', overdue_count: 1, due_this_week_count: 1, waiting_on_client_count: 1, tasks: [task1] }],
    counts: { overdue: 1, due_this_week: 1, waiting_on_client: 1 },
    meta: { next_cursor: 'page-2', per_page: 1, as_of: '2026-12-04' },
  }));

  render(<MemoryRouter initialEntries={['/app/client-inbox?kind=hr_task']}><ClientInbox /><Destination /></MemoryRouter>);
  await screen.findByText('Record paper I-9 Section 2');
  expect(screen.getByRole('tab', { name: 'HR tasks', selected: true })).toBeTruthy();
  expect(screen.getByRole('button', { name: /1 Overdue/i })).toBeTruthy();
  expect.soft(screen.queryByRole('button', { name: /1 Due in the next 7 days/i })).not.toBeNull();
  expect.soft(screen.queryByText('Section 2 internal target Dec 2, 2026')).not.toBeNull();
  expect(screen.getByRole('button', { name: /1 Waiting on client/i })).toBeTruthy();
  // Client dropdown in HR queue only lists live non-demo hr_checklists_enabled clients.
  expect(screen.getByRole('option', { name: 'Alpha Pacific Foods' })).toBeTruthy();
  expect(screen.getByRole('option', { name: 'Bravo Marine Supply' })).toBeTruthy();
  expect(screen.queryByRole('option', { name: 'Off Client' })).toBeNull();
  expect(screen.queryByRole('option', { name: /Sunset Grill/ })).toBeNull();

  // Load more merges into the existing client group without duplicating the client header.
  fireEvent.click(screen.getByRole('button', { name: 'Load more' }));
  await screen.findByText('Review client portal access');
  expect(screen.getAllByRole('heading', { name: 'Alpha Pacific Foods' })).toHaveLength(1);
  expect.soft(screen.queryByRole('button', { name: /1 Overdue/i })).not.toBeNull();
  expect(mocks.hrTasks).toHaveBeenCalledTimes(2);

  await act(async () => {
    window.dispatchEvent(new Event('portal-work-changed'));
    await new Promise(resolve => setTimeout(resolve, 150));
  });
  expect(mocks.hrTasks).toHaveBeenCalledTimes(2);
  expect(screen.getByText('Review client portal access')).toBeTruthy();

  fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
  await waitFor(() => expect(mocks.hrTasks).toHaveBeenCalledTimes(3));
  expect(mocks.hrTasks).toHaveBeenLastCalledWith(expect.objectContaining({ cursor: undefined }));
  await waitFor(() => expect(screen.queryByText('Review client portal access')).toBeNull());

  // Filter by owner party passes owner_party to the API.
  fireEvent.change(screen.getByLabelText('Owner'), { target: { value: 'client' } });
  await waitFor(() => expect(mocks.hrTasks).toHaveBeenLastCalledWith(expect.objectContaining({ owner_party: 'client' })));

  // Clicking a task row switches company and navigates to the employee pay-setup tab.
  fireEvent.click(screen.getByRole('button', { name: /Record paper I-9 Section 2/ }));
  expect(mocks.switchCompany).toHaveBeenCalledWith(2);
  const [destination, query] = screen.getByTestId('destination').textContent!.split('?');
  expect(destination).toBe('/companies/2/employees/55/pay-setup');
  expect(new URLSearchParams(query).get('return_to')).toBe('/app/client-inbox?kind=hr_task&owner=client');
});

it('names the signed-in person’s own firm as the HR task owner, in the filter and on each row, while another firm’s client is selected', async () => {
  mocks.user = { id: 1, organization_id: 1, organization_name: 'Tasa Bookkeeping' };
  mocks.activeOrganizationName = 'Other Firm';
  mocks.companies = [{ id: 2, organization_id: 1, name: 'Alpha Pacific Foods', active: true, payroll_environment: 'live', demo: false, hr_checklists_enabled: true } as CompanyListItem];
  const task = {
    id: 102, company_id: 2, company_name: 'Alpha Pacific Foods', employee_id: 56, employee_name: 'David Borja',
    task_key: 'client_portal_access', label: 'Review client portal access', lifecycle_kind: 'offboarding' as const,
    owner_party: 'cornerstone' as const, owner_label: 'Cornerstone', due_on: '2026-12-06',
    due_basis: null, due_date_label: 'Due', due_bucket: 'due_this_week' as const, due_label: 'Due in the next 7 days',
    updated_at: '2026-12-01T12:00:00Z',
  };
  mocks.hrTasks.mockResolvedValue({
    data: [task], groups: [{ company_id: 2, company_name: 'Alpha Pacific Foods', overdue_count: 0, due_this_week_count: 1, waiting_on_client_count: 0, tasks: [task] }],
    counts: { overdue: 0, due_this_week: 1, waiting_on_client: 0 }, meta: { next_cursor: null, per_page: 25, as_of: '2026-12-04' },
  });
  render(<MemoryRouter initialEntries={['/app/client-inbox?kind=hr_task']}><ClientInbox /></MemoryRouter>);
  const row = (await screen.findByText('Review client portal access')).closest('button') as HTMLElement;
  expect(within(row).getByText('Tasa Bookkeeping')).toBeTruthy();
  const owner = screen.getByLabelText('Owner') as HTMLSelectElement;
  expect([...owner.options].find(option => option.value === 'cornerstone')?.text).toBe('Tasa Bookkeeping');
  expect(screen.queryByText(/Cornerstone|Other Firm/)).toBeNull();
});

it('shows HR counts and opens hr_task rows from the mixed All inbox view', async () => {
  mocks.companies = [{ id: 2, organization_id: 1, name: 'Alpha Pacific Foods', active: true, payroll_environment: 'live', demo: false, hr_checklists_enabled: true } as CompanyListItem];
  mocks.list.mockResolvedValue({
    data: [{
      ...row('hr_task', 88),
      company_name: 'Alpha Pacific Foods',
      title: 'Record paper I-9 Section 2 — Elena Santos',
      sender_name: null,
      employee_id: 55,
      employee_name: 'Elena Santos',
      owner_party: 'client',
      waiting: false,
      task_key: 'i9_section_2',
      due_on: '2026-12-02',
      due_basis: 'Paper I-9 Section 2 internal target',
      due_date_label: 'Section 2 internal target',
      due_bucket: 'overdue',
      state: 'overdue',
      state_label: 'Overdue · Waiting on client',
      unread: false,
    }],
    meta: { next_cursor: null },
  });
  mocks.counts.mockResolvedValue({
    data: {
      unread_count: 0, waiting_count: 0, unread_messages: 0, unread_documents: 0, pending_changes: 0,
      hr_tasks_overdue: 1, hr_tasks_due_this_week: 2, hr_tasks_waiting_on_client: 3,
    },
  });
  render(<MemoryRouter initialEntries={['/app/client-inbox?status=all']}><ClientInbox /><Destination /></MemoryRouter>);
  const button = await screen.findByRole('button', { name: /Record paper I-9 Section 2 — Elena Santos/ });
  expect.soft(screen.queryByText(/1 HR task overdue · 2 HR tasks due in the next 7 days · 3 HR tasks waiting on a client/)).not.toBeNull();
  expect(button.textContent).toContain('Alpha Pacific Foods · HR task');
  expect(button.textContent).toContain('Overdue · Waiting on client · Section 2 internal target Dec 2, 2026');
  fireEvent.click(button);
  expect(mocks.switchCompany).toHaveBeenCalledWith(2);
  const [destination, query] = screen.getByTestId('destination').textContent!.split('?');
  expect(destination).toBe('/companies/2/employees/55/pay-setup');
  expect(new URLSearchParams(query).get('return_to')).toBe('/app/client-inbox?status=all');
});

it.each([
  { deepLink: false, excludedId: 3 },
  { deepLink: true, excludedId: 4 },
])('clears unsupported HR client $excludedId (deep link: $deepLink)', async ({ deepLink, excludedId }) => {
  mocks.companies[0].hr_checklists_enabled = true;
  mocks.companies.push(
    { ...mocks.companies[0], id: 3, name: 'Switched-off Client', hr_checklists_enabled: false },
    { ...mocks.companies[0], id: 4, name: 'Practice Client', hr_checklists_enabled: false,
      payroll_environment: 'migration_rehearsal', test_workspace_purpose: 'sandbox', migration_rehearsal_status: 'ready' },
  );
  const kind = deepLink ? '&kind=hr_task' : '';
  render(<MemoryRouter initialEntries={[`/app/client-inbox?client=${excludedId}${kind}`]}><ClientInbox /><Destination /></MemoryRouter>);
  if (!deepLink) fireEvent.click(screen.getByRole('tab', { name: 'HR tasks' }));
  await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?kind=hr_task'));
  expect((screen.getByLabelText('Client') as HTMLSelectElement).value).toBe('');
  expect(mocks.hrTasks).toHaveBeenCalledWith(expect.objectContaining({ company_id: undefined }));
  expect(mocks.hrTasks).not.toHaveBeenCalledWith(expect.objectContaining({ company_id: excludedId }));
});

it('opens the full count card result set and keeps the selected client', async () => {
  mocks.companies[0].hr_checklists_enabled = true;
  const task = {
    id: 33, company_id: 2, company_name: 'Second client', employee_id: 55, employee_name: 'Sample Worker',
    task_key: 'onboarding_paperwork', label: 'Review overdue paperwork', lifecycle_kind: 'onboarding',
    owner_party: 'client', owner_label: 'Waiting on client', due_on: '2026-12-02', due_basis: null,
    due_date_label: 'Due', due_bucket: 'overdue', due_label: 'Overdue', updated_at: '2026-12-01T10:00:00Z',
  };
  mocks.hrTasks.mockImplementation(({ due }) => {
    const tasks = due === 'due_this_week' ? [] : [task];
    return Promise.resolve({
      data: tasks,
      groups: tasks.length ? [{ company_id: 2, company_name: 'Second client', overdue_count: 1,
        due_this_week_count: 0, waiting_on_client_count: 1, tasks }] : [],
      counts: { overdue: 1, due_this_week: 0, waiting_on_client: 1 },
      meta: { next_cursor: null, per_page: 25, as_of: '2026-12-04' },
    });
  });
  render(<MemoryRouter initialEntries={['/app/client-inbox?kind=hr_task&client=2&due=due_this_week']}><ClientInbox /><Destination /></MemoryRouter>);

  const waitingCard = await screen.findByRole('button', { name: /1 Waiting on client/i });
  expect(screen.queryByText(task.label)).toBeNull();
  fireEvent.click(waitingCard);
  await screen.findByText(task.label);
  await waitFor(() => expect(mocks.hrTasks).toHaveBeenLastCalledWith(
    expect.objectContaining({ company_id: 2, due: undefined, owner_party: 'client' }),
  ));

  fireEvent.click(screen.getByRole('button', { name: /1 Overdue/i }));
  await waitFor(() => expect(mocks.hrTasks).toHaveBeenLastCalledWith(
    expect.objectContaining({ company_id: 2, due: 'overdue', owner_party: undefined }),
  ));
});

describe('Payroll runs tab (C-03)', () => {
  const boardRow: RunBoardRow = {
    key: 'pay_period:11', company_id: 2, company_name: 'Second client', is_demo: false, source: 'pay_period',
    pay_period_id: 11, pay_period_status: 'calculated', correction_run: false, submission_period_id: 21, submission_status: 'submitted',
    start_date: '2026-11-15', end_date: '2026-11-28', period_label: 'Nov 15 – Nov 28, 2026', files_open: true,
    files_due_on: '2026-11-30', approval_due_on: '2026-12-02', pay_date: '2026-12-04', files_due_overridden: false,
    approval_due_overridden: false, warnings: [], stage: 'draft', next_owner: 'cornerstone', portal_files_enabled: true,
    staff_contact: null, blockers: [], overdue: false, tax_deposits: { active: false },
    links: { primary: '/companies/2/pay-runs/11/work', pay_period: '/companies/2/pay-runs/11/work', submission_period: '/companies/2/payroll-submissions/21' },
  };

  beforeEach(() => {
    mocks.runBoard.mockResolvedValue({
      enabled: true, data: [boardRow],
      summary: { total_active_runs: 1, overdue_count: 0, awaiting_files_count: 0, changes_requested_count: 0, draft_count: 1,
        awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 0, blocked_count: 0, unassigned_count: 1 },
      meta: { as_of: '2026-12-07', enabled_company_count: 1, live_company_count: 1, demo_run_count: 0 },
    });
  });

  it('stays hidden and strips ?view=runs when no accessible client has payroll.firm_ops on', async () => {
    render(<MemoryRouter initialEntries={['/app/client-inbox?view=runs&stage=draft']}><ClientInbox /><Destination /></MemoryRouter>);
    await screen.findByText('message item 1');
    expect(screen.queryByRole('tab', { name: 'Payroll runs' })).toBeNull();
    expect(screen.queryByRole('tablist')).toBeNull();
    expect(mocks.runBoard).not.toHaveBeenCalled();
    expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox');
  });

  it('shows the tab when a client has payroll.firm_ops on and opens a run with a return link', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);
    await screen.findByText('message item 1');
    fireEvent.click(screen.getByRole('tab', { name: 'Payroll runs' }));
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?view=runs'));
    expect(screen.getByRole('tab', { name: 'Payroll runs', selected: true })).toBeTruthy();
    const table = await screen.findByRole('table');
    fireEvent.click(within(table).getByRole('button', { name: /Open Second client/ }));
    expect(mocks.switchCompany).toHaveBeenCalledWith(2);
    const [path, query] = screen.getByTestId('destination').textContent!.split('?');
    expect(path).toBe('/companies/2/pay-runs/11/work');
    expect(new URLSearchParams(query).get('return_to')).toBe('/app/client-inbox?view=runs');
  });

  it('strips a ?client= that does not have payroll.firm_ops on instead of trapping the filter', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    mocks.companies.push({ id: 9, organization_id: 1, name: 'Switch Off Client', active: true, payroll_environment: 'live' } as CompanyListItem);
    render(<MemoryRouter initialEntries={['/app/client-inbox?view=runs&client=9&stage=draft']}><ClientInbox /><Destination /></MemoryRouter>);
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?view=runs&stage=draft'));
    await screen.findByRole('table');
    expect((screen.getByLabelText('Client') as HTMLSelectElement).value).toBe('');
    expect(screen.queryByRole('option', { name: 'Switch Off Client' })).toBeNull();
  });

  it('drops a non-firm-ops client when switching to Payroll runs and clears owner when leaving for HR tasks', async () => {
    Object.assign(mocks.companies[0], { firm_ops_enabled: true, hr_checklists_enabled: true });
    mocks.companies.push({ id: 9, organization_id: 1, name: 'Switch Off Client', active: true, payroll_environment: 'live' } as CompanyListItem);
    render(<MemoryRouter initialEntries={['/app/client-inbox?client=9']}><ClientInbox /><Destination /></MemoryRouter>);
    await screen.findByText('message item 1');
    const tablist = screen.getByRole('tablist', { name: 'Inbox views' });
    expect(tablist.hasAttribute('data-scroll-row')).toBe(true);
    expect(tablist.className).toContain('flex-nowrap');
    expect(tablist.className).toContain('overflow-x-auto');
    within(tablist).getAllByRole('tab').forEach(tab => expect(tab.className).toContain('shrink-0 whitespace-nowrap'));

    fireEvent.click(screen.getByRole('tab', { name: 'Payroll runs' }));
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?view=runs'));
    await screen.findByRole('table');
    fireEvent.change(screen.getByLabelText('Next owner'), { target: { value: 'client' } });
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?view=runs&owner=client'));
    fireEvent.click(screen.getByRole('tab', { name: 'HR tasks' }));
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?kind=hr_task'));
    expect(mocks.hrTasks).toHaveBeenLastCalledWith(expect.objectContaining({ owner_party: undefined }));
  });

  it('keeps run board filters in the URL and returns to All inbox cleanly', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    render(<MemoryRouter initialEntries={['/app/client-inbox?view=runs&stage=draft']}><ClientInbox /><Destination /></MemoryRouter>);
    await screen.findByRole('table');
    expect((screen.getByLabelText('Stage') as HTMLSelectElement).value).toBe('draft');
    fireEvent.change(screen.getByLabelText('Next owner'), { target: { value: 'cornerstone' } });
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?view=runs&stage=draft&owner=cornerstone'));
    fireEvent.click(screen.getByRole('tab', { name: 'All inbox' }));
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox'));
    await screen.findByText('message item 1');
  });

  it('counts payroll work on the first tab and never says it is caught up while files are missing', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    mocks.list.mockResolvedValue({ data: [], meta: { next_cursor: null } });
    mocks.counts.mockResolvedValue({ data: { unread_count: 0, unread_messages: 0, unread_documents: 0, waiting_count: 1, pending_changes: 0,
      w4_forms_waiting: 1 }, w4_forms_waiting_by_company: [{ company_id: 2, company_name: 'Second client', count: 1 }] });
    mocks.runBoard.mockResolvedValue({
      enabled: true,
      data: [
        { ...boardRow, key: 'pay_period:11', stage: 'awaiting_files', next_owner: 'client', files_open: true, overdue: true,
          blockers: [{ kind: 'files_overdue', label: 'Payroll files are overdue', severity: 'danger', overdue: true, due_on: '2026-11-30' }] },
        { ...boardRow, key: 'cycle:2:later', pay_period_id: null, stage: 'awaiting_files', next_owner: 'client', files_open: false,
          pay_date: '2099-01-15', files_due_on: '2099-01-11', approval_due_on: '2099-01-13' },
      ],
      summary: { total_active_runs: 2, overdue_count: 1, awaiting_files_count: 2, awaiting_files_now_count: 1, awaiting_files_later_count: 1,
        changes_requested_count: 0, draft_count: 0, awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 2, blocked_count: 1, unassigned_count: 2 },
      meta: { as_of: '2026-12-07', enabled_company_count: 1, live_company_count: 1, demo_run_count: 0 },
    });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);
    expect(await screen.findByRole('button', { name: '1 payroll run is late' })).toBeTruthy();
    expect(screen.getByText('1 client still to send files for later paydays.')).toBeTruthy();
    expect(await screen.findByText('You’re caught up. No messages, files or requests are waiting on staff.')).toBeTruthy();
    expect(screen.queryByText(/All caught up/)).toBeNull();
    expect(screen.getByText('1 W-4 form waits for staff review')).toBeTruthy();
    expect(screen.getByText('Inbox item waiting on staff').textContent).toMatch(/^1 Inbox item.*1 W-4 to review/);
    expect(screen.queryByTestId('inbox-coverage-note')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: '1 client hasn’t sent files for this payday' }));
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?view=runs&stage=awaiting_files_now'));
    const table = await screen.findByRole('table');
    expect(within(table).getAllByTestId('run-board-row')).toHaveLength(1);
    expect(within(table).getByText('Late')).toBeTruthy();
  });

  it('opens a client’s W-4 reviews from the first tab', async () => {
    mocks.counts.mockResolvedValue({ data: { unread_count: 0, unread_messages: 0, unread_documents: 0, waiting_count: 2, pending_changes: 0,
      w4_forms_waiting: 2 }, w4_forms_waiting_by_company: [{ company_id: 2, company_name: 'Second client', count: 2 }] });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'Second client: 2' }));
    expect(mocks.switchCompany).toHaveBeenCalledWith(2);
    expect(screen.getByTestId('destination').textContent).toBe('/companies/2/employees/w4-reviews');
  });

  it.each([ [ '', true ], [ '?kind=message', false ] ])('names W-4s in the total only when it counts every kind (%s)', async (search, named) => {
    mocks.counts.mockResolvedValue({ data: { unread_count: 0, unread_messages: 0, unread_documents: 0, waiting_count: named ? 2 : 0, pending_changes: 0,
      w4_forms_waiting: 2 }, w4_forms_waiting_by_company: [{ company_id: 2, company_name: 'Second client', count: 2 }] });
    render(<MemoryRouter initialEntries={[`/app/client-inbox${search}`]}><ClientInbox /></MemoryRouter>);
    const total = await screen.findByText('Inbox items waiting on staff');
    await waitFor(() => expect(total.textContent).toMatch(named ? /^2 Inbox items/ : /^0 Inbox items/));
    expect(total.textContent?.includes('2 W-4s to review')).toBe(named);
  });

  it('says plainly what the Inbox covers for clients without the firm payroll tools', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    mocks.companies.push({ id: 9, organization_id: 1, name: 'Switch Off Client', active: true, payroll_environment: 'live' } as CompanyListItem);
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    const note = await screen.findByTestId('inbox-coverage-note');
    expect(note.textContent).toContain('Paydays and missing files don’t show here for Switch Off Client yet. Check each client’s Pay periods');
    expect(note.textContent).not.toContain('Second client');
  });

  it('says what it covers when no client has the firm payroll tools, without loading the run board', async () => {
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    const note = await screen.findByTestId('inbox-coverage-note');
    expect(note.textContent).toMatch(/^Paydays and missing files don’t show here for your clients yet\./);
    expect(mocks.runBoard).not.toHaveBeenCalled();
  });

  it('never says no payroll is due when only a demo client has the tools, and counts the demo, marked, once it is picked', async () => {
    mocks.companies.push({ id: 5, organization_id: 1, name: 'Demo Bistro', active: true, payroll_environment: 'live', demo: true, firm_ops_enabled: true } as CompanyListItem);
    mocks.list.mockResolvedValue({ data: [], meta: { next_cursor: null } });
    mocks.runBoard.mockResolvedValue({
      enabled: true,
      data: [{ ...boardRow, key: 'pay_period:51', company_id: 5, company_name: 'Demo Bistro', is_demo: true, overdue: true,
        blockers: [{ kind: 'pay_date_passed', label: 'Pay date passed', severity: 'danger', overdue: true, due_on: '2026-12-04' }] },
      { ...boardRow, key: 'cycle:5:later', company_id: 5, company_name: 'Demo Bistro', is_demo: true, pay_period_id: null, stage: 'awaiting_files',
        next_owner: 'client', files_open: false, pay_date: '2099-01-15' }],
      summary: { total_active_runs: 2, overdue_count: 1, awaiting_files_count: 1, changes_requested_count: 0, draft_count: 1,
        awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 0, blocked_count: 1, unassigned_count: 1 },
      meta: { as_of: '2026-12-07', enabled_company_count: 1, live_company_count: 0, demo_run_count: 1 },
    });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    const note = await screen.findByTestId('inbox-coverage-note');
    expect(note.textContent).toMatch(/^Paydays and missing files don’t show here for your clients yet\./);
    expect(screen.queryByText(/No regular payroll is late or due/)).toBeNull();
    expect(screen.queryByRole('button', { name: /payroll run is late/ })).toBeNull();

    fireEvent.change(screen.getByLabelText('Client'), { target: { value: '5' } });
    expect(await screen.findByRole('button', { name: 'Demo: 1 payroll run is late' })).toBeTruthy();
    expect(screen.getByText('Demo: 1 client still to send files for later paydays.')).toBeTruthy();
    expect(screen.getByTestId('inbox-demo-note').textContent).toContain('Demo Bistro is a demo client, so these numbers are made up');
    expect(screen.queryByTestId('inbox-coverage-note')).toBeNull();
  });

  it('never says no payroll is due when the server reports no client with the tools', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    const none = { total_active_runs: 0, overdue_count: 0, awaiting_files_count: 0, changes_requested_count: 0, draft_count: 0,
      awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 0, blocked_count: 0, unassigned_count: 0 };
    mocks.runBoard.mockResolvedValue({ enabled: false, data: [], summary: none,
      meta: { as_of: '2026-12-07', enabled_company_count: 0, live_company_count: 0, demo_run_count: 0 } });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    expect(await screen.findByText('Payroll runs aren’t on for your clients right now, so paydays and missing files don’t show here.')).toBeTruthy();
    expect(screen.queryByText(/No regular payroll is late or due/)).toBeNull();
  });

  it('says only regular payrolls are counted when nothing is late or due, and where extra payrolls are', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    mocks.list.mockResolvedValue({ data: [], meta: { next_cursor: null } });
    const none = { total_active_runs: 0, overdue_count: 0, awaiting_files_count: 0, changes_requested_count: 0, draft_count: 0,
      awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 0, blocked_count: 0, unassigned_count: 0 };
    mocks.runBoard.mockResolvedValue({ enabled: true, data: [], summary: none,
      meta: { as_of: '2026-12-07', enabled_company_count: 1, live_company_count: 1, demo_run_count: 0 } });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    expect(await screen.findByText('No regular payroll is late or due in the next 7 days. Bonus and other extra payrolls are in each client’s Pay periods.')).toBeTruthy();
    expect(screen.queryByText(/No payroll is late or due/)).toBeNull();
  });

  it('opens exactly the payrolls it counts as due, and Open Payroll runs stays unfiltered', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    mocks.list.mockResolvedValue({ data: [], meta: { next_cursor: null } });
    mocks.runBoard.mockResolvedValue({
      enabled: true,
      data: [
        { ...boardRow, key: 'pay_period:11', pay_date: '2026-12-10' },
        { ...boardRow, key: 'pay_period:12', pay_period_id: 12, start_date: '2026-12-13', end_date: '2026-12-26', period_label: 'Dec 13 – Dec 26, 2026', pay_date: '2027-01-01' },
        { ...boardRow, key: 'pay_period:13', pay_period_id: 13, start_date: '2026-11-01', end_date: '2026-11-14', period_label: 'Nov 1 – Nov 14, 2026', pay_date: '2026-12-09',
          stage: 'payroll_checks_pending', fulfillment: { progress: { done: 1, applicable: 3, label: '1 of 3', complete: false, open_step_count: 2, open_item_count: 0 }, active_step: null, earliest_due_on: null } },
      ],
      summary: { total_active_runs: 3, overdue_count: 0, awaiting_files_count: 0, changes_requested_count: 0, draft_count: 2,
        awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 0, blocked_count: 0, unassigned_count: 2, fulfillment_count: 1 },
      meta: { as_of: '2026-12-07', enabled_company_count: 1, live_company_count: 1, demo_run_count: 0 },
    });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: '1 payroll is due by Dec 14, 2026' }));
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?view=runs&stage=due_soon'));
    const table = await screen.findByRole('table');
    expect(within(table).getAllByTestId('run-board-row')).toHaveLength(1);
    expect(within(table).getByText(/Nov 15 – Nov 28, 2026/)).toBeTruthy();
    expect((screen.getByLabelText('Stage') as HTMLSelectElement).value).toBe('due_soon');
  });

  it('opens Payroll runs with no filter from its own button', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'Open Payroll runs' }));
    await waitFor(() => expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?view=runs'));
  });

  it('counts clients, not payrolls, still to send files, and leaves out clients who send files another way', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    mocks.companies.push({ id: 3, organization_id: 1, name: 'Paper Files Client', active: true, payroll_environment: 'live', firm_ops_enabled: true } as CompanyListItem);
    const waiting = { ...boardRow, stage: 'awaiting_files' as const, next_owner: 'client' as const, files_open: true, pay_date: '2099-01-15' };
    mocks.runBoard.mockResolvedValue({
      enabled: true,
      data: [
        { ...waiting, key: 'pay_period:11' },
        { ...waiting, key: 'pay_period:12', pay_period_id: 12, start_date: '2026-11-29', end_date: '2026-12-05' },
        { ...waiting, key: 'pay_period:31', pay_period_id: 31, company_id: 3, company_name: 'Paper Files Client', portal_files_enabled: false, next_owner: 'cornerstone' as const },
      ],
      summary: { total_active_runs: 3, overdue_count: 0, awaiting_files_count: 3, changes_requested_count: 0, draft_count: 0,
        awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 2, blocked_count: 0, unassigned_count: 3 },
      meta: { as_of: '2026-12-07', enabled_company_count: 2, live_company_count: 2, demo_run_count: 0 },
    });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    expect(await screen.findByRole('button', { name: '1 client hasn’t sent files for this payday' })).toBeTruthy();
  });

  it('says when the W-4 count is still loading or didn’t load, and clears the last client’s count when the filter changes', async () => {
    mocks.companies.push({ id: 9, organization_id: 1, name: 'Switch Off Client', active: true, payroll_environment: 'live' } as CompanyListItem);
    const w4Counts = (companyId: number, name: string) => ({ data: { unread_count: 0, unread_messages: 0, unread_documents: 0, waiting_count: 1, pending_changes: 0,
      w4_forms_waiting: 1 }, w4_forms_waiting_by_company: [{ company_id: companyId, company_name: name, count: 1 }] });
    mocks.counts.mockResolvedValueOnce(w4Counts(2, 'Second client'));
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    expect(await screen.findByRole('button', { name: 'Second client: 1' })).toBeTruthy();

    let resolveCounts!: (value: unknown) => void;
    mocks.counts.mockImplementationOnce(() => new Promise(resolve => { resolveCounts = resolve; }));
    fireEvent.change(screen.getByLabelText('Client'), { target: { value: '9' } });
    expect(await screen.findByText('Checking for W-4 forms waiting for review…')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Second client: 1' })).toBeNull();
    await act(async () => { resolveCounts(w4Counts(9, 'Switch Off Client')); });
    expect(await screen.findByRole('button', { name: 'Switch Off Client: 1' })).toBeTruthy();

    mocks.counts.mockRejectedValueOnce(new Error('Could not load counts'));
    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    expect(await screen.findByText('W-4 forms waiting for review didn’t load. Use Refresh to try again.')).toBeTruthy();
    expect(screen.getByText('Counts didn’t load')).toBeTruthy();
    expect(screen.queryByText('Loading counts')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Switch Off Client: 1' })).toBeNull();
  });

  it('loads the payroll runs again when Refresh is pressed', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    await waitFor(() => expect(mocks.runBoard).toHaveBeenCalledTimes(1));
    await screen.findByText('message item 1');
    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(mocks.runBoard).toHaveBeenCalledTimes(2));
  });

  it('merges the inbox return link cleanly when opening an overdue agency notice blocker with existing query params', async () => {
    mocks.companies[0].firm_ops_enabled = true;
    mocks.runBoard.mockResolvedValue({
      enabled: true,
      data: [{
        ...boardRow,
        blockers: [{
          kind: 'overdue_agency_notices',
          label: '1 overdue agency notice',
          severity: 'danger',
          overdue: false,
          count: 1,
          link: '/app/agency-notices?status=overdue&company_id=2',
        }],
      }],
      summary: { total_active_runs: 1, overdue_count: 0, awaiting_files_count: 0, changes_requested_count: 0, draft_count: 1,
        awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 0, blocked_count: 1, unassigned_count: 1 },
      meta: { as_of: '2026-12-07', enabled_company_count: 1, live_company_count: 1, demo_run_count: 0 },
    });
    render(<MemoryRouter initialEntries={['/app/client-inbox?view=runs&blocker=overdue_agency_notices']}><ClientInbox /><Destination /></MemoryRouter>);
    const table = await screen.findByRole('table');
    fireEvent.click(within(table).getByRole('button', { name: '1 overdue agency notice' }));
    expect(mocks.switchCompany).toHaveBeenCalledWith(2);
    const destination = screen.getByTestId('destination').textContent!;
    expect(destination.split('?')).toHaveLength(2);
    const [path, query] = destination.split('?');
    expect(path).toBe('/app/agency-notices');
    const params = new URLSearchParams(query);
    expect(params.get('status')).toBe('overdue');
    expect(params.get('company_id')).toBe('2');
    expect(params.get('inbox')).toBe('/app/client-inbox?view=runs&blocker=overdue_agency_notices');
  });
});

it('switches to the client before opening a pay period that is not ready', async () => {
  mocks.payPeriodReadiness.mockResolvedValue({ data: [{
    key: '2:2026-11-16:2026-11-30', company_id: 2, company_name: 'Second client', source_kind: 'calendar_source', source_name: 'AIRE time tracking',
    state: 'needs_pay_run', publication_status: 'none', recovery: null, start_date: '2026-11-16', end_date: '2026-11-30', pay_date: '2026-12-15', cutoff_at: '2026-12-07T17:00:00+10:00',
    warn_from: '2026-12-02T17:00:00+10:00', lead_days: 5, pay_period_id: null, dates_provisional: true, create_blocked: false, create_prerequisite: null, schedule_blocker: null, publish_blocker: null, publication_error: null,
    connected_payroll_enabled: true, can_publish: false,
  }], meta: { lead_days: 5 } });
  render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);

  fireEvent.click(await screen.findByRole('button', { name: 'Create pay run' }));
  expect(mocks.switchCompany).toHaveBeenCalledWith(2);
  expect(screen.getByTestId('destination').textContent).toBe('/companies/2/pay-runs?new_regular=2026-11-16_2026-11-30_2026-12-15');
});

describe('Dec 29 blind test: counts and the list agree', () => {
  it('says where an unread item is when "Waiting on staff" leaves it out, and opens Unread', async () => {
    mocks.list.mockImplementation(({ status }) => Promise.resolve({
      data: status === 'unread' ? [{ ...row('message', 9), waiting: false, title: 'Payroll questions' }] : [], meta: { next_cursor: null },
    }));
    mocks.counts.mockResolvedValue({ data: { unread_count: 1, unread_not_waiting: 1, unread_messages: 1, unread_documents: 0, waiting_count: 0 } });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);
    expect(await screen.findByText('1 unread item is already handled, so “Waiting on staff” doesn’t list it.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Show unread' }));
    expect(await screen.findByText('Payroll questions')).toBeTruthy();
    expect(screen.getByTestId('destination').textContent).toBe('/app/client-inbox?status=unread');
  });

  it('says a handled change request was handled when the payroll was sent again, and when', async () => {
    mocks.list.mockResolvedValue({ data: [{ ...row('payroll_review', 4), unread: false, waiting: false, pay_period_id: 8,
      state: 'changes_requested', state_label: 'Changes requested · Handled: the payroll was sent to the client again', handled_at: '2026-12-28T05:00:00Z' }], meta: { next_cursor: null } });
    mocks.counts.mockResolvedValue({ data: { unread_count: 0, unread_not_waiting: 0, unread_messages: 0, unread_documents: 0, waiting_count: 0 } });
    render(<MemoryRouter initialEntries={['/app/client-inbox?status=handled']}><ClientInbox /></MemoryRouter>);
    expect(await screen.findByText(/Changes requested · Handled: the payroll was sent to the client again · Dec 28, 3:00 PM Guam time/)).toBeTruthy();
  });

  it('an empty "Waiting on staff" view shows what is waiting on a client', async () => {
    mocks.list.mockResolvedValue({ data: [], meta: { next_cursor: null } });
    mocks.counts.mockResolvedValue({ data: { unread_count: 0, unread_not_waiting: 0, unread_messages: 0, unread_documents: 0, waiting_count: 0, w4_forms_waiting: 0 },
      w4_forms_waiting_by_company: [], waiting_on_client: [
        { id: 'payroll_review:4', kind: 'payroll_review', company_id: 2, company_name: 'Second client', practice_copy: true, title: 'Payroll Dec 14 – Dec 27, 2026', detail: "Sent for the client's approval", since: '2026-12-28T05:00:00Z', pay_period_id: 8 },
        { id: 'file_request:4', kind: 'file_request', company_id: 3, company_name: 'Sample Demo', demo: true, title: 'File request: Timesheets', detail: 'Asked the client for a file', since: '2026-12-27T05:00:00Z', thread_id: 30 },
      ] });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /><Destination /></MemoryRouter>);
    expect(await screen.findByText('You’re caught up. No messages, files or requests are waiting on staff.')).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Waiting on a client' })).toBeTruthy();
    expect(screen.queryByText(/W-4 to review/)).toBeNull();
    expect(mocks.counts).toHaveBeenCalledWith(expect.objectContaining({ include_waiting_on_client: true }));
    expect(screen.getByText('Second client · Practice copy')).toBeTruthy();
    expect(screen.getByText('Demo')).toBeTruthy();
    expect(screen.getByText('File request: Timesheets')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /Payroll Dec 14 – Dec 27, 2026/ }));
    expect(mocks.switchCompany).toHaveBeenCalledWith(2);
    expect(screen.getByTestId('destination').textContent).toMatch(/^\/companies\/2\/pay-runs\/8\/work\?return_to=/);
  });
});

describe('the counts above the list', () => {
  const counts = (data: object) => mocks.counts.mockResolvedValue({ data: { unread_count: 0, unread_messages: 0, unread_documents: 0, waiting_count: 0, pending_changes: 0, ...data } });

  it('names only what there is, one or many, and the unread parts add up', async () => {
    counts({ unread_count: 6, unread_messages: 1, unread_documents: 3, waiting_count: 3, waiting_payroll: 1, waiting_file_requests: 2 });
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    expect(await screen.findByText('1 conversation · 3 files · 2 other updates')).toBeTruthy();
    expect(screen.getByText('1 pay period · 2 requested files')).toBeTruthy();
    expect(screen.queryByText(/\b0 (conversation|file|pay|requested|employee|HR)/)).toBeNull();
  });

  it('shows each row’s time without seconds, and says Open', async () => {
    counts({});
    render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    const button = await screen.findByRole('button', { name: /message item 1/ });
    expect(within(button).getByText('Nov 12, 10:00 AM Guam time')).toBeTruthy();
    expect(within(button).getByText('Open')).toBeTruthy();
  });

  it('folds the filters behind one button on a phone, open when one is already set', async () => {
    counts({});
    const view = render(<MemoryRouter initialEntries={['/app/client-inbox']}><ClientInbox /></MemoryRouter>);
    const toggle = await screen.findByRole('button', { name: 'Filter by client, kind or status' });
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    fireEvent.click(toggle);
    expect(screen.getByRole('button', { name: 'Hide filters' }).getAttribute('aria-expanded')).toBe('true');
    view.unmount();
    render(<MemoryRouter initialEntries={['/app/client-inbox?status=all']}><ClientInbox /></MemoryRouter>);
    expect(await screen.findByRole('button', { name: 'Hide filters' })).toBeTruthy();
  });
});
