// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter, Route, Routes, useLocation, useNavigate } from 'react-router';

import { ActionFeedback, FeedbackProvider } from '@/components/ui/action-feedback';
import { PayPeriods } from './PayPeriods';
import type { PayrollHistoryRecord } from '@/services/api';

const apiMocks = vi.hoisted(() => ({
  activeCompanyId: 11,
  activeCompany: {} as Record<string, unknown>,
  payrollHistoryList: vi.fn(),
  companyGet: vi.fn(),
  payScheduleGet: vi.fn(),
  paydayProposal: vi.fn((): Promise<unknown> => Promise.resolve({ payday_decision: null })),
  payPeriodCreate: vi.fn(),
  readiness: vi.fn((): Promise<unknown> => Promise.resolve({ data: [], meta: { lead_days: 5 } })),
  payPeriodUpdate: vi.fn(),
  payPeriodDelete: vi.fn(),
  runPayroll: vi.fn(),
  payPeriodGet: vi.fn(),
  approve: vi.fn(),
  clientReview: vi.fn().mockResolvedValue({ client_approval_required: false }),
  commit: vi.fn(),
}));

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ hasCapability: () => true, user: { company_capabilities: {} }, isLoading: false }) }));

vi.mock('@/services/clientInbox', () => ({ clientInboxApi: { payPeriodReadiness: apiMocks.readiness } }));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompanyId: apiMocks.activeCompanyId,
    activeCompany: apiMocks.activeCompany,
    loading: false,
  }),
}));

vi.mock('@/services/api', () => ({
  ApiError: class ApiError extends Error {},
  taxYearReadinessApi: { get: () => Promise.resolve({ verified_years: [2026], warnings: [] }) },
  companiesApi: { get: apiMocks.companyGet },
  payrollHistoryApi: { list: apiMocks.payrollHistoryList },
  payScheduleSettingsApi: { get: apiMocks.payScheduleGet, paydayProposal: apiMocks.paydayProposal },
  payPeriodsApi: {
    create: apiMocks.payPeriodCreate,
    update: apiMocks.payPeriodUpdate,
    delete: apiMocks.payPeriodDelete,
    runPayroll: apiMocks.runPayroll,
    get: apiMocks.payPeriodGet,
    approve: apiMocks.approve,
    clientReview: apiMocks.clientReview,
    commit: apiMocks.commit,
  },
}));

const editablePeriod: PayrollHistoryRecord = {
  key: 'native:12',
  record_type: 'native' as const,
  id: 12,
  company_id: 11,
  start_date: '2026-08-24',
  end_date: '2026-09-06',
  pay_date: '2026-09-10',
  status: 'calculated' as const,
  run_purpose: 'regular' as const,
  includes_base_salary: true,
  includes_recurring_items: true,
  correction_status: null,
  notes: null,
  compliance_warnings: [],
  parallel_run: true,
  test_workspace_role: 'practice' as const,
  employee_count: 2,
  total_gross: 3086.25,
  total_net: 2636.7,
  processed_at: null,
  processed_by_name: null,
  source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: false },
  capabilities: {
    view: true,
    edit: true,
    delete: true,
    enter_hours: true,
    run: true,
    approve: true,
    commit: true,
  },
};

const historyResponse = (data: PayrollHistoryRecord[]) => ({
  data,
  meta: {
    current_page: 1,
    per_page: 50,
    total_count: data.length,
    total_pages: 1,
    statuses: { calculated: data.length },
    sources: { cornerstone: data.length },
    years: [2026],
  },
});

afterEach(() => { cleanup(); apiMocks.activeCompanyId = 11; });

