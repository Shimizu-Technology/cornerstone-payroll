// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { AuditLogEntry } from '@/services/api';
import { MemoryRouter, useNavigate } from 'react-router';
import { AuditLogs } from './AuditLogs';

const apiMocks = vi.hoisted(() => ({
  list: vi.fn(),
  exportCsv: vi.fn(),
  users: vi.fn(),
  workers: vi.fn(),
  isAdmin: true,
}));

vi.mock('@/services/api', () => ({
  ApiError: class ApiError extends Error {
    data: unknown;
    constructor(message: string, data?: unknown) { super(message); this.data = data; }
  },
  auditLogsApi: { list: apiMocks.list, exportCsv: apiMocks.exportCsv, workers: apiMocks.workers },
  usersApi: { list: apiMocks.users },
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ isAdmin: apiMocks.isAdmin }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: 7,
    activeCompany: { id: 7, name: 'Activity Client' },
    companies: [{ id: 7, name: 'Activity Client' }, { id: 8, name: 'Second Kitchen' }],
  }),
}));

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title }: { title: string }) => <h1>{title}</h1>,
}));

const access: AuditLogEntry = {
  id: 101,
  action: 'reports#payroll_register_pdf',
  display_action: 'Morgan Manager downloaded the payroll register',
  display_subject: 'Payroll Register',
  summary: '',
  record_type: 'reports',
  record_id: 18,
  user_id: 4,
  user_name: 'Morgan Manager',
  actor_email: 'morgan@example.com',
  actor_role: 'admin',
  event_category: 'document_access',
  subject_name: 'Payroll Register',
  organization_id: 1,
  organization_name: 'Activity Firm',
  company_id: 7,
  company_name: 'Activity Client',
  metadata: { report_key: 'payroll_register', report_target_key: 'native:18', report_format: 'PDF' },
  ip_address: '192.0.2.10',
  user_agent: 'Test browser',
  request_id: 'request-101',
  created_at: '2026-09-23T04:18:42Z',
};

const change: AuditLogEntry = {
  ...access,
  id: 201,
  action: 'employees#update',
  display_action: 'Morgan Manager updated Ada Payroll',
  display_subject: 'Ada Payroll',
  record_type: 'employees',
  record_id: 12,
  event_category: 'activity',
  metadata: { changed_fields: ['pay_rate'], before_values: { pay_rate: '18.00' }, after_values: { pay_rate: '20.00' } },
  request_id: 'request-201',
};

function response(data: AuditLogEntry[], page: number, totalPages: number) {
  return {
    data,
    meta: { current_page: page, per_page: 20, total_count: 2, total_pages: totalPages },
  };
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((resolvePromise, rejectPromise) => {
    resolve = resolvePromise;
    reject = rejectPromise;
  });
  return { promise, resolve, reject };
}

