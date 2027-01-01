// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor } from '@testing-library/react';
import type { ReactElement } from 'react';
import { MemoryRouter } from 'react-router';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ClientReports } from './ClientReports';
import { clientReportCatalog } from './clientReportCatalog';
import { guamTaxPeriod } from '@/lib/payrollBusinessDate';
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
const api = vi.hoisted(() => ({ periods: vi.fn(), employees: vi.fn(), register: vi.fn(), taxSummary: vi.fn(), annual: vi.fn(), ytd: vi.fn() }));
vi.mock('@/services/api', () => ({
  clientPayPeriodsApi: { list: api.periods },
  clientEmployeesApi: { list: api.employees },
  clientReportsApi: {
    payrollRegister: api.register,
    taxSummary: api.taxSummary,
    ytdSummary: api.ytd,
    annualPayrollSummary: api.annual,
  },
}));
beforeEach(() => {
  vi.resetAllMocks();
  api.periods.mockResolvedValue({ pay_periods: [] });
  api.employees.mockResolvedValue({ data: [] });
  api.register.mockResolvedValue({ report: null });
  api.taxSummary.mockResolvedValue({ report: { source: { label: 'Cornerstone' } } });
  api.annual.mockResolvedValue({ report: null });
  api.ytd.mockResolvedValue({ report: null });
});
afterEach(cleanup);
// "See every year" is a router link.
const render = (ui: ReactElement, hash = '') => rtlRender(ui, {
  wrapper: ({ children }: { children: ReactNode }) => <MemoryRouter initialEntries={[`/reports${hash}`]}>{children}</MemoryRouter>,
});
const openTab = (name: string) => fireEvent.click(screen.getByRole('tab', { name: new RegExp(`^${name}`) }));
const annualRow = (year: number, unconfirmed: number) => ({
  year, payroll_count: 4, paycheck_count: 8, quickbooks_payroll_count: 0, quickbooks_record_count: 0, opening_summary_count: 0, adjustment_count: 0,
  cornerstone_payroll_count: 4, excluded_unlinked_paycheck_count: 0, excluded_unlinked_gross_pay: 0, excluded_unlinked_net_pay: 0,
  gross_pay: 4000, employee_taxes: 300, pretax_deductions: 0, after_tax_deductions: 0, net_pay: 3700, total_payroll_cost: 4400,
  unconfirmed_employer_paycheck_count: unconfirmed,
});

it('keeps every download the page had, each under one choice or the tax fold', async () => {
  api.annual.mockResolvedValue({ report: { source_statement: '', totals: annualRow(0, 0), years: [annualRow(2026, 0)] }, current_year: 2026 });
  render(<ClientReports />);
  expect(clientReportCatalog).toHaveLength(13);
  // The year and its download come first.
  expect(await screen.findByRole('button', { name: 'Download yearly payroll totals' })).toBeTruthy();
  expect(screen.queryByText('Payroll Summary by Employee')?.closest('[hidden]')).not.toBeNull();
  openTab('One payday');
  await screen.findByRole('combobox', { name: 'Pay period' });
  for (const report of clientReportCatalog) expect(screen.getByText(report.title)).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Download payroll register' })).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Download everyone’s totals' })).toBeTruthy();
  for (const report of clientReportCatalog.filter(item => item.place === 'payday' || item.place === 'range')) {
    expect(screen.getByRole('button', { name: `Download ${report.title}` })).toBeTruthy();
  }
  expect(screen.queryByText('Full Print Package')).toBeNull();
  expect(screen.queryByText('W-2GU')).toBeNull();
});

it('says what to choose first when a download is not ready', async () => {
  render(<ClientReports />, '#one-employee');
  const download = screen.getByRole('button', { name: 'Download Employee Pay History' });
  expect(download.hasAttribute('disabled')).toBe(true);
  expect(screen.getByText('Choose an employee first.')).toBeTruthy();
  openTab('One payday');
  expect((await screen.findAllByText('Choose a payday first.')).length).toBeGreaterThan(0);
  expect(screen.getByRole('button', { name: 'Download Paycheck History' }).hasAttribute('disabled')).toBe(true);
});