describe('PayPeriods test workspaces', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('guides training replays oldest-first without offering extra pay periods', async () => {
    apiMocks.activeCompany = { id: 11, test_workspace_purpose: 'training_replay' };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([
      {
        ...editablePeriod,
        id: 10,
        key: 'native:10',
        start_date: '2026-08-10',
        end_date: '2026-08-23',
        pay_date: '2026-08-27',
        status: 'approved',
        test_workspace_role: 'baseline',
      },
      editablePeriod,
    ]));

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);

    expect(await screen.findByText('Complete the practice payrolls from oldest to newest')).toBeTruthy();
    expect(screen.getByText('Complete Practice 1')).toBeTruthy();
    expect(screen.getByText('Complete Practice 2')).toBeTruthy();
    expect(screen.getByText(/Training payrolls are never committed/i)).toBeTruthy();
    expect(screen.queryByText('Payroll Workflow')).toBeNull();
    await waitFor(() => expect(apiMocks.payrollHistoryList).toHaveBeenCalledWith(
      expect.objectContaining({ direction: 'asc', sort: 'pay_period' }),
      11,
    ));
    expect(screen.queryByRole('button', { name: 'New Pay Period' })).toBeNull();
    expect(screen.getAllByText('Locked reference history')).toHaveLength(2);
    expect(screen.getAllByText('Practice payroll')).toHaveLength(2);
    const baselineRow = screen.getByRole('row', { name: /Aug 10 – 23, 2026/ });
    const practiceRow = screen.getByRole('row', { name: /Aug 24 – Sep 6, 2026/ });
    const baselineCard = screen.getByRole('group', { name: 'Pay period Aug 10 – 23, 2026' });
    const practiceCard = screen.getByRole('group', { name: 'Pay period Aug 24 – Sep 6, 2026' });

    for (const container of [baselineRow, baselineCard]) {
      expect(within(container).getByRole('button', { name: 'View' })).toBeTruthy();
      expect(within(container).queryByRole('button', { name: 'Edit' })).toBeNull();
      expect(within(container).queryByRole('button', { name: 'Delete' })).toBeNull();
      expect(within(container).queryByRole('button', { name: /enter hours/i })).toBeNull();
    }
    fireEvent.click(within(practiceRow).getByRole('button', { name: /More actions for/ }));
    const actions = await screen.findByRole('dialog', { name: 'Pay period actions' });
    for (const container of [actions, practiceCard]) {
      expect(within(container).getByRole('button', { name: 'Edit' })).toBeTruthy();
      expect(within(container).getByRole('button', { name: 'Delete' })).toBeTruthy();
      expect(within(container).getByRole('button', { name: /enter hours/i })).toBeTruthy();
    }
    expect(screen.queryByRole('button', { name: 'Commit' })).toBeNull();
  });

  it('says where recorded history went until YTD is on, using the API count, and does not offer a new pay period', async () => {
    apiMocks.activeCompany = { id: 11 };
    const empty = historyResponse([]);
    apiMocks.payrollHistoryList.mockResolvedValue({ ...empty, meta: { ...empty.meta, prior_provider_history_available: true, prior_provider_history_recorded: { period_count: 20 } } });
    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    expect(await screen.findByText('20 pay runs are recorded as previous-provider history. Turn on YTD to finish.')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Turn on YTD' }).getAttribute('href')).toBe('/companies/11/prior-provider-history');
    expect(await screen.findByText('Recorded previous-provider pay runs appear here after year-to-date is turned on.')).toBeTruthy();
    expect(screen.queryByText(/Create your first pay period/)).toBeNull();
    expect(screen.queryByText(/Were these already paid/)).toBeNull();
    expect(screen.queryByRole('button', { name: 'New Pay Period' })).toBeNull();
  });

  it.each(['year=2025', 'status=committed', 'source=cornerstone'])('keeps the recorded-history notice but not its list text when filtered by %s', async (filter) => {
    apiMocks.activeCompany = { id: 11 };
    const empty = historyResponse([]);
    apiMocks.payrollHistoryList.mockResolvedValue({ ...empty, meta: { ...empty.meta, prior_provider_history_recorded: { period_count: 20 } } });
    render(<MemoryRouter initialEntries={[`/companies/11/pay-runs?${filter}`]}><PayPeriods /></MemoryRouter>);
    expect(await screen.findByText('No pay periods match the current filters.')).toBeTruthy();
    expect(screen.getByText(/^20 pay runs are recorded/)).toBeTruthy();
    expect(screen.queryByText(/appear here after year-to-date/)).toBeNull();
  });

  it('keeps the normal empty state when no history is waiting for YTD', async () => {
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    expect(await screen.findByText('No pay periods found. Create your first pay period to get started.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'New Pay Period' })).toBeTruthy();
    expect(screen.queryByText(/recorded as previous-provider history/)).toBeNull();
  });

  it('keeps the rows on screen, marked as updating and locked, while a filter change loads', async () => {
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValueOnce(historyResponse([{ ...editablePeriod, parallel_run: false }]));
    let finish!: (value: unknown) => void;
    apiMocks.payrollHistoryList.mockReturnValueOnce(new Promise((resolve) => { finish = resolve; }));
    render(<MemoryRouter><PayPeriods /></MemoryRouter>);
    const table = await screen.findByRole('table');
    const more = within(table).getByRole('button', { name: /More actions for/ });

    fireEvent.change(screen.getByLabelText('Sort direction'), { target: { value: 'asc' } });
    await waitFor(() => expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(2));
    expect(screen.getByRole('table')).toBe(table);
    expect(table.closest('[aria-busy="true"]')).not.toBeNull();
    expect(table.closest('[inert]')).not.toBeNull();
    expect(screen.getAllByText('Updating…').length).toBeGreaterThan(0);

    // No row action can start from a row that is about to be replaced.
    expect(more).toHaveProperty('disabled', true);
    fireEvent.click(more);
    expect(screen.queryByRole('dialog', { name: 'Pay period actions' })).toBeNull();
    const phoneApprove = screen.getAllByRole('button', { name: 'Approve' });
    expect(phoneApprove.length).toBeGreaterThan(0);
    for (const button of phoneApprove) { expect(button).toHaveProperty('disabled', true); fireEvent.click(button); }
    for (const name of ['View', 'Recalculate', 'Commit']) {
      for (const button of screen.getAllByRole('button', { name })) expect(button).toHaveProperty('disabled', true);
    }
    expect(apiMocks.approve).not.toHaveBeenCalled();
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();

    await act(async () => finish(historyResponse([{ ...editablePeriod, parallel_run: false }])));
    await waitFor(() => expect(screen.getByRole('table').closest('[inert]')).toBeNull());
    expect(within(screen.getByRole('table')).getByRole('button', { name: /More actions for/ })).toHaveProperty('disabled', false);
  });

  it("never shows the old client's rows when the client switches during a refresh", async () => {
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValueOnce(historyResponse([editablePeriod]));
    let finishOld!: (value: unknown) => void;
    apiMocks.payrollHistoryList.mockReturnValueOnce(new Promise((resolve) => { finishOld = resolve; }));
    let finishNew!: (value: unknown) => void;
    apiMocks.payrollHistoryList.mockReturnValueOnce(new Promise((resolve) => { finishNew = resolve; }));
    const { rerender } = render(<MemoryRouter><PayPeriods /></MemoryRouter>);
    await screen.findByRole('row', { name: /Aug 24 – Sep 6, 2026/ });

    fireEvent.change(screen.getByLabelText('Sort direction'), { target: { value: 'asc' } });
    await waitFor(() => expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(2));
    expect(apiMocks.payrollHistoryList.mock.calls[1][1]).toBe(11);

    apiMocks.activeCompanyId = 12;
    apiMocks.activeCompany = { id: 12 };
    rerender(<MemoryRouter><PayPeriods /></MemoryRouter>);
    expect(screen.queryByRole('row', { name: /Aug 24 – Sep 6, 2026/ })).toBeNull();
    await waitFor(() => expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(3));
    expect(apiMocks.payrollHistoryList.mock.calls[2][1]).toBe(12);

    // The old client's late answer is dropped.
    await act(async () => finishOld(historyResponse([editablePeriod])));
    expect(screen.queryByRole('row', { name: /Aug 24 – Sep 6, 2026/ })).toBeNull();
    expect(screen.queryByRole('table')).toBeNull();

    const otherClient = { ...editablePeriod, key: 'native:40', id: 40, company_id: 12, start_date: '2026-10-05', end_date: '2026-10-18', pay_date: '2026-10-23' };
    await act(async () => finishNew(historyResponse([otherClient])));
    expect(await screen.findByRole('row', { name: /Oct 5 – 18, 2026/ })).toBeTruthy();
    expect(screen.queryByRole('row', { name: /Aug 24 – Sep 6, 2026/ })).toBeNull();
  });

  it('keeps desktop row actions behind a labeled control', async () => {
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([editablePeriod]));
    render(<MemoryRouter><PayPeriods /></MemoryRouter>);

    const table = await screen.findByRole('table');
    const actions = within(table).getByRole('button', { name: /More actions for/ });
    expect(within(table).queryByRole('button', { name: 'Edit' })).toBeNull();
    fireEvent.click(actions);
    const dialog = await screen.findByRole('dialog', { name: 'Pay period actions' });
    expect(within(dialog).getByRole('button', { name: 'Edit' })).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Delete' })).toBeTruthy();
  });

  it('suppresses every mutation action in both read-only row layouts', async () => {
    apiMocks.activeCompany = {
      id: 11,
      test_workspace_purpose: 'backup_snapshot',
      test_workspace_sealed_at: '2026-09-22T00:00:00Z',
    };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([editablePeriod]));

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);

    expect((await screen.findAllByText('Read only')).length).toBe(2);
    expect(screen.getAllByRole('button', { name: 'View' })).toHaveLength(2);
    for (const action of ['New Pay Period', 'Edit', 'Delete', 'Enter Hours', 'Recalculate', 'Approve', 'Commit']) {
      expect(screen.queryByRole('button', { name: action })).toBeNull();
    }
    expect(screen.queryByText('Payroll Workflow')).toBeNull();
  });

  it.each([
    { test_workspace: true, workspace_can_write: false },
    { test_workspace: true, workspace_can_write: true, test_workspace_expired: true },
    { test_workspace: true, workspace_can_write: true, test_workspace_archived_at: '2026-10-14T00:00:00Z' },
  ])('keeps both payroll-list layouts read-only for effective access %j', async (access) => {
    apiMocks.activeCompany = { id: 11, test_workspace_purpose: 'sandbox', ...access };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([editablePeriod]));
    render(<MemoryRouter><PayPeriods /></MemoryRouter>);
    expect(await screen.findAllByRole('button', { name: 'View' })).toHaveLength(2);
    for (const action of ['New Pay Period', 'Edit', 'Delete', 'Recalculate', 'Approve', 'Commit']) {
      expect(screen.queryByRole('button', { name: action })).toBeNull();
    }
    expect(apiMocks.payPeriodCreate).not.toHaveBeenCalled();
    expect(apiMocks.runPayroll).not.toHaveBeenCalled();
    expect(apiMocks.approve).not.toHaveBeenCalled();
  });

  it('retains an opened payroll draft through access loss without offering a submission', async () => {
    apiMocks.activeCompany = { id: 11, test_workspace: true, workspace_can_write: true };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({ pay_schedule_settings: { pay_schedule: { confirmation_status: 'pending' } } });
    const view = render(<MemoryRouter><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));
    fireEvent.change(await screen.findByLabelText('Notes (optional)'), { target: { value: 'Retained operator draft' } });
    apiMocks.activeCompany = { ...apiMocks.activeCompany, workspace_can_write: false };
    view.rerender(<MemoryRouter><PayPeriods /></MemoryRouter>);
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(apiMocks.payPeriodCreate).not.toHaveBeenCalled();
    apiMocks.activeCompany = { ...apiMocks.activeCompany, workspace_can_write: true };
    view.rerender(<MemoryRouter><PayPeriods /></MemoryRouter>);
    expect((await screen.findByLabelText('Notes (optional)') as HTMLTextAreaElement).value).toBe('Retained operator draft');
  });
});

