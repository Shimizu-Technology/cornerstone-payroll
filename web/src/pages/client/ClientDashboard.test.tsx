// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { clientDashboardApi, clientPayPeriodsApi, clientReportsApi } from '@/services/api';
import { ClientDashboard } from './ClientDashboard';

const mocks = vi.hoisted(() => ({ filesOn: false }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 2, activeOrganizationName: 'Cornerstone', activeCompany: { id: 2, portal_payroll_files_enabled: mocks.filesOn } }) }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/components/payroll-submissions/PayrollFilesEntry', () => ({ PayrollFilesEntry: () => (mocks.filesOn ? <p>Files card</p> : null) }));
vi.mock('@/services/api', () => ({
  // payroll.firm_ops off: the existing dashboard (ClientDashboard.firm-ops.test.tsx covers on).
  clientDashboardApi: { summary: vi.fn().mockResolvedValue({ data: { enabled: false } }) },
  clientReportsApi: { dashboard: vi.fn().mockResolvedValue({ stats: {} }) },
  clientDocumentsApi: { list: vi.fn().mockResolvedValue({ meta: { total_count: 0 } }) },
  clientPayPeriodsApi: { list: vi.fn() },
}));

const emptyPayroll = {
  pay_periods: [],
  meta: { current_page: 1, per_page: 100, total_count: 0, total_pages: 0, statuses: {}, sources: {}, years: [] },
};

afterEach(() => { cleanup(); mocks.filesOn = false; });

it.each([true, false])('offers a dashboard approval link only when decision access is %s', async canDecide => {
  const payroll = {
    id: 19,
    key: 'native:19',
    start_date: '2026-11-08',
    end_date: '2026-11-21',
    pay_date: '2026-11-27',
    status: 'approved',
    client_review_status: 'pending',
    can_decide_payroll_review: canDecide,
  };
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue({ pay_periods: [payroll] } as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  expect(screen.getByRole('heading', { name: 'Needs your attention' })).toBeTruthy();
  if (canDecide) {
    expect(await screen.findByRole('link', { name: 'Open payroll preview' })).toHaveProperty('pathname', '/companies/2/pay-runs/19/overview');
  } else {
    expect(await screen.findByText('No payroll needs your approval right now.')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Open payroll preview' })).toBeNull();
  }
});

it('shows an open payroll whose pay date is still unset', async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue({
    pay_periods: [],
    meta: { current_page: 1, per_page: 25, total_count: 0, total_pages: 0, statuses: {}, sources: {}, years: [] },
    open_period: {
      ref: '2026-11-01_2026-11-15',
      start_date: '2026-11-01',
      end_date: '2026-11-15',
      pay_date: null,
      client_payroll_status: 'preparing',
    },
  } as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  expect(await screen.findByText(/Pay date to be set/)).toBeTruthy();
});

it.each([
  [true, 'Expected, from your pay schedule. The date is set when payroll for this period starts.'],
  [false, null],
])('shows the next payday, marked expected (%s) until a real pay period exists', async (expected, note) => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue(emptyPayroll as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  vi.mocked(clientDashboardApi.summary).mockResolvedValueOnce({ data: { enabled: false, next_payday: { date: '2026-12-18', expected } } });
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  expect(await screen.findByText(/^Next payday .*Dec.* 18, 2026$/)).toBeTruthy();
  if (note) expect(screen.getByText(note)).toBeTruthy();
  else expect(screen.queryByText(/Expected, from your pay schedule/)).toBeNull();
});

it.each([
  ['not_started', /^Expected pay date .*Dec.* 24, 2026 · Not started yet$/, true],
  ['preparing', /^Pay date .*Dec.* 24, 2026 · Being prepared$/, false],
])('shows one state for the next payroll: %s', async (status, line, notStarted) => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue({
    ...emptyPayroll,
    open_period: { ref: '2026-12-07_2026-12-20', start_date: '2026-12-07', end_date: '2026-12-20', pay_date: '2026-12-24', client_payroll_status: 'preparing', client_state: status, pay_date_expected: notStarted },
  } as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  vi.mocked(clientDashboardApi.summary).mockResolvedValueOnce({ data: { enabled: false, next_payday: { date: '2026-12-24', expected: notStarted } } });
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  expect(await screen.findByText(line)).toBeTruthy();
  expect(screen.queryAllByText(/Expected/)).toHaveLength(notStarted ? 1 : 0);
  expect(screen.queryAllByText(/Being prepared/)).toHaveLength(notStarted ? 0 : 1);
  expect(Boolean(screen.queryByText('Cornerstone hasn’t started this payroll yet. The pay date is set when they do.'))).toBe(notStarted);
});

it('keeps stats visible when payroll lookup fails and retries only payroll', async () => {
  vi.mocked(clientReportsApi.dashboard).mockResolvedValueOnce({ stats: { active_employees: 7 } } as Awaited<ReturnType<typeof clientReportsApi.dashboard>>);
  vi.mocked(clientPayPeriodsApi.list)
    .mockRejectedValueOnce(new Error('Payroll unavailable'))
    .mockResolvedValueOnce(emptyPayroll);
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

  expect(await screen.findByText('7')).toBeTruthy();
  expect(await screen.findByRole('alert')).toHaveProperty('textContent', "Couldn't check for payroll approvals.");
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));

  expect(await screen.findByText('No payroll needs your approval right now.')).toBeTruthy();
  expect(screen.getByText('7')).toBeTruthy();
  expect(screen.queryByRole('alert')).toBeNull();
});