describe('AuditLogs pagination', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.isAdmin = true;
    apiMocks.users.mockResolvedValue({ data: [] });
    apiMocks.workers.mockResolvedValue({ company_id: 7, data: [] });
  });

  it('appends unseen rows and regroups an access burst across raw pages', async () => {
    apiMocks.list
      .mockResolvedValueOnce(response([access], 1, 2))
      .mockResolvedValueOnce(response([
        access,
        { ...access, id: 102, request_id: 'request-102', created_at: '2026-09-23T04:17:42Z' },
      ], 2, 2));

    render(<MemoryRouter><AuditLogs /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'Show 20 more' }));

    expect(await screen.findByText('Morgan Manager downloaded the payroll register · 2 access records')).toBeTruthy();
    expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ page: 2, per_page: 20 }));
  });

  it('shows Clerk account and session IDs in the selected row’s technical details', async () => {
    const activity = {
      ...change,
      metadata: { clerk_sign_in_as: { account_id: 'user_fixture_dashboard', actor_session_id: 'sess_fixture_actor', session_id: 'sess_fixture_sign_in' } },
    };
    apiMocks.list.mockResolvedValueOnce(response([activity], 1, 1));

    render(<MemoryRouter><AuditLogs /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: /Morgan Manager updated Ada Payroll/ }));

    expect(screen.getByText('Technical details')).toBeTruthy();
    const labelsAndIds = [
      ['Clerk account ID', 'user_fixture_dashboard'],
      ['Clerk actor session ID', 'sess_fixture_actor'],
      ['Clerk sign-in session ID', 'sess_fixture_sign_in'],
    ];
    for (const [label, id] of labelsAndIds) {
      expect(screen.getAllByText(label).map(term => term.nextElementSibling?.textContent)).toEqual([id]);
    }
  });

  it('shows one line an entry under its Guam day, and opens it to everything recorded', async () => {
    const earlier = { ...change, id: 202, display_action: 'Morgan Manager updated Bo Lindqvist', request_id: 'request-202', created_at: '2026-09-22T10:00:00Z',
      written_from: 'Run by an operator, not from the app',
      changes: { notes: [], groups: [{ record: 'Time rules', event: 'Changed', changes: [
        { label: 'Weekly alert', before: 'blank', after: '40 hours', hidden: false }, { label: 'Early clock in', before: '5 minutes', after: '10 minutes', hidden: false }] }] } };
    apiMocks.list.mockResolvedValueOnce(response([change, earlier], 1, 1));
    render(<MemoryRouter><AuditLogs /></MemoryRouter>);

    const today = await screen.findByRole('region', { name: 'Wednesday, Sep 23, 2026' });
    expect(today.querySelectorAll('li')).toHaveLength(1);
    const line = screen.getByRole('button', { name: /updated Bo Lindqvist/ });
    expect(screen.getByRole('region', { name: 'Tuesday, Sep 22, 2026' }).contains(line)).toBe(true);
    expect(line.textContent).toContain('Weekly alert set to 40 hours · 1 more');
    // The address and exact time wait in the details.
    expect(document.body.textContent).not.toContain('192.0.2.10');
    expect(screen.getByText('Showing 2 of 2')).toBeTruthy();

    fireEvent.click(line);
    expect(line.getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByRole('region', { name: 'What changed' }).textContent).toMatch(/Weekly alert set to 40 hours.*Early clock in: 5 minutes.*10 minutes/);
    expect(screen.getByText('Run by an operator, not from the app · IP 192.0.2.10')).toBeTruthy();
    fireEvent.click(line);
    expect(screen.queryByRole('region', { name: 'What changed' })).toBeNull();
  });

  it('opens a payroll calculation to every entry it changed, not only the two on the line', async () => {
    const calculation = { ...change, id: 203, action: 'run_payroll', display_action: 'Morgan Manager calculated payroll', request_id: 'request-203',
      detail_lines: ['Ada Example: hours 40 → 42', 'Bo Example: hours 38 → 40', 'Cy Example: bonus not set → $50.00'],
      metadata: { input_change_count: 5 } };
    apiMocks.list.mockResolvedValueOnce(response([calculation], 1, 1));
    render(<MemoryRouter><AuditLogs /></MemoryRouter>);
    const line = await screen.findByRole('button', { name: /calculated payroll/ });
    expect(line.textContent).toContain('Ada Example: hours 40 → 42 · Bo Example: hours 38 → 40');
    fireEvent.click(line);
    expect([...screen.getByRole('region', { name: 'Entries that changed' }).querySelectorAll('li')].map(item => item.textContent)).toEqual([
      ...calculation.detail_lines, 'and 2 more',
    ]);
  });

  it('never says a value was "set to null" when that side wasn’t kept', async () => {
    const lines = (before: string | null, after: string | null, id: number) => ({ ...change, id, request_id: `request-${id}`, display_action: `Entry ${id}`,
      changes: { notes: [], groups: [{ record: null, event: 'Changed', changes: [{ label: 'Phone', before, after, hidden: false }] }] } });
    apiMocks.list.mockResolvedValueOnce(response([lines('blank', null, 301), lines(null, 'blank', 302), lines('671-555-0100', null, 303)], 1, 1));
    render(<MemoryRouter><AuditLogs /></MemoryRouter>);
    expect((await screen.findByRole('button', { name: /Entry 301/ })).textContent).toContain('Phone: was blank');
    expect(screen.getByRole('button', { name: /Entry 302/ }).textContent).toContain('Phone: blank');
    expect(screen.getByRole('button', { name: /Entry 303/ }).textContent).toContain('Phone: was 671-555-0100');
    expect(document.body.textContent).not.toContain('null');
  });

  it('retries a failed page without replacing the rows already loaded', async () => {
    apiMocks.list
      .mockResolvedValueOnce(response([access], 1, 2))
      .mockRejectedValueOnce(new Error('Older activity could not be loaded'))
      .mockResolvedValueOnce(response([
        { ...access, id: 102, request_id: 'request-102', created_at: '2026-09-23T04:17:42Z' },
      ], 2, 2));

    render(<MemoryRouter><AuditLogs /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'Show 20 more' }));

    expect(await screen.findByText('Older activity could not be loaded')).toBeTruthy();
    expect(screen.getByText('Morgan Manager downloaded the payroll register')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));

    expect(await screen.findByText('Morgan Manager downloaded the payroll register · 2 access records')).toBeTruthy();
    expect(apiMocks.list).toHaveBeenCalledTimes(3);
  });

  it('starts from page 1 when Back or the menu link changes the filters in the link', async () => {
    const row = (id: number, label: string): AuditLogEntry => ({ ...change, id, display_action: label, request_id: `request-${id}` });
    apiMocks.list.mockImplementation((params: { page: number; company_id?: number }) => {
      const prefix = params.company_id === 8 ? 'Kitchen' : 'Firm';
      return Promise.resolve(response([row(params.page * 10 + (params.company_id ?? 0), `${prefix} change page ${params.page}`)], params.page, 2));
    });
    function Navigation() {
      const navigate = useNavigate();
      return <>
        <button type="button" onClick={() => navigate(-1)}>Browser back</button>
        <button type="button" onClick={() => navigate('/settings/audit-logs')}>Menu link</button>
      </>;
    }

    render(
      <MemoryRouter initialEntries={['/settings/audit-logs', '/settings/audit-logs?company_id=8']} initialIndex={1}>
        <Navigation /><AuditLogs />
      </MemoryRouter>,
    );
    fireEvent.click(await screen.findByRole('button', { name: 'Show 20 more' }));
    expect((await screen.findAllByText('Kitchen change page 2')).length).toBeGreaterThan(0);

    fireEvent.click(screen.getByRole('button', { name: 'Browser back' }));
    expect((await screen.findAllByText('Firm change page 1')).length).toBeGreaterThan(0);
    expect(screen.queryAllByText(/Kitchen change|Firm change page 2/)).toHaveLength(0);
    expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ page: 1, company_id: undefined }));

    fireEvent.click(screen.getByRole('button', { name: 'Show 20 more' }));
    expect((await screen.findAllByText('Firm change page 2')).length).toBeGreaterThan(0);
    fireEvent.click(screen.getByRole('button', { name: 'Menu link' }));
    await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ page: 1 })));
    await waitFor(() => expect(screen.queryAllByText('Firm change page 2')).toHaveLength(0));
  });

  it('ignores a stale pending page after the filters change', async () => {
    const pendingPage = deferred<ReturnType<typeof response>>();
    apiMocks.list.mockImplementation((params: { page: number; action_filter?: string }) => {
      if (params.page === 2) return pendingPage.promise;
      if (params.action_filter === 'employees') return Promise.resolve(response([change], 1, 1));
      return Promise.resolve(response([access], 1, 2));
    });

    render(<MemoryRouter><AuditLogs /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'Show 20 more' }));
    await waitFor(() => expect(apiMocks.list).toHaveBeenCalledWith(expect.objectContaining({ page: 2 })));

    fireEvent.change(screen.getByLabelText('Search'), { target: { value: 'employees' } });
    expect(await screen.findByText('Morgan Manager updated Ada Payroll')).toBeTruthy();

    await act(async () => {
      pendingPage.resolve(response([
        { ...access, id: 102, request_id: 'request-102', created_at: '2026-09-23T04:17:42Z' },
      ], 2, 2));
      await pendingPage.promise;
    });

    expect(screen.queryByText('Morgan Manager downloaded the payroll register · 2 access records')).toBeNull();
    expect(screen.getByText('Morgan Manager updated Ada Payroll')).toBeTruthy();
  });

  it('applies record filters from a record history link and clears them with the URL', async () => {
    apiMocks.list.mockResolvedValue({ data: [], meta: { current_page: 1, total_pages: 0, total_count: 0 } });
    render(<MemoryRouter initialEntries={['/settings/audit-logs?record_type=companies&record_id=13&company_id=7']}><AuditLogs /></MemoryRouter>);

    await waitFor(() => expect(apiMocks.list).toHaveBeenCalled());
    expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ record_type: 'companies', record_id: 13, company_id: 7 }));

    fireEvent.click(await screen.findByRole('button', { name: /clear filters/i }));
    await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ record_type: undefined, record_id: undefined, company_id: undefined })));
  });
});