it('warns at eight days in the pay-period forms and skips off-cycle runs', async () => {
  apiMocks.activeCompany = { id: 11 };
  apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([editablePeriod]));
  apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
  apiMocks.payScheduleGet.mockResolvedValue({ pay_schedule_settings: { pay_schedule: { period_rule: 'manual' } } });
  render(<MemoryRouter><PayPeriods /></MemoryRouter>);

  fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));
  let form = screen.getByRole('dialog');
  fireEvent.change(within(form).getByLabelText('End Date'), { target: { value: '2026-09-06' } });
  fireEvent.change(within(form).getByLabelText('Pay Date'), { target: { value: '2026-09-13' } });
  expect(within(form).queryByText(/22 GCA § 3201/)).toBeNull();
  fireEvent.change(within(form).getByLabelText('Pay Date'), { target: { value: '2026-09-14' } });
  expect(within(form).getByText(/8 days after the period ends/)).toBeTruthy();
  fireEvent.change(within(form).getByLabelText('Run purpose'), { target: { value: 'off_cycle_tips' } });
  expect(within(form).queryByText(/22 GCA § 3201/)).toBeNull();
  fireEvent.click(within(form).getByRole('button', { name: 'Cancel' }));

  const row = await screen.findByRole('row', { name: /Aug 24 – Sep 6/ });
  fireEvent.click(within(row).getByRole('button', { name: /More actions for/ }));
  fireEvent.click(within(await screen.findByRole('dialog', { name: 'Pay period actions' })).getByRole('button', { name: 'Edit' }));
  form = await screen.findByRole('dialog', { name: 'Edit Pay Period' });
  fireEvent.change(within(form).getByLabelText('Pay Date'), { target: { value: '2026-09-14' } });
  expect(within(form).getByText(/8 days after the period ends/)).toBeTruthy();
});

describe('fixed semimonthly paydays', () => {
  afterEach(() => vi.useRealTimers());

  it.each([
    ['2026-02-05', '2026-02-01', '2026-02-15', '2026-02-28'],
    ['2028-02-05', '2028-02-01', '2028-02-15', '2028-02-29'],
    ['2026-02-20', '2026-02-16', '2026-02-28', '2026-03-15'],
    ['2026-12-20', '2026-12-16', '2026-12-31', '2027-01-15'],
    ['2026-02-16T00:30:00+10:00', '2026-02-16', '2026-02-28', '2026-03-15'],
    ['2027-01-01T00:30:00+10:00', '2027-01-01', '2027-01-15', '2027-01-31'],
  ])('suggests the scheduled payday for %s without shifting weekends', async (today, start, end, payday) => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date(today.includes('T') ? today : `${today}T12:00:00+10:00`));
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({ pay_schedule_settings: { pay_schedule: {
      confirmation_status: 'confirmed', frequency: 'semimonthly', period_rule: 'semimonthly',
      pay_date_rule: 'semimonthly_15th_and_month_end',
    } } });

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));
    await waitFor(() => expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe(payday));
    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe(start);
    expect((screen.getByLabelText('End Date') as HTMLInputElement).value).toBe(end);
    expect(screen.getByText(/scheduled paydays are the 15th and month end/)).toBeTruthy();
  });
});

describe('payday rule', () => {
  afterEach(() => vi.useRealTimers());

  it("offers Spike's proposed Dec 31 payday, explains it, and sends the year-change confirmation", async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-20T12:00:00+10:00'));
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({ pay_schedule_settings: { pay_schedule: {
      confirmation_status: 'confirmed', frequency: 'biweekly', period_rule: 'biweekly', period_anchor_date: '2026-12-13',
      pay_date_rule: 'days_after_period_end', pay_date_offset_days: 6,
    } } });
    apiMocks.paydayProposal.mockResolvedValue({
      payday_decision: {
        scheduled_on: '2027-01-01', pay_on: '2026-12-31', status: 'needs_decision', rule: 'keep_in_calendar_year',
        rule_label: 'Previous business day, keeping the pay count in the calendar year', calendar: 'fed_and_guam',
        closure: "New Year's Day", reason: "Fri Jan 1, 2027 is New Year's Day, a bank holiday. The next business day is past the 7-day limit.",
        year_change: true, requires_confirmation: true, previous_on: '2026-12-31', next_on: '2027-01-04',
        limit_on: '2027-01-02', floor_on: '2026-12-27', period_end: '2026-12-26',
      },
      pay_count: { year: 2026, count: 27, expected_count: 26, flags: [{
        code: 'extra_payday', year: 2026, count: 27, expected: 26, message: '2026 has 27 biweekly pay dates instead of 26.',
        salary_choice: 'Salaried pay is not changed automatically.',
      }] },
    });
    apiMocks.payPeriodCreate.mockResolvedValue({ pay_period: { id: 99 } });

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));
    await waitFor(() => expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe('2026-12-31'));
    expect(apiMocks.paydayProposal).toHaveBeenCalledWith('2026-12-13', '2026-12-26');
    const notice = await screen.findByRole('status', { name: 'Payday rule' });
    expect(within(notice).getByText(/New Year's Day/)).toBeTruthy();
    expect(within(notice).getByText(/2026 has 27 biweekly pay dates/)).toBeTruthy();

    const form = screen.getByRole('dialog', { name: /New Pay Period|Create Pay Period/ });
    fireEvent.submit(within(form).getByLabelText('Pay Date').closest('form') as HTMLFormElement);
    expect(await screen.findByText(/Confirm the pay date under Pay Date/)).toBeTruthy();
    expect(apiMocks.payPeriodCreate).not.toHaveBeenCalled();

    fireEvent.click(within(notice).getByRole('checkbox', { name: /These wages count in 2026/ }));
    // Changing the period clears a confirmation given for the old one.
    fireEvent.change(within(form).getByLabelText('End Date'), { target: { value: '2026-12-27' } });
    await waitFor(() => expect(apiMocks.paydayProposal).toHaveBeenCalledWith('2026-12-13', '2026-12-27'));
    const refreshed = await screen.findByRole('status', { name: 'Payday rule' });
    expect((within(refreshed).getByRole('checkbox', { name: /These wages count in 2026/ }) as HTMLInputElement).checked).toBe(false);
    fireEvent.change(within(form).getByLabelText('End Date'), { target: { value: '2026-12-26' } });
    const restored = await screen.findByRole('status', { name: 'Payday rule' });
    await waitFor(() => expect(apiMocks.paydayProposal).toHaveBeenLastCalledWith('2026-12-13', '2026-12-26'));
    fireEvent.click(within(restored).getByRole('checkbox', { name: /These wages count in 2026/ }));
    fireEvent.submit(within(form).getByLabelText('Pay Date').closest('form') as HTMLFormElement);
    await waitFor(() => expect(apiMocks.payPeriodCreate).toHaveBeenCalledWith(expect.objectContaining({ pay_date: '2026-12-31' }), true));
  });
});

it.each(['desktop', 'phone'])('opens the source acknowledgement worksheet instead of quick-calculating missing coverage on %s', async layout => {
  vi.clearAllMocks();
  apiMocks.activeCompany = { id: 11 };
  apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([{ ...editablePeriod, test_workspace_role: undefined, parallel_run: false }]));
  apiMocks.payPeriodGet.mockResolvedValue({ pay_period: { ...editablePeriod, time_tracking: { aire_calendar: { enabled: true, cutoff_at: '2026-10-22T07:00:00Z' }, linked_aire_records: [] } } });
  render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><Routes>
    <Route path="/companies/11/pay-runs" element={<PayPeriods />} />
    <Route path="/companies/11/pay-runs/12/work" element={<p>Review hours and acknowledge source coverage</p>} />
  </Routes></MemoryRouter>);
  const container = await screen.findByRole(layout === 'desktop' ? 'row' : 'group', { name: layout === 'desktop' ? /Aug 24 – Sep 6, 2026/ : 'Pay period Aug 24 – Sep 6, 2026' });
  if (layout === 'desktop') fireEvent.click(within(container).getByRole('button', { name: /More actions for/ }));
  const actions = layout === 'desktop' ? await screen.findByRole('dialog', { name: 'Pay period actions' }) : container;
  fireEvent.click(within(actions).getByRole('button', { name: /Recalculate/ }));
  expect(await screen.findByText('Review hours and acknowledge source coverage')).toBeTruthy();
  expect(apiMocks.runPayroll).not.toHaveBeenCalled();
});