it('loads payroll attention when dashboard stats fail', async () => {
  vi.mocked(clientReportsApi.dashboard).mockRejectedValueOnce(new Error('Stats unavailable'));
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce(emptyPayroll);
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

  expect(await screen.findByText('Stats unavailable')).toBeTruthy();
  expect(await screen.findByText('No payroll needs your approval right now.')).toBeTruthy();
});

it.each([{}, { pay_periods: [null] }, { pay_periods: [{ can_decide_payroll_review: true }] }, { pay_periods: [], open_period: {} }])(
  'contains malformed payroll data in the attention card (%j)',
  async payload => {
    vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce(payload as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
    render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

    expect(await screen.findByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(screen.getByText('Active employees')).toBeTruthy();
  },
);


it('formats the pay period and payday in Recent payrolls', async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce(emptyPayroll);
  vi.mocked(clientReportsApi.dashboard).mockResolvedValueOnce({
    stats: { recent_payrolls: [{
      id: 19, start_date: '2026-10-26', end_date: '2026-11-08', pay_date: '2026-11-11',
      period_description: '10/26/2026 - 11/08/2026', employee_count: 3, total_net: 1200,
    }] },
  } as Awaited<ReturnType<typeof clientReportsApi.dashboard>>);

  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

  expect(await screen.findByRole('button', { name: /Oct 26 – Nov 8, 2026.*Nov 11, 2026/ })).toBeTruthy();
});

it('shows two useful numbers and uses a 3-column grid for quick links', async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce(emptyPayroll);
  vi.mocked(clientReportsApi.dashboard).mockResolvedValueOnce({
    stats: {
      active_employees: 10,
      total_employees: 10,
      ytd_totals: { net_pay: 50000, payroll_count: 22 },
      recent_payrolls: Array.from({ length: 5 }, (_, index) => ({
        id: index + 1,
        start_date: '2026-10-26',
        end_date: '2026-11-08',
        pay_date: '2026-11-11',
        period_description: 'Oct 26 – Nov 8, 2026',
        employee_count: 10,
        total_net: 1200,
      })),
    },
  } as Awaited<ReturnType<typeof clientReportsApi.dashboard>>);

  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

  expect(await screen.findByText('10 on file in all')).toBeTruthy();
  // Tiles that only repeated the list below or counted files are gone.
  expect(screen.queryByText(/Shown below|Uploaded documents/)).toBeNull();
  const quickLinksGrid = screen.getByRole('button', { name: /Employees/ }).closest('.grid');
  expect(quickLinksGrid?.className).toContain('lg:grid-cols-3');
  expect(quickLinksGrid?.className).not.toContain('xl:grid-cols-4');
});

it('shows a non-regular run purpose badge on recent payroll rows so off-cycle runs stand apart from the next regular period', async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce({
    pay_periods: [],
    open_period: {
      ref: '2026-12-01_2026-12-15',
      start_date: '2026-12-01',
      end_date: '2026-12-15',
      pay_date: '2026-12-20',
      client_payroll_status: 'preparing',
    },
  } as unknown as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  vi.mocked(clientReportsApi.dashboard).mockResolvedValueOnce({
    stats: {
      active_employees: 5,
      total_employees: 5,
      ytd_totals: { net_pay: 15000, payroll_count: 2 },
      recent_payrolls: [
        {
          id: 91,
          run_purpose: 'bonus',
          start_date: '2026-12-01',
          end_date: '2026-12-15',
          pay_date: '2026-12-06',
          period_description: 'Dec 1 – 15, 2026',
          employee_count: 3,
          total_net: 3000,
        },
        {
          id: 92,
          run_purpose: 'regular',
          start_date: '2026-11-16',
          end_date: '2026-11-30',
          pay_date: '2026-12-05',
          period_description: 'Nov 16 – 30, 2026',
          employee_count: 5,
          total_net: 12000,
        },
      ],
    },
  } as Awaited<ReturnType<typeof clientReportsApi.dashboard>>);

  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

  const bonusButton = await screen.findByRole('button', { name: /Dec 1 – 15, 2026.*Bonus/ });
  expect(bonusButton).toBeTruthy();
  const regularButton = screen.getByRole('button', { name: /Nov 16 – 30, 2026/ });
  expect(regularButton.textContent).not.toContain('Bonus');
  expect(regularButton.textContent).not.toContain('Regular');
});