it.each([
  ['#one-payday', 'One payday'], ['#one-employee', 'One employee'], ['#one-year', 'A year'],
  ['#annual-payroll-totals', 'A year'], ['#staff-w2s', 'A year'], ['#this-years-payroll-cost', 'A year'], ['', 'A year'],
])('opens the right choice from the address %s', (hash, name) => {
  render(<ClientReports />, hash);
  expect(screen.getByRole('tab', { selected: true }).textContent).toMatch(new RegExp(`^${name}`));
});

it('opens the tax reports from their own address', () => {
  render(<ClientReports />, '#tax-and-accounting');
  expect(screen.getByRole('button', { name: 'Download Guam W-1' })).toBeTruthy();
});

it('starts on the last finished payday and says so when the dates have none', async () => {
  api.periods.mockResolvedValue({ pay_periods: [
    { id: 6, record_type: 'native', status: 'committed', start_date: '2026-03-01', end_date: '2026-03-14', pay_date: '2026-03-20' },
  ] });
  api.ytd.mockResolvedValue({ report: { employees: [], company_totals: {}, payroll_fields: { totals: [] } } });
  render(<ClientReports />, '#one-payday');
  await waitFor(() => expect(api.ytd).toHaveBeenCalledWith({ start_date: '2026-03-20', end_date: '2026-03-20', include_zero_pay: true }));
  expect(await screen.findByText(/No paydays between these dates\. Your last finished payday was Mar 20, 2026\./)).toBeTruthy();
});

it('shows the imported payroll exclusion only for the selected tax range', async () => {
  const statement = 'Imported QuickBooks/prior-provider payroll is not included. Excluded $90.00 in Guam income tax.';
  api.taxSummary.mockImplementation(async ({ quarter }: { quarter: string }) => ({
    report: { source: { label: 'Cornerstone', statement: quarter === '2' ? statement : null } },
  }));
  render(<ClientReports />, '#tax-and-accounting');
  const quarter = await screen.findByRole('combobox', { name: 'Quarter' });
  fireEvent.change(quarter, { target: { value: '2' } });
  expect(await screen.findAllByText(statement)).toHaveLength(2);

  fireEvent.change(quarter, { target: { value: '1' } });
  expect(screen.queryByText(statement)).toBeNull();
  await waitFor(() => expect(api.taxSummary).toHaveBeenLastCalledWith({ year: Number(guamTaxPeriod().tax_year), quarter: '1' }));
});

it("opens on Guam's tax year, quarter and date while California is still on Dec 31", async () => {
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date('2025-12-31T14:30:00Z'));
  try {
    render(<ClientReports />, '#one-payday');
    await waitFor(() => expect(api.taxSummary).toHaveBeenCalledWith({ year: 2026, quarter: '1' }));
    expect((screen.getByLabelText('Client report start date') as HTMLInputElement).value).toBe('2026-01-01');
    expect((screen.getByLabelText('Client report end date') as HTMLInputElement).value).toBe('2026-01-01');
  } finally {
    vi.useRealTimers();
  }
});

it('selects only committed and baseline payroll when newer runs await approval', async () => {
  api.periods.mockResolvedValue({ pay_periods: [
    { id: 9, record_type: 'native', status: 'approved', start_date: '2026-06-01', end_date: '2026-06-14' },
    { id: 8, record_type: 'native', status: 'calculated', start_date: '2026-05-01', end_date: '2026-05-14' },
    { id: 7, record_type: 'native', status: 'approved', test_workspace_role: 'baseline', start_date: '2026-04-01', end_date: '2026-04-14' },
    { id: 6, record_type: 'native', status: 'committed', start_date: '2026-03-01', end_date: '2026-03-14' },
  ] });
  render(<ClientReports />, '#one-payday');
  await waitFor(() => expect(api.register).toHaveBeenCalledWith(7));
  expect(screen.queryByRole('option', { name: 'Jun 1 – 14, 2026' })).toBeNull();
  expect(screen.queryByRole('option', { name: 'May 1 – 14, 2026' })).toBeNull();
  expect(screen.getByRole('option', { name: 'Mar 1 – 14, 2026' })).toBeTruthy();
});