describe('PayPeriods delete confirmation', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.activeCompany = { id: 11, name: 'Local Payroll QA' };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([editablePeriod]));
    apiMocks.payPeriodDelete.mockResolvedValue(undefined);
  });

  const openDelete = async (employeeCount = 2, hours = 0) => {
    apiMocks.payPeriodGet.mockResolvedValue({ pay_period: {
      ...editablePeriod, employee_count: employeeCount,
      payroll_items: [{ id: 1, hours_worked: hours }],
    } });
    render(<FeedbackProvider><MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter></FeedbackProvider>);
    fireEvent.click((await screen.findAllByRole('button', { name: 'Delete' }))[0]);
    return screen.findByRole('dialog', { name: 'Delete unfinished pay run?' });
  };

  it.each([[10, 0], [2, 0.25]])('requires acknowledgement for %s employees and %s hours, then names the deleted run', async (count, hours) => {
    const dialog = await openDelete(count, hours);
    expect(dialog.textContent).toContain('Local Payroll QA');
    expect(dialog.textContent).toContain('Aug 24 – Sep 6, 2026');
    expect(dialog.textContent).toContain('Sep 10, 2026');
    expect(dialog.textContent).toContain('Calculated');
    expect(dialog.textContent).toContain('$3,086.25');
    expect(dialog.textContent).toContain('permanently deletes this unfinished run and its entered hours');
    const submit = within(dialog).getByRole('button', { name: 'Delete pay run' }) as HTMLButtonElement;
    expect(submit.disabled).toBe(true);
    fireEvent.click(submit);
    expect(apiMocks.payPeriodDelete).not.toHaveBeenCalled();
    fireEvent.click(within(dialog).getByRole('checkbox', { name: 'I understand this deletes the entered hours' }));
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    fireEvent.click(submit);
    await waitFor(() => expect(apiMocks.payPeriodDelete).toHaveBeenCalledExactlyOnceWith(12));
    expect(await screen.findByText(/Deleted Local Payroll QA — Aug 24 – Sep 6, 2026/)).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.queryByRole('button', { name: 'Delete' })).toBeNull();
  });

  it('allows a small run without hours, but Cancel leaves it untouched', async () => {
    const dialog = await openDelete(9, 0);
    expect(within(dialog).queryByRole('checkbox')).toBeNull();
    expect((within(dialog).getByRole('button', { name: 'Delete pay run' }) as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    expect(apiMocks.payPeriodDelete).not.toHaveBeenCalled();
    expect(screen.getAllByRole('button', { name: 'Delete' })).toHaveLength(1);
  });

  it('resets the checkbox on cancel and preserves the run after a server refusal', async () => {
    let dialog = await openDelete(66, 2898.16);
    fireEvent.click(within(dialog).getByRole('checkbox'));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    fireEvent.click(screen.getAllByRole('button', { name: 'Delete' })[0]);
    dialog = await screen.findByRole('dialog');
    expect((within(dialog).getByRole('checkbox') as HTMLInputElement).checked).toBe(false);
    fireEvent.click(within(dialog).getByRole('checkbox'));
    apiMocks.payPeriodDelete.mockRejectedValue(new Error('This run was approved before. Keep it and correct it instead.'));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Delete pay run' }));
    expect(await screen.findByText(/This run was approved before/)).toBeTruthy();
    expect(screen.getByRole('dialog')).toBeTruthy();
    expect(screen.queryByText(/Deleted Local Payroll QA/)).toBeNull();
  });

  it('dismisses the published success notice before a later refused deletion', async () => {
    const secondPeriod = { ...editablePeriod, id: 13, key: 'native:13' };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([editablePeriod, secondPeriod]));
    apiMocks.payPeriodGet.mockImplementation((id: number) => Promise.resolve({ pay_period: {
      ...(id === 12 ? editablePeriod : secondPeriod), payroll_items: [{ id, hours_worked: 0 }],
    } }));
    render(<FeedbackProvider><ActionFeedback tone="success" message="Employee saved." /><MemoryRouter><PayPeriods /></MemoryRouter></FeedbackProvider>);
    fireEvent.click((await screen.findAllByRole('button', { name: 'Delete' }))[0]);
    let dialog = await screen.findByRole('dialog');
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([secondPeriod]));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Delete pay run' }));
    const success = await screen.findByText(/Deleted Local Payroll QA/);
    fireEvent.mouseEnter(success.closest('[data-feedback-tone]')!);
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    fireEvent.click(screen.getAllByRole('button', { name: 'Delete' })[0]);
    dialog = await screen.findByRole('dialog');
    apiMocks.payPeriodDelete.mockRejectedValue(new Error('This run was approved before. Keep it and correct it instead.'));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Delete pay run' }));
    expect(await screen.findByText(/This run was approved before/)).toBeTruthy();
    expect(screen.queryByText(/Deleted Local Payroll QA/)).toBeNull();
    expect(screen.getByRole('dialog')).toBeTruthy();
    expect(apiMocks.payPeriodDelete.mock.calls).toEqual([[12], [13]]);
    expect(screen.getByText('Employee saved.')).toBeTruthy();
  });

  it('fails closed when current run details cannot load', async () => {
    apiMocks.payPeriodGet.mockRejectedValue(new Error('Could not load the run'));
    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click((await screen.findAllByRole('button', { name: 'Delete' }))[0]);
    expect(await screen.findByText('Could not load the run')).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(apiMocks.payPeriodDelete).not.toHaveBeenCalled();
  });
});

describe('PayPeriods check numbering', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.payScheduleGet.mockResolvedValue({ pay_schedule: null });
    apiMocks.companyGet.mockResolvedValue({ company: { id: 11, next_check_number: 22026 } });
  });

  const openNewPayPeriod = async () => {
    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));
    return (await screen.findByLabelText(/Starting Check Number/)) as HTMLInputElement;
  };

  it('lets a user with the client check-settings grant set the starting check number', async () => {
    apiMocks.activeCompany = { id: 11, client_capabilities: ['manage_client_check_settings'] };
    expect((await openNewPayPeriod()).disabled).toBe(false);
  });

  it('disables the starting check number without the client grant', async () => {
    apiMocks.activeCompany = { id: 11, client_capabilities: [] };
    const input = await openNewPayPeriod();
    expect(input.disabled).toBe(true);
    expect(screen.getByText(/A manager or admin can change the starting check number/)).toBeTruthy();
  });

  it('reviews check numbering before committing from the list', async () => {
    apiMocks.activeCompany = { id: 11, client_capabilities: [] };
    const approved = { ...editablePeriod, status: 'approved' as const, parallel_run: false, test_workspace_role: null };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([approved]));
    apiMocks.payPeriodGet.mockResolvedValue({ pay_period: {
      id: 12, company_id: 11, status: 'approved', start_date: '2026-08-24', end_date: '2026-09-06', pay_date: '2026-09-10',
      correction_status: null, compliance_warnings: [],
      check_number_summary: { next_check_number: 1001, last_used_check_number: 5000, can_change: false },
      payroll_items: [{ id: 1, net_pay: '90.00', payment_delivery_method: 'paper_check', payroll_included: true }],
    } });
    apiMocks.commit.mockResolvedValue({});
    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);

    fireEvent.click((await screen.findAllByRole('button', { name: 'Commit' }))[0]);
    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByText(/Paper checks will be numbered from 1001/)).toBeTruthy();
    expect(within(dialog).getByRole('alert').textContent).toMatch(/at or below the last one used \(5000\)/);
    expect(apiMocks.commit).not.toHaveBeenCalled();
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm commit' }));
    await waitFor(() => expect(apiMocks.commit).toHaveBeenCalledWith(12, { acknowledged_outstanding_file_request_ids: [], acknowledged_outstanding_file_request_states: [], expected_next_check_number: 1001 }));
  });
});