it('after the client asks for a change, says the firm is working on it, not that nothing needs approval', async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue({
    ...emptyPayroll,
    open_period: { ref: '2026-12-07_2026-12-20', start_date: '2026-12-07', end_date: '2026-12-20', pay_date: '2026-12-24',
      review_pay_period_id: 702, client_payroll_status: 'changes_requested', client_state: 'changes_requested' },
  } as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

  expect(await screen.findByText('You asked for a change. Cornerstone is working on it. This payroll isn’t approved yet.')).toBeTruthy();
  expect(screen.queryByText('No payroll needs your approval right now.')).toBeNull();
  expect(screen.queryByText(/send (updated|payroll) files/i)).toBeNull();
});

it("shows this year's payroll cost, not net pay, and links to what's in it", async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce(emptyPayroll);
  vi.mocked(clientReportsApi.dashboard).mockResolvedValueOnce({
    stats: { active_employees: 3, total_employees: 3, ytd_totals: { net_pay: 1090, total_payroll_cost: 1572.1, payroll_count: 2 }, recent_payrolls: [] },
  } as unknown as Awaited<ReturnType<typeof clientReportsApi.dashboard>>);

  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

  expect(await screen.findByText('$1,572.10')).toBeTruthy();
  expect(screen.getByText("This year's payroll cost")).toBeTruthy();
  expect(screen.queryByText('YTD net pay')).toBeNull();
  expect(screen.queryByText('$1,090.00')).toBeNull();
  expect(screen.getByRole('link', { name: "What's in it" })).toHaveProperty('hash', '#this-years-payroll-cost');
});

// Round 3 testers: an owner read the only amount, take-home pay, as what the payday cost.
it('labels take-home pay and shows the payday’s total cost beside it, only where the server sends it', async () => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce(emptyPayroll);
  const row = { start_date: '2026-10-26', end_date: '2026-11-08', pay_date: '2026-11-11', period_description: '', employee_count: 3, total_net: 1200 };
  vi.mocked(clientReportsApi.dashboard).mockResolvedValueOnce({
    stats: { recent_payrolls: [{ ...row, id: 19, total_payroll_cost: '1750.00' }, { ...row, id: 18, pay_date: '2026-10-28', total_payroll_cost: null }] },
  } as Awaited<ReturnType<typeof clientReportsApi.dashboard>>);
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);

  const withCost = await screen.findByRole('button', { name: /Nov 11, 2026/ });
  expect(withCost.textContent).toMatch(/Total cost\$1,750\.00/);
  expect(withCost.textContent).toMatch(/Take-home pay\$1,200\.00/);
  const without = screen.getByRole('button', { name: /Oct 28, 2026/ });
  expect(without.textContent).toContain('Take-home pay');
  expect(without.textContent).not.toContain('Total cost');
  expect(screen.getByText(/Total cost is pay before taxes plus the taxes and benefits your business pays\./)).toBeTruthy();
});

it('puts the files to send first and says the job once, unless a payroll needs approval', async () => {
  mocks.filesOn = true;
  const open = { ref: '2026-12-07_2026-12-20', start_date: '2026-12-07', end_date: '2026-12-20', pay_date: '2026-12-24', client_payroll_status: 'waiting_for_files' };
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce({ ...emptyPayroll, open_period: open } as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  const view = render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  expect(await screen.findByText('Files card')).toBeTruthy();
  await screen.findByText('Active employees');
  await vi.waitFor(() => expect(screen.queryByRole('heading', { name: 'Needs your attention' })).toBeNull());
  expect(screen.queryByText('No payroll needs your approval right now.')).toBeNull();
  expect(screen.queryByRole('link', { name: 'Open pay period files' })).toBeNull();
  view.unmount();

  const waiting = { id: 19, start_date: '2026-12-07', end_date: '2026-12-20', pay_date: '2026-12-24', status: 'approved', client_review_status: 'pending', can_decide_payroll_review: true };
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce({ ...emptyPayroll, pay_periods: [waiting] } as unknown as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  const approve = await screen.findByRole('link', { name: 'Open payroll preview' });
  expect(approve.compareDocumentPosition(screen.getByText('Files card')) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
});

it.each([
  [{ year: 2027, payroll_count: 0, total_payroll_cost: 0 }, '2027, no finished paydays yet'],
  [{ year: 2027, payroll_count: 2, total_payroll_cost: 3000.5 }, '2027 so far'],
  [{ year: 2026, payroll_count: 0, total_payroll_cost: 900.25 }, '2026, from earlier records'],
])('names the year beside the payroll cost: %j', async (totals, says) => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValueOnce(emptyPayroll);
  vi.mocked(clientReportsApi.dashboard).mockResolvedValueOnce({
    stats: { active_employees: 3, total_employees: 3, ytd_totals: totals, recent_payrolls: [] },
  } as unknown as Awaited<ReturnType<typeof clientReportsApi.dashboard>>);
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  expect(await screen.findByText(says)).toBeTruthy();
});