it('keeps payroll reports available on employee-list failure and retries all employee pages', async () => {
  api.employees.mockRejectedValueOnce(new Error('Employee service unavailable'));
  render(<ClientReports />, '#one-employee');
  expect(await screen.findByText(/Employee reports are unavailable/)).toBeTruthy();
  api.employees.mockResolvedValueOnce({ data: [{ id: 1, first_name: 'Ana', last_name: 'Perez' }], meta: { total_pages: 2 } })
    .mockResolvedValueOnce({ data: [{ id: 2, first_name: 'Ben', last_name: 'Cruz' }], meta: { total_pages: 2 } });
  fireEvent.click(screen.getByRole('button', { name: 'Retry loading employees' }));
  expect(await screen.findByRole('option', { name: 'Ben Cruz' })).toBeTruthy();
  expect(screen.getByRole('option', { name: 'Ana Perez' })).toBeTruthy();
  expect(screen.queryByText(/Employee reports are unavailable/)).toBeNull();
  openTab('One payday');
  expect(screen.getByRole('combobox', { name: 'Pay period' })).toBeTruthy();
});

it('reads every page of pay periods before choosing finished payroll', async () => {
  api.periods
    .mockResolvedValueOnce({ pay_periods: [{ id: 9, record_type: 'native', status: 'approved', start_date: '2026-06-01', end_date: '2026-06-14' }], meta: { current_page: 1, total_pages: 2 } })
    .mockResolvedValueOnce({ pay_periods: [{ id: 4, record_type: 'native', status: 'committed', start_date: '2026-01-01', end_date: '2026-01-14' }], meta: { current_page: 2, total_pages: 2 } });
  render(<ClientReports />, '#one-payday');
  await waitFor(() => expect(api.register).toHaveBeenCalledWith(4));
  expect(api.periods).toHaveBeenNthCalledWith(2, { page: 2, per_page: 100 });
  expect(screen.getByRole('option', { name: 'Jan 1 – 14, 2026' })).toBeTruthy();
});

it('keeps reading past fifty pages until the last page the server reports', async () => {
  api.periods.mockImplementation(async ({ page }: { page: number }) => ({
    pay_periods: [{ id: page, record_type: 'native', status: page === 60 ? 'committed' : 'approved', start_date: '2020-01-01', end_date: `2020-01-${String(page % 28 + 1).padStart(2, '0')}` }],
    meta: { current_page: page, total_pages: 60 },
  }));
  render(<ClientReports />);
  await waitFor(() => expect(api.register).toHaveBeenCalledWith(60));
  expect(api.periods).toHaveBeenCalledTimes(60);
});

it('replaces accountant QuickBooks snapshot jargon with plain client copy', async () => {
  const accountantText = 'QuickBooks source values remain authoritative locked snapshots and were not recalculated. Recorded ledger adjustments are shown separately and never rewrite the source.';
  api.annual.mockResolvedValue({
    report: {
      source_statement: accountantText,
      totals: { gross_pay: 1000, net_pay: 800, employer_taxes: 76.5, employer_contributions: 0, total_payroll_cost: 1076.5 },
      years: [],
    },
  });
  render(<ClientReports />);
  expect(await screen.findByText('Payroll from before your payroll firm ran your payroll is shown exactly as it was in QuickBooks. Any corrections are listed separately.')).toBeTruthy();
  expect(screen.queryByText(/authoritative locked snapshots/)).toBeNull();
});

it('shows the annual totals while the paydays are still loading, so "See every year" has somewhere to go', async () => {
  api.periods.mockReturnValue(new Promise(() => {}));
  api.annual.mockResolvedValue({ report: { source_statement: '', totals: annualRow(0, 0), years: [annualRow(2026, 0)] }, current_year: 2026 });
  const { container } = render(<ClientReports />);
  expect(await screen.findByText('Annual payroll totals')).toBeTruthy();
  expect(screen.getByText('Loading paydays...')).toBeTruthy();
  expect(container.querySelector('#annual-payroll-totals')).not.toBeNull();
});

it("says under each year, on a phone and a computer, when its employer amounts couldn't all be confirmed", async () => {
  api.annual.mockResolvedValue({
    report: { source_statement: '', totals: annualRow(0, 2), years: [annualRow(2026, 2), annualRow(2025, 0)] }, current_year: 2026,
  });
  render(<ClientReports />);
  await screen.findByText('Annual payroll totals');
  const note = "2 older paychecks have employer amounts we couldn't confirm. Ask your payroll firm before using this number.";
  // This year's cost at the top, then 2026 in the phone cards and in the table; nothing under 2025.
  expect(await screen.findAllByText(note)).toHaveLength(3);
  expect(screen.queryAllByText(/older paychecks? ha(s|ve) employer amounts/)).toHaveLength(3);
});