describe('PayPeriods final paycheck query parameters', () => {
  function LocationQuery() {
    return <output aria-label="PayPeriods query">{useLocation().search}</output>;
  }

  function NavigateToFinal() {
    const navigate = useNavigate();
    return <button type="button" onClick={() => navigate('/companies/11/pay-runs?new_final=1')}>Open final from link</button>;
  }

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { id: 11, next_check_number: 1001 } });
  });

  it('ignores a pending regular schedule request after opening new_final=1', async () => {
    let resolveSchedule!: (value: unknown) => void;
    apiMocks.payScheduleGet.mockImplementationOnce(() => new Promise((resolve) => { resolveSchedule = resolve; }));

    render(
      <MemoryRouter initialEntries={['/companies/11/pay-runs']}>
        <NavigateToFinal />
        <PayPeriods />
      </MemoryRouter>,
    );

    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));
    expect(await screen.findByText('Loading this client’s pay-schedule rules…')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Open final from link' }));
    await waitFor(() => expect((screen.getByLabelText('Run purpose') as HTMLSelectElement).value).toBe('final'));
    expect(screen.queryByText('Loading this client’s pay-schedule rules…')).toBeNull();

    await act(async () => {
      resolveSchedule({
        pay_schedule_settings: {
          pay_schedule: {
            confirmation_status: 'confirmed',
            frequency: 'semimonthly',
            period_rule: 'semimonthly',
            pay_date_rule: 'semimonthly_15th_and_month_end',
          },
        },
      });
    });

    expect((screen.getByLabelText('Run purpose') as HTMLSelectElement).value).toBe('final');
    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe('');
    expect(screen.queryByText(/boundary rule applied/)).toBeNull();
  });

  it('consumes competing new_after when opening new_final=1 while preserving unrelated parameters and new_after-only flow', async () => {
    render(
      <MemoryRouter initialEntries={['/companies/11/pay-runs?new_final=1&new_after=2026-10-31&year=2026']}>
        <LocationQuery />
        <PayPeriods />
      </MemoryRouter>,
    );

    await waitFor(() => expect(screen.getByLabelText('PayPeriods query').textContent).toBe('?year=2026'));
    expect((screen.getByLabelText('Run purpose') as HTMLSelectElement).value).toBe('final');
    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe('');
    expect((screen.getByRole('checkbox', { name: /Include ordinary base salary/ }) as HTMLInputElement).checked).toBe(false);
    expect((screen.getByRole('checkbox', { name: /Include recurring employee setup/ }) as HTMLInputElement).checked).toBe(false);

    cleanup();
    render(
      <MemoryRouter initialEntries={['/companies/11/pay-runs?new_after=2026-10-31&year=2026']}>
        <LocationQuery />
        <PayPeriods />
      </MemoryRouter>,
    );

    await waitFor(() => expect(screen.getByLabelText('PayPeriods query').textContent).toBe('?year=2026'));
    expect((screen.getByLabelText('Run purpose') as HTMLSelectElement).value).toBe('regular');
    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe('2026-11-01');
    expect((screen.getByRole('checkbox', { name: /Include ordinary base salary/ }) as HTMLInputElement).checked).toBe(true);
    expect((screen.getByRole('checkbox', { name: /Include recurring employee setup/ }) as HTMLInputElement).checked).toBe(true);
  });

  it.each([
    ['flips an AIRE warning to Publish cutoff', 'needs_publication', 'Publish cutoff'],
    ['clears a native timekeeping warning', null, null],
  ] as const)('after Create pay run succeeds, %s', async (_label, nextState, nextButton) => {
    const alert = {
      key: '11:2026-11-16:2026-11-30', company_id: 11, company_name: 'Coral Reef Cleaning', source_kind: nextState ? 'calendar_source' : 'native_timekeeping',
      source_name: nextState ? 'AIRE time tracking' : 'Timekeeping', state: 'needs_pay_run', publication_status: 'none', recovery: null, start_date: '2026-11-16', end_date: '2026-11-30',
      pay_date: '2026-12-15', cutoff_at: '2026-12-07T17:00:00+10:00', warn_from: '2026-12-02T17:00:00+10:00', lead_days: 5, pay_period_id: null,
      dates_provisional: true, create_blocked: false, schedule_blocker: null, publish_blocker: null, publication_error: null, connected_payroll_enabled: true, can_publish: false,
    };
    apiMocks.readiness.mockReset();
    apiMocks.payPeriodCreate.mockReset();
    apiMocks.paydayProposal.mockResolvedValue({ payday_decision: null });
    apiMocks.readiness
      .mockResolvedValueOnce({ data: [alert], meta: { lead_days: 5 } })
      .mockResolvedValueOnce({ data: nextState ? [{ ...alert, state: nextState, pay_period_id: 99, dates_provisional: false, can_publish: true }] : [], meta: { lead_days: 5 } });
    apiMocks.payPeriodCreate.mockResolvedValue({ pay_period: { id: 99 } });
    render(
      <MemoryRouter initialEntries={['/companies/11/pay-runs?new_regular=2026-11-16_2026-11-30_2026-12-15']}>
        <PayPeriods />
      </MemoryRouter>,
    );

    expect(await screen.findByRole('button', { name: 'Create pay run' })).toBeTruthy();
    const form = await screen.findByRole('dialog', { name: /New Pay Period|Create Pay Period/ });
    fireEvent.submit(within(form).getByLabelText('Pay Date').closest('form') as HTMLFormElement);

    await waitFor(() => expect(apiMocks.payPeriodCreate).toHaveBeenCalledWith(expect.objectContaining({ start_date: '2026-11-16', end_date: '2026-11-30' }), false));
    await waitFor(() => expect(apiMocks.readiness).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Create pay run' })).toBeNull());
    if (nextButton) expect(screen.getByRole('button', { name: nextButton })).toBeTruthy();
    else expect(screen.queryByText(/not ready/)).toBeNull();
  });

  // Round 4 item 1: only a regular run marks its cycle created.
  it('keeps Create pay run for the cycle after a bonus on the same payday', async () => {
    apiMocks.readiness.mockReset();
    apiMocks.payPeriodCreate.mockReset();
    apiMocks.paydayProposal.mockResolvedValue({ payday_decision: null });
    const alert = {
      key: '11:2026-11-16:2026-11-30', company_id: 11, company_name: 'Coral Reef Cleaning', source_kind: 'calendar_source', source_name: 'AIRE time tracking',
      state: 'needs_pay_run', publication_status: 'none', recovery: null, start_date: '2026-11-16', end_date: '2026-11-30', pay_date: '2026-12-15',
      cutoff_at: '2026-12-07T17:00:00+10:00', warn_from: '2026-12-02T17:00:00+10:00', lead_days: 5, pay_period_id: null, dates_provisional: true,
      create_blocked: false, create_prerequisite: null, schedule_blocker: null, publish_blocker: null, publication_error: null, connected_payroll_enabled: true, can_publish: false,
    };
    let resolveRefresh!: (value: unknown) => void;
    apiMocks.readiness
      .mockResolvedValueOnce({ data: [alert], meta: { lead_days: 5 } })
      .mockImplementationOnce(() => new Promise(resolve => { resolveRefresh = resolve; }));
    apiMocks.payPeriodCreate.mockResolvedValue({ pay_period: { id: 99 } });
    render(
      <MemoryRouter initialEntries={['/companies/11/pay-runs?new_regular=2026-11-16_2026-11-30_2026-12-15']}>
        <PayPeriods />
      </MemoryRouter>,
    );
    const form = await screen.findByRole('dialog', { name: /New Pay Period|Create Pay Period/ });
    fireEvent.change(within(form).getByLabelText('Run purpose'), { target: { value: 'bonus' } });
    const bonusPayday = within(form).getByLabelText('Bonus payday');
    fireEvent.change(bonusPayday, { target: { value: '2026-12-15' } });
    fireEvent.submit(bonusPayday.closest('form') as HTMLFormElement);

    await waitFor(() => expect(apiMocks.payPeriodCreate).toHaveBeenCalledWith(expect.objectContaining({ run_purpose: 'bonus' }), false));
    await waitFor(() => expect(apiMocks.readiness).toHaveBeenCalledTimes(2));
    expect(screen.getByRole('button', { name: 'Create pay run' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Pay run created' })).toBeNull();
    await act(async () => { resolveRefresh({ data: [alert], meta: { lead_days: 5 } }); });
  });

  it('opens a regular pay run with the scheduled dates from a not-ready warning', async () => {
    render(
      <MemoryRouter initialEntries={['/companies/11/pay-runs?new_regular=2026-11-16_2026-11-30_2026-12-15&year=2026']}>
        <LocationQuery />
        <PayPeriods />
      </MemoryRouter>,
    );

    await waitFor(() => expect(screen.getByLabelText('PayPeriods query').textContent).toBe('?year=2026'));
    expect((screen.getByLabelText('Run purpose') as HTMLSelectElement).value).toBe('regular');
    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe('2026-11-16');
    expect((screen.getByLabelText('End Date') as HTMLInputElement).value).toBe('2026-11-30');
    expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe('2026-12-15');
    expect(screen.getByText('Dates from this client’s confirmed pay schedule. Check them, then create the pay run.')).toBeTruthy();
  });
});

describe('twice a month on set weekdays (New Pay Period defaults)', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(() => vi.useRealTimers());

  const nthWeekdaySchedule = {
    confirmation_status: 'confirmed',
    frequency: 'semimonthly',
    period_rule: 'semimonthly_nth_weekdays',
    semimonthly_weekday: 3,
    semimonthly_first_ordinal: 2,
    semimonthly_second_ordinal: 4,
    pay_date_rule: 'days_after_period_end',
    pay_date_offset_days: 0,
  };

  it('prefills a 21-day period from suggested_period with short plain scheduleContext', async () => {
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({
      pay_schedule_settings: {
        pay_schedule: nthWeekdaySchedule,
        suggested_period: {
          start_date: '2026-04-23',
          end_date: '2026-05-13',
          pay_date: '2026-05-13',
        },
      },
    });
    apiMocks.paydayProposal.mockResolvedValue({
      payday_decision: {
        scheduled_on: '2026-05-13',
        pay_on: '2026-05-13',
        status: 'on_schedule',
        rule: 'next_business_day',
        rule_label: 'Next business day (within 7 days of the period end)',
        calendar: 'fed_and_guam',
        closure: null,
        reason: null,
        year_change: false,
        requires_confirmation: false,
        previous_on: null,
        next_on: null,
        limit_on: '2026-05-20',
        floor_on: '2026-05-13',
        period_end: '2026-05-13',
      },
    });

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));

    await waitFor(() => expect((screen.getByLabelText('End Date') as HTMLInputElement).value).toBe('2026-05-13'));
    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe('2026-04-23');
    expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe('2026-05-13');
    expect(apiMocks.paydayProposal).toHaveBeenCalledWith('2026-04-23', '2026-05-13');
    expect(screen.getByText('Confirmed: dates filled from your schedule (2nd & 4th Wednesday).')).toBeTruthy();

    const dialog = screen.getByRole('dialog');
    expect(dialog.textContent ?? '').not.toMatch(/\b(ordinal|cadence|anchor|offset)\b/i);
  });

  it('jumps across a 5th Wednesday into the next month 21-day period', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-30T12:00:00+10:00'));
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({
      pay_schedule_settings: {
        pay_schedule: nthWeekdaySchedule,
        suggested_period: {
          start_date: '2026-12-24',
          end_date: '2027-01-13',
          pay_date: '2027-01-13',
        },
      },
    });
    apiMocks.paydayProposal.mockResolvedValue({ payday_decision: null });

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));

    await waitFor(() => expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe('2027-01-13'));
    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe('2026-12-24');
    expect((screen.getByLabelText('End Date') as HTMLInputElement).value).toBe('2027-01-13');
    expect(screen.getByText('Confirmed: dates filled from your schedule (2nd & 4th Wednesday).')).toBeTruthy();
  });

  it('prefixes Needs confirmation when an nth-weekday schedule is not yet confirmed', async () => {
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({
      pay_schedule_settings: {
        pay_schedule: { ...nthWeekdaySchedule, confirmation_status: 'needs_confirmation' },
        suggested_period: {
          start_date: '2026-12-10',
          end_date: '2026-12-23',
          pay_date: '2026-12-23',
        },
      },
    });
    apiMocks.paydayProposal.mockResolvedValue({ payday_decision: null });

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));

    await waitFor(() => expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe('2026-12-23'));
    expect(screen.getByText('Needs confirmation: dates filled from your schedule (2nd & 4th Wednesday).')).toBeTruthy();
  });

  it('shows the plain holiday-shift scheduleContext line when payday moves for a bank holiday', async () => {
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({
      pay_schedule_settings: {
        pay_schedule: nthWeekdaySchedule,
        suggested_period: {
          start_date: '2026-10-29',
          end_date: '2026-11-11',
          pay_date: '2026-11-12',
        },
      },
    });
    apiMocks.paydayProposal.mockResolvedValue({
      payday_decision: {
        scheduled_on: '2026-11-11',
        pay_on: '2026-11-12',
        status: 'shifted',
        rule: 'next_business_day',
        rule_label: 'Next business day (within 7 days of the period end)',
        calendar: 'fed_and_guam',
        closure: 'Veterans Day',
        reason: 'Wed Nov 11, 2026 is Veterans Day, a bank holiday. Moved to the next business day.',
        year_change: false,
        requires_confirmation: false,
        previous_on: '2026-11-10',
        next_on: '2026-11-12',
        limit_on: '2026-11-18',
        floor_on: '2026-11-11',
        period_end: '2026-11-11',
      },
    });

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));

    await waitFor(() => expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe('2026-11-12'));
    expect(screen.getByText('Confirmed: dates filled from your schedule. Pay date moved for a bank holiday — check Pay Date below.')).toBeTruthy();
  });

  it('preserves manual entry without regenerating a rejected period when suggested_period is null', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2026-12-30T12:00:00+10:00'));
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({
      pay_schedule_settings: {
        pay_schedule: {
          ...nthWeekdaySchedule,
          effective_on: '2026-01-01',
          ends_on: '2026-12-31',
        },
        suggested_period: null,
      },
    });

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));

    expect(await screen.findByText('Confirmed: no scheduled pay period is available for this date. Enter and verify the pay period dates manually.')).toBeTruthy();
    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText('End Date') as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe('');
    expect(apiMocks.paydayProposal).not.toHaveBeenCalled();
  });

  it('says entered dates were kept instead of schedule-filled when the operator edits dates while paydayProposal is pending', async () => {
    let resolveProposal!: (value: unknown) => void;
    apiMocks.activeCompany = { id: 11 };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({
      pay_schedule_settings: {
        pay_schedule: nthWeekdaySchedule,
        suggested_period: {
          start_date: '2026-10-29',
          end_date: '2026-11-11',
          pay_date: '2026-11-12',
        },
      },
    });
    apiMocks.paydayProposal.mockImplementationOnce(() => new Promise((resolve) => { resolveProposal = resolve; }));

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'New Pay Period' }));
    await waitFor(() => expect(apiMocks.paydayProposal).toHaveBeenCalledWith('2026-10-29', '2026-11-11'));

    // Operator enters manual dates before paydayProposal resolves
    fireEvent.change(screen.getByLabelText('Start Date'), { target: { value: '2026-11-01' } });
    fireEvent.change(screen.getByLabelText('End Date'), { target: { value: '2026-11-15' } });
    fireEvent.change(screen.getByLabelText('Pay Date'), { target: { value: '2026-11-18' } });

    await act(async () => {
      resolveProposal({
        payday_decision: {
          scheduled_on: '2026-11-11',
          pay_on: '2026-11-12',
          status: 'shifted',
          rule: 'next_business_day',
          rule_label: 'Next business day (within 7 days of the period end)',
          calendar: 'fed_and_guam',
          closure: 'Veterans Day',
          reason: 'Wed Nov 11, 2026 is Veterans Day, a bank holiday. Moved to the next business day.',
          year_change: false,
          requires_confirmation: false,
          previous_on: '2026-11-10',
          next_on: '2026-11-12',
          limit_on: '2026-11-18',
          floor_on: '2026-11-11',
          period_end: '2026-11-11',
        },
      });
    });

    expect((screen.getByLabelText('Start Date') as HTMLInputElement).value).toBe('2026-11-01');
    expect((screen.getByLabelText('End Date') as HTMLInputElement).value).toBe('2026-11-15');
    expect((screen.getByLabelText('Pay Date') as HTMLInputElement).value).toBe('2026-11-18');
    expect(screen.getByText('Confirmed: your entered dates were kept.')).toBeTruthy();
    expect(screen.queryByText(/dates filled from your schedule/i)).toBeNull();
  });
});