describe('AuditLogs client and worker filters', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.isAdmin = true;
    apiMocks.users.mockResolvedValue({ data: [] });
    apiMocks.list.mockResolvedValue(response([change], 1, 1));
    apiMocks.workers.mockImplementation((companyId: number) => Promise.resolve({
      company_id: companyId,
      data: companyId === 7 ? [
        { id: 12, name: 'Ada Payroll', status: 'active', left_on: null, record_ids: [12], note: null },
        { id: 31, name: 'Bo Lindqvist', status: 'active', left_on: null, record_ids: [30, 31], note: '2 records: employee, then contractor' },
        { id: 40, name: 'Cyd Orrin', status: 'terminated', left_on: '2026-10-03', record_ids: [40], note: 'Left Oct 3, 2026' },
      ] : [],
    }));
  });

  it('reads every filter from the link, so a coworker opening it sees the same history', async () => {
    render(<MemoryRouter initialEntries={['/settings/audit-logs?company_id=7&employee_id=30&action=pay&view=all&sort=asc']}><AuditLogs /></MemoryRouter>);

    await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({
      company_id: 7, employee_id: 30, action_filter: 'pay', sort_direction: 'asc',
      event_category: undefined, exclude_event_category: undefined,
    })));
    // The link names Bo's earlier record; the picker shows Bo.
    await waitFor(() => expect((screen.getByLabelText('Worker') as HTMLSelectElement).value).toBe('31'));
    expect((screen.getByLabelText('Client') as HTMLSelectElement).value).toBe('7');
    expect(screen.getByRole('option', { name: 'Cyd Orrin (Left Oct 3, 2026)' })).toBeTruthy();
  });

  it('filters by client, then worker, and a new client clears the worker', async () => {
    render(<MemoryRouter><AuditLogs /></MemoryRouter>);
    await waitFor(() => expect(apiMocks.list).toHaveBeenCalled());
    expect((screen.getByLabelText('Worker') as HTMLSelectElement).disabled).toBe(true);

    fireEvent.change(screen.getByLabelText('Client'), { target: { value: '7' } });
    await waitFor(() => expect(apiMocks.workers).toHaveBeenCalledWith(7));
    await screen.findByRole('option', { name: 'Ada Payroll' });
    fireEvent.change(screen.getByLabelText('Worker'), { target: { value: '12' } });
    await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ company_id: 7, employee_id: 12, page: 1 })));

    fireEvent.change(screen.getByLabelText('Client'), { target: { value: '8' } });
    await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ company_id: 8, employee_id: undefined })));
  });

  it('keeps a one-client login on its selected client', async () => {
    apiMocks.isAdmin = false;
    render(<MemoryRouter><AuditLogs /></MemoryRouter>);

    await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ company_id: 7 })));
    expect(screen.queryByRole('option', { name: 'All clients' })).toBeNull();
    expect(screen.queryByLabelText('Changed by')).toBeNull();
    await waitFor(() => expect(apiMocks.workers).toHaveBeenCalledWith(7));
  });

  it('says in plain words what a pay change did', async () => {
    apiMocks.list.mockResolvedValue(response([{
      ...change,
      id: 301,
      action: 'employee#compensation_changed',
      display_action: 'Morgan Manager changed compensation for Ada Payroll',
      metadata: {
        effective_on: '2026-12-01',
        before: { pay_rate: '18.0', employment_type: 'hourly', wage_rates: [] },
        after: { pay_rate: '20.0', employment_type: 'hourly', wage_rates: [] },
      },
    }], 1, 1));
    render(<MemoryRouter><AuditLogs /></MemoryRouter>);

    expect(await screen.findByText('Pay rate: $18.00 → $20.00 · starts Dec 1, 2026')).toBeTruthy();
  });

  it('offers to show everyone when the worker in a link is not one this person can see', async () => {
    const { ApiError } = await import('@/services/api');
    apiMocks.list.mockRejectedValue(new (ApiError as unknown as new (message: string, data: unknown) => Error)(
      'We couldn’t find that worker.', { code: 'worker_not_found' },
    ));
    render(<MemoryRouter initialEntries={['/settings/audit-logs?company_id=7&employee_id=999']}><AuditLogs /></MemoryRouter>);

    expect(await screen.findByText('We couldn’t find that worker.')).toBeTruthy();
    apiMocks.list.mockResolvedValue(response([change], 1, 1));
    fireEvent.click(screen.getByRole('button', { name: 'Show everyone' }));
    await waitFor(() => expect(apiMocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ company_id: 7, employee_id: undefined })));
  });

  it('never shows one worker’s name or count for another worker or client', async () => {
    const { ApiError } = await import('@/services/api');
    apiMocks.workers.mockImplementation((companyId: number) => Promise.resolve({
      company_id: companyId,
      data: companyId === 7 ? [
        { id: 12, name: 'Ada Payroll', record_ids: [12] },
        { id: 13, name: 'Lev Ostrander', record_ids: [13] },
      ] : [],
    }));
    const pending = deferred<ReturnType<typeof response>>();
    apiMocks.list.mockImplementation((params: { company_id?: number; employee_id?: number }) => {
      if (params.company_id === 8) {
        return Promise.reject(new (ApiError as unknown as new (message: string, data: unknown) => Error)('We couldn’t find that worker.', { code: 'worker_not_found' }));
      }
      if (params.employee_id === 13) return pending.promise;
      const ada = response([change], 1, 1);
      return Promise.resolve({ ...ada, meta: { ...ada.meta, total_count: 12, worker: { id: 12, name: 'Ada Payroll' } } });
    });
    function Navigation() {
      const navigate = useNavigate();
      return <button type="button" onClick={() => navigate('/settings/audit-logs?company_id=8&employee_id=999')}>Other client</button>;
    }
    render(<MemoryRouter initialEntries={['/settings/audit-logs?company_id=7&employee_id=12']}><Navigation /><AuditLogs /></MemoryRouter>);
    expect(await screen.findByText('12 recorded actions for Activity Client · Ada Payroll')).toBeTruthy();

    await screen.findByRole('option', { name: 'Lev Ostrander' });
    fireEvent.change(screen.getByLabelText('Worker'), { target: { value: '13' } });
    expect(await screen.findByText('Recorded actions for Activity Client · Lev Ostrander')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Other client' }));
    expect(await screen.findByText('We couldn’t find that worker.')).toBeTruthy();
    expect(screen.getByText('Recorded actions for Second Kitchen · one worker')).toBeTruthy();
    await waitFor(() => expect(screen.getByRole('option', { name: 'Selected worker' })).toBeTruthy());
    expect(screen.queryByText(/Ada Payroll/)).toBeNull();
  });
});