describe('PayPeriods live refresh', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.activeCompany = { id: 11 };
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it('silently polls every 60s to update payroll run statuses and ignores background failures without flashing loading or errors', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const draftPeriod: PayrollHistoryRecord = { ...editablePeriod, status: 'draft', test_workspace_role: null, parallel_run: false };
    const approvedPeriod: PayrollHistoryRecord = { ...draftPeriod, status: 'approved' };

    apiMocks.payrollHistoryList
      .mockResolvedValueOnce(historyResponse([draftPeriod]))
      .mockResolvedValueOnce(historyResponse([approvedPeriod]))
      .mockRejectedValueOnce(new Error('Background payroll refresh failed'));

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);

    expect(await screen.findByRole('row', { name: /Aug 24 – Sep 6, 2026/ })).toBeTruthy();
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(1);

    // 59s elapsed -> no poll yet
    await act(async () => {
      await vi.advanceTimersByTimeAsync(59_000);
    });
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(1);

    // 60s elapsed -> silent refresh updates status to Approved without flashing Loading...
    await act(async () => {
      await vi.advanceTimersByTimeAsync(1_000);
    });
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(2);
    expect(screen.queryByText('Loading...')).toBeNull();
    const updatedRow = await screen.findByRole('row', { name: /Aug 24 – Sep 6, 2026/ });
    expect(within(updatedRow).getByText('Approved')).toBeTruthy();

    // Next 60s poll fails silently -> existing rows stay intact and no error banner appears
    await act(async () => {
      await vi.advanceTimersByTimeAsync(60_000);
    });
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(3);
    expect(screen.getByRole('row', { name: /Aug 24 – Sep 6, 2026/ })).toBeTruthy();
    expect(screen.queryByText('Background payroll refresh failed')).toBeNull();
  });

  it('pauses live polling while the New Pay Period modal is open and resumes once closed', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const draftPeriod: PayrollHistoryRecord = { ...editablePeriod, status: 'draft', test_workspace_role: null, parallel_run: false };
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([draftPeriod]));
    apiMocks.companyGet.mockResolvedValue({ company: { next_check_number: 1001 } });
    apiMocks.payScheduleGet.mockResolvedValue({
      pay_schedule_settings: {
        pay_schedule: {
          frequency: 'biweekly',
          period_rule: 'manual',
          pay_date_rule: 'manual',
          confirmation_status: 'confirmed',
        },
      },
    });

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
    expect(await screen.findByRole('row', { name: /Aug 24 – Sep 6, 2026/ })).toBeTruthy();
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: 'New Pay Period' }));
    expect(await screen.findByRole('dialog')).toBeTruthy();

    await act(async () => {
      await vi.advanceTimersByTimeAsync(180_000);
    });
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(1);

    await act(async () => {
      await vi.advanceTimersByTimeAsync(60_000);
    });
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(2);
  });
});

describe('PayPeriods usability 4a-ii', () => {
  const livePeriod = { ...editablePeriod, parallel_run: false, test_workspace_role: null };

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.activeCompany = { id: 11 };
    apiMocks.paydayProposal.mockResolvedValue({ payday_decision: null });
  });

  it('holds the rows until the notice above them has loaded, so a click never lands on a row that moved', async () => {
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([livePeriod]));
    let resolveReadiness!: (value: unknown) => void;
    apiMocks.readiness.mockImplementationOnce(() => new Promise(resolve => { resolveReadiness = resolve; }));

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><FeedbackProvider><PayPeriods /></FeedbackProvider></MemoryRouter>);

    await waitFor(() => expect(apiMocks.payrollHistoryList).toHaveBeenCalled());
    await act(async () => { await Promise.resolve(); });
    expect(screen.getByText('Loading pay periods')).toBeTruthy();
    expect(screen.queryAllByRole('button', { name: 'View' })).toHaveLength(0);

    await act(async () => { resolveReadiness({ data: [], meta: { lead_days: 5 } }); });
    expect((await screen.findAllByRole('button', { name: 'View' })).length).toBeGreaterThan(0);
    expect(screen.queryByText('Loading pay periods')).toBeNull();
  });

  it('shows the rows when the notice above them fails to load', async () => {
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([livePeriod]));
    apiMocks.readiness.mockRejectedValueOnce(new Error('Readiness unavailable'));

    render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><FeedbackProvider><PayPeriods /></FeedbackProvider></MemoryRouter>);

    expect((await screen.findAllByRole('button', { name: 'View' })).length).toBeGreaterThan(0);
    expect(screen.queryByText('Loading pay periods')).toBeNull();
  });

  it('holds the rows at most 2.5 seconds for a notice that never answers', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([livePeriod]));
      apiMocks.readiness.mockImplementationOnce(() => new Promise(() => {}));

      render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><FeedbackProvider><PayPeriods /></FeedbackProvider></MemoryRouter>);
      await waitFor(() => expect(apiMocks.payrollHistoryList).toHaveBeenCalled());
      await act(async () => { await vi.advanceTimersByTimeAsync(2_000); });
      expect(screen.getByText('Loading pay periods')).toBeTruthy();
      expect(screen.queryAllByRole('button', { name: 'View' })).toHaveLength(0);

      await act(async () => { await vi.advanceTimersByTimeAsync(600); });
      expect(screen.queryAllByRole('button', { name: 'View' }).length).toBeGreaterThan(0);
    } finally {
      vi.useRealTimers();
    }
  });

  it('waits for the notices again when staff go to another client and come back', async () => {
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([livePeriod]));
    const view = render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><FeedbackProvider><PayPeriods /></FeedbackProvider></MemoryRouter>);
    expect((await screen.findAllByRole('button', { name: 'View' })).length).toBeGreaterThan(0);

    apiMocks.activeCompanyId = 12;
    apiMocks.activeCompany = { id: 12 };
    view.rerender(<MemoryRouter initialEntries={['/companies/12/pay-runs']}><FeedbackProvider><PayPeriods /></FeedbackProvider></MemoryRouter>);
    await waitFor(() => expect(apiMocks.readiness).toHaveBeenCalledWith({ company_id: 12 }));

    let finishBack!: (value: unknown) => void;
    apiMocks.readiness.mockImplementationOnce(() => new Promise(resolve => { finishBack = resolve; }));
    apiMocks.activeCompanyId = 11;
    apiMocks.activeCompany = { id: 11 };
    view.rerender(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><FeedbackProvider><PayPeriods /></FeedbackProvider></MemoryRouter>);
    await waitFor(() => expect(apiMocks.readiness).toHaveBeenLastCalledWith({ company_id: 11 }));
    await act(async () => { await Promise.resolve(); });
    expect(screen.queryAllByRole('button', { name: 'View' })).toHaveLength(0);

    await act(async () => { finishBack({ data: [], meta: { lead_days: 5 } }); });
    expect((await screen.findAllByRole('button', { name: 'View' })).length).toBeGreaterThan(0);
  });

  it('accepts a one-day bonus run and still refuses a one-day regular run', async () => {
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([]));
    apiMocks.payPeriodCreate.mockReset();
    apiMocks.payPeriodCreate.mockResolvedValue({ pay_period: { id: 99 } });

    render(
      <MemoryRouter initialEntries={['/companies/11/pay-runs?new_regular=2026-12-24_2026-12-24_2026-12-24']}>
        <FeedbackProvider><PayPeriods /></FeedbackProvider>
      </MemoryRouter>,
    );
    const form = await screen.findByRole('dialog', { name: /New Pay Period|Create Pay Period/ });
    fireEvent.submit(within(form).getByLabelText('Pay Date').closest('form') as HTMLFormElement);

    expect((await screen.findAllByText(/Only a bonus, commission or off-cycle tips run can be a single day/)).length).toBeGreaterThan(0);
    expect(apiMocks.payPeriodCreate).not.toHaveBeenCalled();

    fireEvent.change(within(form).getByLabelText('Run purpose'), { target: { value: 'bonus' } });
    expect(within(form).queryByLabelText('Start Date')).toBeNull();
    expect(within(form).queryByLabelText('End Date')).toBeNull();
    const bonusPayday = within(form).getByLabelText('Bonus payday');
    expect(bonusPayday).toHaveProperty('value', '');
    fireEvent.change(bonusPayday, { target: { value: '2026-12-24' } });
    expect(within(form).getByText('Pay period: Dec 24, 2026 (one day).')).toBeTruthy();
    fireEvent.submit(bonusPayday.closest('form') as HTMLFormElement);

    await waitFor(() => expect(apiMocks.payPeriodCreate).toHaveBeenCalledWith(
      expect.objectContaining({ run_purpose: 'bonus', start_date: '2026-12-24', end_date: '2026-12-24' }), false,
    ));
  });
});

it('lists the client decision before the firm status in both layouts', async () => {
  apiMocks.activeCompany = { id: 11 };
  apiMocks.payrollHistoryList.mockResolvedValue(historyResponse([{ ...editablePeriod, status: 'approved' }]));
  apiMocks.clientReview.mockResolvedValueOnce({
    client_approval_required: true,
    payroll_review: { status: 'changes_requested', change_request_open: true },
  });
  render(<MemoryRouter initialEntries={['/companies/11/pay-runs']}><PayPeriods /></MemoryRouter>);
  expect(await screen.findAllByText('Client asked for changes')).toHaveLength(2);
  for (const label of screen.getAllByText('Client asked for changes')) {
    expect(label.nextElementSibling?.textContent).toBe('Approved by your firm');
  }
  expect(apiMocks.clientReview).toHaveBeenCalledWith(12, 11, expect.any(AbortSignal));
});

describe('payroll client review badges', () => {
  const approved = { ...editablePeriod, status: 'approved' as const, parallel_run: false, test_workspace_role: null };
  const clientApproved = { client_approval_required: true, payroll_review: { status: 'approved', published_at: '2026-09-08T00:00:00Z' } };
  const waiting = { ...clientApproved, payroll_review: { ...clientApproved.payroll_review, status: 'pending' } };

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.activeCompany = { id: 11 };
  });
  afterEach(() => {
    apiMocks.payrollHistoryList.mockReset();
    apiMocks.clientReview.mockReset().mockResolvedValue({ client_approval_required: false });
    vi.useRealTimers();
  });

  it('keeps action controls usable while only four reviews are in flight and cancels the queue on unmount', async () => {
    apiMocks.payrollHistoryList.mockResolvedValue(historyResponse(Array.from({ length: 6 }, (_, index) => ({
      ...approved, id: approved.id + index, key: `native:${approved.id + index}`,
    }))));
    const completions: Array<(value: unknown) => void> = [];
    apiMocks.clientReview.mockImplementation(() => new Promise(resolve => completions.push(resolve)));
    const { unmount } = render(<MemoryRouter><PayPeriods /></MemoryRouter>);

    const table = await screen.findByRole('table');
    await waitFor(() => expect(table.closest('[inert]')).toBeNull());
    expect(within(table).getAllByRole('button', { name: /More actions for/ })[0]).toHaveProperty('disabled', false);
    expect(apiMocks.clientReview).toHaveBeenCalledTimes(4);
    await act(async () => completions[0](clientApproved));
    expect(apiMocks.clientReview).toHaveBeenCalledTimes(5);

    unmount();
    for (const [, , signal] of apiMocks.clientReview.mock.calls) expect(signal.aborted).toBe(true);
    await act(async () => completions[1](clientApproved));
    expect(apiMocks.clientReview).toHaveBeenCalledTimes(5);
  });

  it('continues polling past a hung review, keeps the saved label on failure and removes it when the run is voided', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    apiMocks.payrollHistoryList
      .mockResolvedValueOnce(historyResponse([approved]))
      .mockResolvedValueOnce(historyResponse([approved]))
      .mockResolvedValueOnce(historyResponse([approved]))
      .mockResolvedValueOnce(historyResponse([{ ...approved, correction_status: 'voided' }]));
    let finishHung!: (value: unknown) => void;
    apiMocks.clientReview.mockResolvedValueOnce(clientApproved)
      .mockReturnValueOnce(new Promise(resolve => { finishHung = resolve; }))
      .mockRejectedValueOnce(new Error('Review unavailable'));
    render(<MemoryRouter><PayPeriods /></MemoryRouter>);
    const table = await screen.findByRole('table');
    expect(await within(table).findByText('Client approved')).toBeTruthy();

    await act(async () => vi.advanceTimersByTimeAsync(60_000));
    expect(apiMocks.clientReview).toHaveBeenCalledTimes(2);
    expect(within(table).getByText('Client approved')).toBeTruthy();
    expect(within(table).getByRole('button', { name: /More actions for/ })).toHaveProperty('disabled', false);

    await act(async () => vi.advanceTimersByTimeAsync(60_000));
    expect(apiMocks.clientReview).toHaveBeenCalledTimes(3);
    expect(apiMocks.clientReview.mock.calls[1][2].aborted).toBe(true);
    await act(async () => finishHung(waiting));
    expect(within(table).getByText('Client approved')).toBeTruthy();
    expect(within(table).queryByText('Waiting for the client to approve')).toBeNull();

    await act(async () => vi.advanceTimersByTimeAsync(60_000));
    expect(within(table).getByText('Voided')).toBeTruthy();
    expect(within(table).queryByText('Approved by your firm')).toBeNull();
    expect(apiMocks.clientReview).toHaveBeenCalledTimes(3);
  });

  it('cancels reviews across filters, pages and client changes, even when the new row has the same id', async () => {
    const response = (companyId: number) => {
      const payload = historyResponse([{ ...approved, company_id: companyId }]);
      return { ...payload, meta: { ...payload.meta, total_pages: 2 } };
    };
    apiMocks.payrollHistoryList.mockResolvedValue(response(11));
    let finishOld!: (value: unknown) => void;
    apiMocks.clientReview.mockReturnValueOnce(new Promise(resolve => { finishOld = resolve; }))
      .mockReturnValueOnce(new Promise(() => {}))
      .mockReturnValueOnce(new Promise(() => {}))
      .mockResolvedValueOnce(waiting);
    const { rerender } = render(<MemoryRouter><PayPeriods /></MemoryRouter>);
    await waitFor(() => expect(apiMocks.clientReview).toHaveBeenCalledTimes(1));

    fireEvent.change(screen.getByLabelText('Sort direction'), { target: { value: 'asc' } });
    await waitFor(() => expect(apiMocks.clientReview).toHaveBeenCalledTimes(2));
    expect(apiMocks.clientReview.mock.calls[0][2].aborted).toBe(true);
    const next = screen.getByRole('button', { name: 'Next' });
    await waitFor(() => expect(next).toHaveProperty('disabled', false));
    fireEvent.click(next);
    await waitFor(() => expect(apiMocks.clientReview).toHaveBeenCalledTimes(3));
    expect(apiMocks.clientReview.mock.calls[1][2].aborted).toBe(true);

    apiMocks.activeCompanyId = 12;
    apiMocks.activeCompany = { id: 12 };
    apiMocks.payrollHistoryList.mockResolvedValue(response(12));
    rerender(<MemoryRouter><PayPeriods /></MemoryRouter>);
    await waitFor(() => expect(apiMocks.clientReview).toHaveBeenCalledTimes(4));
    expect(apiMocks.clientReview.mock.calls[2][2].aborted).toBe(true);
    expect(apiMocks.clientReview).toHaveBeenLastCalledWith(12, 12, expect.any(AbortSignal));
    const table = await screen.findByRole('table');
    expect(await within(table).findByText('Waiting for the client to approve')).toBeTruthy();
    await act(async () => finishOld(clientApproved));
    expect(within(table).queryByText('Client approved')).toBeNull();
  });
});
