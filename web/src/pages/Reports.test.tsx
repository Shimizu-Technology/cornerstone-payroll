// @vitest-environment jsdom

import type { ReactNode } from 'react';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { ApiError, type YtdSummaryReport } from '@/services/api';
import { currentFilePurpose, rememberFile } from '@/lib/file-purpose';
import { PdfPreviewProvider } from '@/components/documents/PdfPreview';
import { PayrollRegisterPanel, QuarterlyCompliancePacketPanel, Reports, YtdSummaryPanel, EmployeePayHistoryPanel } from './Reports';

function renderReportPanel(panel: ReactNode) {
  return render(<MemoryRouter><PdfPreviewProvider>{panel}</PdfPreviewProvider></MemoryRouter>);
}

const apiMocks = vi.hoisted(() => ({
  ytdSummary: vi.fn(),
  quarterlyCompliancePacket: vi.fn(),
  quarterlyCompliancePacketOfficialFormDefaults: vi.fn(),
  updateQuarterlyComplianceTask: vi.fn(),
  payrollFilingResponsibilities: vi.fn(),
  payrollFilingRecord: vi.fn(),
  payrollHistoryList: vi.fn(),
  employeePayHistory: vi.fn(),
  taxSummary: vi.fn(),
  employeesList: vi.fn(),
  payrollRegister: vi.fn(),
  payrollRegisterXlsx: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  reportsApi: {
    ytdSummary: apiMocks.ytdSummary,
    employeePayHistory: apiMocks.employeePayHistory,
    taxSummary: apiMocks.taxSummary,
    payrollRegister: apiMocks.payrollRegister,
    payrollRegisterXlsx: apiMocks.payrollRegisterXlsx,
    quarterlyCompliancePacket: apiMocks.quarterlyCompliancePacket,
    quarterlyCompliancePacketOfficialFormDefaults: apiMocks.quarterlyCompliancePacketOfficialFormDefaults,
    updateQuarterlyComplianceTask: apiMocks.updateQuarterlyComplianceTask,
    payrollFilingResponsibilities: apiMocks.payrollFilingResponsibilities,
    payrollFilingRecord: apiMocks.payrollFilingRecord,
  },
  payrollHistoryApi: { list: apiMocks.payrollHistoryList },
  employeesApi: { list: apiMocks.employeesList },
  ApiError: class ApiError extends Error {
    data?: unknown;

    constructor(message: string, _status: number, _details?: unknown, data?: unknown) {
      super(message);
      this.data = data;
    }
  },
}));

const companyScope = vi.hoisted(() => ({ activeCompanyId: 42, authCompanyId: 42 as number | null, capabilities: [] as string[] }));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: companyScope.activeCompanyId }),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: { id: 1, organization_id: 1, company_id: companyScope.authCompanyId },
    hasCapability: (capability: string) => companyScope.capabilities.includes(capability),
  }),
}));

beforeEach(() => {
  companyScope.activeCompanyId = 42;
  companyScope.authCompanyId = 42;
  companyScope.capabilities = [];
  localStorage.clear();
});

describe.each([
  { label: 'an inaccessible explicit auth company', companyId: null },
  { label: 'a different home company', companyId: 99 },
])('report preferences with $label', ({ companyId }) => {
  afterEach(cleanup);

  it('isolates favorites and recents when switching active companies and restores them on return', () => {
    companyScope.authCompanyId = companyId;
    const favorite42 = 'cornerstone-report-favorites:org-1:company-42:user-1';
    const favorite43 = 'cornerstone-report-favorites:org-1:company-43:user-1';
    const recent42 = 'cornerstone-report-recents:org-1:company-42:user-1';
    const recent43 = 'cornerstone-report-recents:org-1:company-43:user-1';
    const oldAuthScope = `cornerstone-report-favorites:org-1:company-${companyId}:user-1`;
    localStorage.setItem(favorite42, JSON.stringify(['checks-payments-register']));
    localStorage.setItem(favorite43, JSON.stringify(['employee-pay-history']));
    localStorage.setItem(recent42, JSON.stringify(['checks-payments-register']));
    localStorage.setItem(recent43, JSON.stringify(['quarterly-compliance-packet']));
    localStorage.setItem(oldAuthScope, JSON.stringify(['w2-gu']));

    const view = render(<MemoryRouter><Reports /></MemoryRouter>);
    let favorites = screen.getByRole('region', { name: 'Favorite reports' });
    expect(within(favorites).getByRole('heading', { name: 'Payments & check register', level: 4 })).toBeTruthy();
    expect(within(favorites).queryByRole('heading', { name: 'W-2GU Annual Report', level: 4 })).toBeNull();
    const lately = () => within(screen.getByRole('group', { name: 'Opened lately' }));
    expect(lately().getByRole('button', { name: 'Payments & check register' })).toBeTruthy();

    companyScope.activeCompanyId = 43;
    view.rerender(<MemoryRouter><Reports /></MemoryRouter>);
    favorites = screen.getByRole('region', { name: 'Favorite reports' });
    expect(within(favorites).getByRole('heading', { name: 'Employee Pay History', level: 4 })).toBeTruthy();
    expect(within(favorites).queryByRole('heading', { name: 'Payments & check register', level: 4 })).toBeNull();
    expect(lately().getByRole('button', { name: 'Quarterly Compliance Packet' })).toBeTruthy();
    fireEvent.click(within(favorites).getByRole('button', { name: /^Remove .* from favorites$/ }));
    expect(JSON.parse(localStorage.getItem(favorite43) || 'null')).toEqual([]);
    fireEvent.click(screen.getByRole('button', { name: 'Open Payments & check register' }));
    expect(JSON.parse(localStorage.getItem(recent43) || 'null')).toEqual(['checks-payments-register', 'quarterly-compliance-packet']);
    expect(JSON.parse(localStorage.getItem(favorite42) || 'null')).toEqual(['checks-payments-register']);
    expect(JSON.parse(localStorage.getItem(recent42) || 'null')).toEqual(['checks-payments-register']);
    expect(JSON.parse(localStorage.getItem(oldAuthScope) || 'null')).toEqual(['w2-gu']);

    companyScope.activeCompanyId = 42;
    view.rerender(<MemoryRouter><Reports /></MemoryRouter>);
    favorites = screen.getByRole('region', { name: 'Favorite reports' });
    expect(within(favorites).getByRole('heading', { name: 'Payments & check register', level: 4 })).toBeTruthy();
    expect(within(favorites).getByRole('button', { name: /^Remove .* from favorites$/ })).toBeTruthy();
    expect(lately().queryByRole('button', { name: 'Quarterly Compliance Packet' })).toBeNull();
    expect(companyScope.authCompanyId).toBe(companyId);
  });
});

describe('Reports library navigation', () => {
  afterEach(cleanup);

  it('opens the report above the list and moves focus to it', async () => {
    render(<MemoryRouter><Reports /></MemoryRouter>);

    fireEvent.click(screen.getByRole('button', { name: 'Open Payments & check register' }));

    const section = await screen.findByRole('region', { name: 'Payments & check register' });
    await waitFor(() => expect(document.activeElement).toBe(section));
    expect(section.querySelector('a[href="/checks-payments"]')).toBeTruthy();
  });

  it('groups reports the way the client’s own page does, with the firm’s own pages apart', () => {
    companyScope.capabilities = ['manage_client_administration'];
    render(<MemoryRouter><Reports /></MemoryRouter>);
    const library = within(screen.getByRole('region', { name: 'Report library' }));
    expect(library.getAllByRole('heading', { level: 3 }).map(heading => heading.textContent)).toEqual([
      'One payday', 'A year, or any dates', 'One employee', 'Tax and accounting reports',
    ]);
    const firm = within(screen.getByRole('region', { name: 'About all your clients' }));
    expect(firm.getByRole('link', { name: /Rules skipped, and who allowed it/ }).getAttribute('href')).toBe('/reports/overrides');
    expect(library.queryByRole('link', { name: /Rules skipped/ })).toBeNull();
  });

  it('finds a report by the name it had before', () => {
    render(<MemoryRouter><Reports /></MemoryRouter>);
    fireEvent.change(screen.getByRole('textbox', { name: 'Search reports' }), { target: { value: 'paycheck history' } });
    expect(screen.getByRole('button', { name: 'Open Payments & check register' })).toBeTruthy();
    fireEvent.change(screen.getByRole('textbox', { name: 'Search reports' }), { target: { value: 'zzz' } });
    expect(screen.getByRole('heading', { name: 'No reports found' })).toBeTruthy();
  });

  it('links to client profitability only for people who can see it', () => {
    const view = render(<MemoryRouter><Reports /></MemoryRouter>);
    expect(screen.queryByRole('link', { name: /Client profitability/ })).toBeNull();
    view.unmount();

    companyScope.capabilities = ['view_client_profitability'];
    render(<MemoryRouter><Reports /></MemoryRouter>);
    expect(screen.getByRole('link', { name: /Client profitability/ }).getAttribute('href')).toBe('/reports/client-profitability');
  });

  it('returns focus to a report when its already selected library card is chosen again', async () => {
    render(<MemoryRouter><Reports /></MemoryRouter>);
    const openChecks = screen.getByRole('button', { name: 'Open Payments & check register' });
    fireEvent.click(openChecks);
    const section = await screen.findByRole('region', { name: 'Payments & check register' });
    await waitFor(() => expect(document.activeElement).toBe(section));

    const openNow = screen.getByRole('button', { name: 'Payments & check register is open' });
    openNow.focus();
    fireEvent.click(openNow);
    await waitFor(() => expect(document.activeElement).toBe(section));
  });
});

const report = {
  type: 'ytd_summary',
  year: 2026,
  period: {
    label: '2026',
    start_date: '2026-01-01',
    end_date: '2026-12-31',
    period_basis: 'pay_date',
  },
  employees: [{
    employee_id: 1,
    first_name: 'Test',
    last_name: 'Employee',
    name: 'Test Employee',
    employment_type: 'hourly',
    status: 'active',
    total_hours: 82.5,
    worked_hours: 82.5,
    total_overtime_hours: 2.25,
    gross_pay: 2_100,
    bonus: 100,
    straight_loan_deductions: 25,
    installment_loan_payments: 50,
    employer_social_security_tax: 120,
    employer_medicare_tax: 30,
    employer_taxes_total: 150,
    employer_traditional_401k_match: 75,
    employer_roth_401k_match: 0,
    other_employer_contributions: 0,
    employer_contributions: 75,
    employer_taxes_and_contributions_total: 225,
    employer_payroll_cost: 2_325,
    withholding_tax: 200,
    social_security_tax: 130.2,
    medicare_tax: 30.45,
    retirement: 84,
    total_deductions: 489.65,
    net_pay: 1_610.35,
  }],
  company_totals: {
    year: 2026,
    total_hours: 82.5,
    worked_hours: 82.5,
    total_overtime_hours: 2.25,
    gross_pay: 2_100,
    bonus: 100,
    straight_loan_deductions: 25,
    installment_loan_payments: 50,
    employer_social_security_tax: 120,
    employer_medicare_tax: 30,
    employer_taxes_total: 150,
    employer_traditional_401k_match: 75,
    employer_roth_401k_match: 0,
    other_employer_contributions: 0,
    employer_contributions: 75,
    employer_taxes_and_contributions_total: 225,
    employer_payroll_cost: 2_325,
    withholding_tax: 200,
    social_security_tax: 130.2,
    medicare_tax: 30.45,
    retirement: 84,
    total_deductions: 489.65,
    net_pay: 1_610.35,
    payroll_count: 1,
  },
  payroll_fields: { totals: [] },
} as unknown as YtdSummaryReport['report'];

describe('YtdSummaryPanel', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.ytdSummary.mockResolvedValue({ report });
    apiMocks.payrollHistoryList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  });

  it('renders the new company totals and employee-level report values', async () => {
    renderReportPanel(<YtdSummaryPanel />);

    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    expect(await screen.findByText('Payroll Summary by Pay Date — 2026')).toBeTruthy();
    expect(screen.getByText('All loan deductions (in deductions)').nextElementSibling?.textContent).toBe('$75.00');
    fireEvent.click(screen.getByText('More payroll categories and field reconciliation'));
    expect(screen.getByText('Total Regular Hours').nextElementSibling?.textContent).toBe('82.50');
    expect(screen.getByText('Total OT Hours').nextElementSibling?.textContent).toBe('2.25');
    expect(screen.getByText('Straight Loans').nextElementSibling?.textContent).toBe('$25.00');
    expect(screen.getByText('Other native loans (named or recurring)').nextElementSibling?.textContent).toBe('$50.00');
    expect(screen.getByText('Bonus (in gross)').nextElementSibling?.textContent).toBe('$100.00');
    expect(screen.getByText('Pre-tax 401(k) (in deductions)').nextElementSibling?.textContent).toBe('$84.00');
    expect(screen.getByText('Employer Social Security').nextElementSibling?.textContent).toBe('$120.00');
    expect(screen.getByText('Employer Medicare').nextElementSibling?.textContent).toBe('$30.00');
    expect(screen.getByText('Employer Traditional 401(k) Match').nextElementSibling?.textContent).toBe('$75.00');
    expect(screen.getByText('Employer Contributions Total').nextElementSibling?.textContent).toBe('$75.00');
    expect(screen.getByText('Employer Taxes and Contributions Total').nextElementSibling?.textContent).toBe('$225.00');
    expect(screen.getByText('Employer Payroll Cost').nextElementSibling?.textContent).toBe('$2,325.00');

    const compactRow = screen.getByText('Test Employee').closest('tr');
    expect(compactRow?.textContent).not.toContain('$25.00');
    fireEvent.click(screen.getByRole('checkbox', { name: 'Show deduction and earnings categories' }));
    const employeeRow = screen.getByText('Test Employee').closest('tr');
    expect(employeeRow?.textContent).toContain('82.50');
    expect(employeeRow?.textContent).toContain('2.25');
    expect(employeeRow?.textContent).toContain('$25.00');
    expect(employeeRow?.textContent).toContain('$50.00');
    expect(employeeRow?.textContent).toContain('$75.00');
    expect(employeeRow?.textContent).toContain('$2,325.00');
  });

  it('keeps historical loan and conflicting 401(k) source labels visible without misclassifying them', async () => {
    apiMocks.ytdSummary.mockResolvedValue({ report: {
      ...report,
      company_totals: { ...report.company_totals,
        historical_loan_deductions_unclassified: 60.06,
        health_insurance_deductions: 48.11,
        source_labeled_after_tax_401k_in_pretax_bucket: 15.45 },
      employees: [{ ...report.employees[0],
        historical_loan_deductions_unclassified: 60.06,
        health_insurance_deductions: 48.11,
        source_labeled_after_tax_401k_in_pretax_bucket: 15.45,
        component_values: { 'historical:quickbooks:post_tax_deduction:Health Insurance': 29.99 } }],
      historical_deductions: {
        source_bucket_totals: [{ source: 'quickbooks', treatment: 'post_tax_deduction', amount: 90.05 }],
        classification_note: 'QuickBooks source labels need classification review.',
      },
      component_columns: [{ key: 'historical:quickbooks:post_tax_deduction:Health Insurance',
        label: 'QuickBooks source - Health Insurance (Post tax deduction; QuickBooks source)',
        short_label: 'Health Insurance', identity_label: 'QuickBooks source', treatment: 'post_tax_deduction' }],
    } });
    renderReportPanel(<YtdSummaryPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    expect(await screen.findByText('Payroll Summary by Pay Date — 2026')).toBeTruthy();
    expect(screen.getByText('QuickBooks source labels need classification review.')).toBeTruthy();
    fireEvent.click(screen.getByText('More payroll categories and field reconciliation'));
    expect(screen.getByText('Loan repayments (imported)').nextElementSibling?.textContent).toBe('$60.06');
    expect(screen.getByText('Health Insurance (payroll fields + historical)').nextElementSibling?.textContent).toBe('$48.11');
    expect(screen.getByText('401(k) after-tax (imported as pre-tax)').nextElementSibling?.textContent).toBe('$15.45');
    expect(screen.queryByText(/post tax deduction · QuickBooks source/)).toBeNull();
    fireEvent.click(screen.getByRole('checkbox', { name: /Show source breakdown columns/ }));
    expect(screen.getByText(/post tax deduction · QuickBooks source/)).toBeTruthy();
  });

  it('uses a year-to-date pay-date range by default and offers a rolling year preset', async () => {
    renderReportPanel(<YtdSummaryPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    await screen.findByText('Payroll Summary by Pay Date — 2026');
    const firstParams = apiMocks.ytdSummary.mock.calls[0][0];
    expect(firstParams.start_date).toMatch(/^\d{4}-01-01$/);
    expect(firstParams.end_date).toMatch(/^\d{4}-\d{2}-\d{2}$/);

    fireEvent.change(screen.getByRole('combobox', { name: 'Payroll summary period type' }), { target: { value: 'rolling_year' } });
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));
    await screen.findByText('Payroll Summary by Pay Date — 2026');
    const rollingParams = apiMocks.ytdSummary.mock.calls.at(-1)?.[0];
    expect(rollingParams.start_date).toMatch(/^\d{4}-\d{2}-\d{2}$/);
    expect(rollingParams.end_date).toMatch(/^\d{4}-\d{2}-\d{2}$/);
  });

  it('lets staff select a work period while querying the exact pay date', async () => {
    apiMocks.payrollHistoryList.mockResolvedValue({
      data: [{
        key: 'native:27', status: 'committed', source: { label: 'Cornerstone' },
        start_date: '2026-04-01', end_date: '2026-04-15', pay_date: '2026-04-30',
      }],
      meta: { total_pages: 1 },
    });
    renderReportPanel(<YtdSummaryPanel />);

    fireEvent.change(screen.getByRole('combobox', { name: 'Payroll summary period type' }), { target: { value: 'pay_run' } });
    const runOption = await screen.findByRole('option', { name: /Apr 1 – 15, 2026 · paid Apr 30, 2026/ });
    expect(runOption).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    expect(apiMocks.ytdSummary).toHaveBeenCalledWith(expect.objectContaining({
      start_date: '2026-04-30', end_date: '2026-04-30', pay_run_key: 'native:27',
    }));
    expect(await screen.findByText('Payroll Summary by Pay Date — Apr 1 – 15, 2026 (paid Apr 30, 2026)')).toBeTruthy();
  });

  it('shows an actionable empty state instead of a zero-dollar employee grid', async () => {
    apiMocks.ytdSummary.mockResolvedValue({
      report: { ...report, company_totals: { ...report.company_totals, payroll_count: 0 }, employees: [] },
    });
    renderReportPanel(<YtdSummaryPanel />);

    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    expect(await screen.findByText('No payroll was paid in this date range')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open Payroll Register' }).getAttribute('href')).toBe('/reports?report=payroll-register');
    expect(screen.queryByText('Employee Detail')).toBeNull();
  });

  it('includes active $0-pay employees by default and sends the changed selection to the report', async () => {
    renderReportPanel(<YtdSummaryPanel />);
    const checkbox = screen.getByRole('checkbox', { name: 'Include active employees with $0 pay' }) as HTMLInputElement;
    expect(checkbox.checked).toBe(true);

    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));
    await screen.findByText('Payroll Summary by Pay Date — 2026');
    expect(apiMocks.ytdSummary.mock.calls[0][0].include_zero_pay).toBe(true);

    fireEvent.click(checkbox);
    expect(checkbox.checked).toBe(false);
    expect(screen.queryByText('Payroll Summary by Pay Date — 2026')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));
    await screen.findByText('Payroll Summary by Pay Date — 2026');
    expect(apiMocks.ytdSummary.mock.calls.at(-1)?.[0].include_zero_pay).toBe(false);
  });

  it('does not show a stale report when the visibility selection changes during loading', async () => {
    let resolveRequest!: (value: { report: typeof report }) => void;
    apiMocks.ytdSummary.mockReturnValue(new Promise((resolve) => { resolveRequest = resolve; }));
    renderReportPanel(<YtdSummaryPanel />);

    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));
    fireEvent.click(screen.getByRole('checkbox', { name: 'Include active employees with $0 pay' }));
    await act(async () => { resolveRequest({ report }); });

    expect(screen.queryByText('Payroll Summary by Pay Date — 2026')).toBeNull();
    expect(screen.getByRole('button', { name: 'View Report' })).toBeTruthy();
  });

  it('labels rehearsal totals as test-only rather than paid payroll', async () => {
    apiMocks.ytdSummary.mockResolvedValue({
      report: { ...report, meta: { provisional: true, payroll_status_note: 'TEST ONLY — calculated rehearsal payroll, not committed or paid' } },
    });
    renderReportPanel(<YtdSummaryPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    expect(await screen.findByText(/Test-only projection/)).toBeTruthy();
    expect(screen.getByText(/not committed or paid payroll/)).toBeTruthy();
  });

  it('adds decimal-string payroll fields numerically in totals and employee rows', async () => {
    apiMocks.ytdSummary.mockResolvedValue({ report: {
      ...report,
      company_totals: {
        ...report.company_totals,
        payroll_field_taxable_additions_total: '12.50',
        payroll_field_non_taxable_additions_total: '3.25',
        payroll_field_pre_tax_deductions_total: '4.00',
        payroll_field_post_tax_deductions_total: '1.75',
      },
      employees: [{
        ...report.employees[0],
        payroll_field_taxable_additions_total: '12.50',
        payroll_field_non_taxable_additions_total: '3.25',
        payroll_field_pre_tax_deductions_total: '4.00',
        payroll_field_post_tax_deductions_total: '1.75',
      }],
    } });
    renderReportPanel(<YtdSummaryPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    expect(await screen.findByText('Payroll Summary by Pay Date — 2026')).toBeTruthy();
    fireEvent.click(screen.getByText('More payroll categories and field reconciliation'));
    expect(screen.getByText('Payroll Field Additions').nextElementSibling?.textContent).toBe('$15.75');
    expect(screen.getByText('Payroll Field Deductions').nextElementSibling?.textContent).toBe('$5.75');
    fireEvent.click(screen.getByRole('checkbox', { name: 'Show deduction and earnings categories' }));
    const employeeRow = screen.getByText('Test Employee').closest('tr');
    expect(employeeRow?.textContent).toContain('$15.75');
    expect(employeeRow?.textContent).toContain('$5.75');
    expect(employeeRow?.textContent).not.toContain('NaN');
  });
});

describe('QuarterlyCompliancePacketPanel', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('links a stale historical bridge error to the recovery workflow', async () => {
    apiMocks.quarterlyCompliancePacket.mockRejectedValue(new ApiError(
      'Locked QuickBooks history has adjustments that are not represented by the latest historical YTD bridge',
      422,
      undefined,
      {
        error_code: 'historical_ytd_bridge_stale',
        historical_import_batch_ids: [19],
        recovery_path: '/historical-payroll',
      },
    ));
    renderReportPanel(<QuarterlyCompliancePacketPanel />);

    fireEvent.click(screen.getByRole('button', { name: 'View Packet' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('prepare the next YTD bridge revision');
    expect(screen.getByRole('link', { name: 'Review historical YTD bridge' }).getAttribute('href')).toBe('/historical-payroll');
  });
});

describe('PayrollRegisterPanel', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.payrollHistoryList.mockImplementation(async ({ page }: { page: number }) => ({
      data: page === 1 ? [{
        key: 'imported:19', status: 'locked', source: { label: 'QuickBooks import' },
        start_date: '2026-08-01', end_date: '2026-08-14', pay_date: '2026-08-21',
      }] : [{
        key: 'native:27', status: 'approved', source: { label: 'Cornerstone' },
        start_date: '2026-08-24', end_date: '2026-09-06', pay_date: '2026-09-10',
      }],
      meta: { total_pages: 2 },
    }));
  });

  it('loads every reportable page and labels approved rehearsal runs as test-only', async () => {
    renderReportPanel(<PayrollRegisterPanel />);

    const select = await screen.findByRole('combobox', { name: 'Pay Period' });
    expect(await screen.findByRole('option', { name: /TEST ONLY · Cornerstone/ })).toBeTruthy();
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledTimes(2);
    expect(apiMocks.payrollHistoryList).toHaveBeenCalledWith(expect.objectContaining({ register_eligible: true, page: 2 }), 42);
    expect(select.querySelectorAll('option')).toHaveLength(2);
  });

  describe('the complete history archive', () => {
    const record = vi.fn().mockResolvedValue(undefined);
    const purposes: unknown[] = [];

    beforeEach(() => {
      purposes.length = 0;
      apiMocks.payrollRegister.mockImplementation(async (key: string) => ({ report: {
        meta: { company_name: 'Synthetic' }, source: { label: 'Test' }, summary: {},
        pay_period: { key, start_date: '2026-08-01', end_date: '2026-08-14', pay_date: '2026-08-21', status: 'committed' },
      } }));
      apiMocks.payrollRegisterXlsx.mockImplementation(async () => {
        purposes.push(currentFilePurpose());
        const blob = new Blob(['workbook']);
        // jsdom's Blob can't be read back.
        Object.defineProperty(blob, 'arrayBuffer', { value: async () => new ArrayBuffer(8) });
        rememberFile(blob, record);
        return { blob, filename: 'register.xlsx' };
      });
      // jsdom has no popover or ResizeObserver: the menu only needs to be shown and hidden.
      vi.stubGlobal('ResizeObserver', class { observe() {} unobserve() {} disconnect() {} });
      HTMLElement.prototype.showPopover = vi.fn();
      HTMLElement.prototype.hidePopover = vi.fn();
      URL.createObjectURL = vi.fn(() => 'blob:zip');
      URL.revokeObjectURL = vi.fn();
    });
    afterEach(() => { vi.unstubAllGlobals(); });

    async function downloadAll() {
      const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
      renderReportPanel(<PayrollRegisterPanel />);
      await screen.findByRole('option', { name: /TEST ONLY · Cornerstone/ });
      fireEvent.click(screen.getByRole('button', { name: 'Download complete payroll history' }));
      fireEvent.click(await screen.findByRole('menuitem', { name: /Excel history package/, hidden: true }));
      return click;
    }

    it('records every run as saved once the archive downloads', async () => {
      const click = await downloadAll();

      await waitFor(() => expect(click).toHaveBeenCalledOnce());
      expect(record.mock.calls).toEqual([['save'], ['save']]);
      expect(purposes).toEqual(['view', 'view']);
    });

    it('records no save when a later run fails', async () => {
      const fetchFile = apiMocks.payrollRegisterXlsx.getMockImplementation()!;
      apiMocks.payrollRegisterXlsx.mockImplementationOnce(fetchFile).mockRejectedValueOnce(new Error('The second run failed'));
      const click = await downloadAll();

      expect(await screen.findByText('The second run failed')).toBeTruthy();
      expect(click).not.toHaveBeenCalled();
      expect(record).not.toHaveBeenCalled();
      expect(purposes).toEqual(['view']);
    });
  });
});


describe('Tax Withholding Summary', () => {
  afterEach(cleanup);

  it('keeps the report description and shows the selected range exclusion and total withholding', async () => {
    apiMocks.taxSummary.mockResolvedValue({ report: {
      period: { label: '2026' },
      source: { label: 'Cornerstone', statement: 'Imported QuickBooks/prior-provider payroll is not included. Excluded $90.00 in Guam income tax.' },
      totals: {
        gross_wages: 1000,
        base_withholding_tax: 120.11,
        additional_withholding: 50.22,
        withholding_tax: 170.33,
        social_security_employee: 62,
        social_security_employer: 62,
        medicare_employee: 14.5,
        medicare_employer: 14.5,
        total_employment_taxes: 323.33,
      },
      payroll_fields: { totals: [] },
      pay_periods_included: 1,
      employee_count: 1,
    } });
    renderReportPanel(<Reports />);
    fireEvent.click(screen.getByRole('button', { name: 'Open Tax Withholding Summary' }));
    expect(screen.getByText('Quarterly tax withholding totals for filing preparation — all committed pay periods in range.')).toBeTruthy();
    expect(screen.queryByText(/Imported QuickBooks/)).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));
    expect((await screen.findByText('Base Guam income tax')).nextElementSibling?.textContent).toBe('$120.11');
    expect(screen.getByText('Additional Guam income tax (W-4 4c)').nextElementSibling?.textContent).toBe('$50.22');
    expect(screen.getByText('Guam income tax').nextElementSibling?.textContent).toBe('$170.33');
    expect(screen.getByText('Imported QuickBooks/prior-provider payroll is not included. Excluded $90.00 in Guam income tax.')).toBeTruthy();
  });
});

describe('EmployeePayHistoryPanel payment presentation', () => {
  afterEach(cleanup);

  it('shows payment details, combined hours and total FIT in desktop and phone history', async () => {
    apiMocks.employeesList.mockResolvedValue({ data: [{ id: 1, first_name: 'Avery', last_name: 'Example' }] });
    apiMocks.employeePayHistory.mockResolvedValue({ report: {
      employee: { name: 'Avery Example', employment_type: 'hourly', pay_rate: 15 },
      period: { label: '2026' }, summary: {}, payroll_fields: { totals: [] },
      history: [
        { key: 'native:1', record_type: 'native', pay_date: '2026-10-08', period_description: 'October',
          gross_pay: 900, net_pay: 700, total_deductions: 200, withholding_tax: 170.33, total_hours: 39.1, hours_worked: 30.11,
          payment_delivery_method: 'direct_deposit', check_number: null, payment_method_label: 'Direct deposit',
          source: { label: 'Cornerstone' } },
        { key: 'native:2', record_type: 'native', pay_date: '2026-09-24', period_description: 'September',
          gross_pay: 197.67, net_pay: 0, total_deductions: 197.67,
          payment_delivery_method: 'paper_check', check_number: null, payment_method_label: '$0 net · earnings statement only',
          source: { label: 'Cornerstone' } },
        { key: 'native:3', record_type: 'native', pay_date: '2026-09-10', period_description: 'September',
          gross_pay: 500, net_pay: 400, total_deductions: 100,
          payment_delivery_method: 'paper_check', check_number: '1007', payment_method_label: 'Paper check',
          source: { label: 'Cornerstone' } },
        { key: 'imported:4', record_type: 'imported', pay_date: '2026-08-27', period_description: 'August',
          gross_pay: 500, non_taxable_pay: 150, net_pay: 400, total_deductions: 100,
          check_number: null, payment_method_label: 'Not recorded', basis_label: 'As imported, before 1 recorded adjustment', source: { label: 'QuickBooks' } },
      ],
    } });
    renderReportPanel(<EmployeePayHistoryPanel />);
    await screen.findByRole('combobox', { name: 'Employee' });
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));
    expect(await screen.findByRole('columnheader', { name: 'Payment' })).toBeTruthy();
    expect((screen.getByRole('columnheader', { name: 'Regular Hours' }) as HTMLTableCellElement).cellIndex).toBe(3);
    expect(screen.getAllByRole('columnheader').at(-1)?.textContent).toBe('Combined Hours');
    expect(screen.getAllByText('30.11')).toHaveLength(2);
    expect(screen.getAllByText('Direct deposit')).toHaveLength(2);
    expect(screen.getAllByText('$170.33')).toHaveLength(2);
    expect(screen.getAllByText('39.1')).toHaveLength(2);
    expect(screen.getAllByText('$0 net · earnings statement only')).toHaveLength(2);
    expect(screen.getAllByText('Paper check')).toHaveLength(2);
    expect(screen.getAllByText('Check #1007')).toHaveLength(2);
    expect(screen.getAllByText('Not recorded')).toHaveLength(2);
    expect(screen.getAllByText('incl. $150.00 non-taxable')).toHaveLength(2);
    expect(screen.getAllByText('As imported, before 1 recorded adjustment')).toHaveLength(2);
    expect(screen.queryByRole('columnheader', { name: 'Additional Guam income tax (W-4 4c)' })).toBeNull();
  });

  it('splits Guam income tax and W-4 4c as the pay stub prints them', async () => {
    apiMocks.employeesList.mockResolvedValue({ data: [{ id: 1, first_name: 'Avery', last_name: 'Example' }] });
    apiMocks.employeePayHistory.mockResolvedValue({ report: {
      employee: { name: 'Avery Example', employment_type: 'hourly', pay_rate: 15 },
      period: { label: '2026' },
      summary: { withholding_tax: 245.33, base_withholding_tax: 170.33, additional_withholding: 75 },
      payroll_fields: { totals: [] },
      history: [
        { key: 'native:1', record_type: 'native', pay_date: '2026-10-08', period_description: 'October',
          gross_pay: 900, net_pay: 625, total_deductions: 275, withholding_tax: 170.33, additional_withholding: 75,
          total_income_tax_withheld: 245.33, payment_delivery_method: 'direct_deposit', check_number: null,
          source: { label: 'Cornerstone' } },
      ],
    } });
    renderReportPanel(<EmployeePayHistoryPanel />);
    await screen.findByRole('combobox', { name: 'Employee' });
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));
    expect(await screen.findByRole('columnheader', { name: 'Guam income tax' })).toBeTruthy();
    expect(screen.getByRole('columnheader', { name: 'Additional Guam income tax (W-4 4c)' })).toBeTruthy();
    // Summary box, desktop row and phone row each show the split figures.
    expect(screen.getAllByText('$170.33')).toHaveLength(3);
    expect(screen.getAllByText('$75.00')).toHaveLength(3);
    expect(screen.queryByText('$245.33')).toBeNull();
  });
});

describe('report date defaults', () => {
  // 2026-01-01 00:30 in Guam is still Dec 31, 2025 in California and UTC.
  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date('2025-12-31T14:30:00Z'));
  });
  afterEach(() => {
    vi.useRealTimers();
    cleanup();
  });

  it("opens tax withholding on Guam's tax year", async () => {
    apiMocks.taxSummary.mockClear();
    apiMocks.taxSummary.mockReturnValue(new Promise(() => {}));
    renderReportPanel(<Reports />);
    fireEvent.click(screen.getByRole('button', { name: 'Open Tax Withholding Summary' }));
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    await waitFor(() => expect(apiMocks.taxSummary).toHaveBeenCalledWith({ year: 2026, quarter: undefined }));
  });

  it("runs employee pay history from Guam's Jan 1 through Guam's today", async () => {
    apiMocks.employeesList.mockResolvedValue({ data: [{ id: 1, first_name: 'Avery', last_name: 'Example' }] });
    apiMocks.employeePayHistory.mockClear();
    apiMocks.employeePayHistory.mockReturnValue(new Promise(() => {}));
    renderReportPanel(<EmployeePayHistoryPanel />);
    await screen.findByRole('combobox', { name: 'Employee' });
    fireEvent.click(screen.getByRole('button', { name: 'View Report' }));

    await waitFor(() => expect(apiMocks.employeePayHistory).toHaveBeenCalledWith(1, { start_date: '2026-01-01', end_date: '2026-01-01' }));
  });
});

describe('QuarterlyCompliancePacketPanel audit polish', () => {
  afterEach(cleanup);

  it('shows live Accepted filing status on task cards and humanizes Review Checks strings', async () => {
    apiMocks.quarterlyCompliancePacket.mockResolvedValue({
      report: {
        meta: {
          company_name: 'Pacific Demo Co',
          quarter_label: 'Q3 2026',
          quarter_start: '2026-07-01',
          quarter_end: '2026-09-30',
        },
        due_dates: {
          official_due_date: '2026-11-02',
          internal_target_date: '2026-10-07',
        },
        employee_completeness: {
          total_employees: 1,
          blocking_count: 0,
          warning_count: 0,
          employees: [],
        },
        filing_gate: {
          tax_year: 2026,
          quarter: 3,
          scope: 'quarterly',
          source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 2, mixed_sources: false },
          filings: {},
          blockers: [],
        },
        workflow: {
          id: 10,
          status: 'in_progress',
          tasks: [
            {
              id: 101,
              task_type: 'w1',
              title: 'Guam W-1',
              status: 'ready_to_file',
              filing_status: 'accepted',
              due_date: '2026-11-02',
              internal_target_date: '2026-10-07',
              assigned_to: null,
              reviewed_by: null,
              reviewed_at: null,
              filed_at: null,
              paid_at: null,
              payment_amount: null,
              filing_confirmation_number: null,
              payment_confirmation_number: null,
              proof_attached: false,
              notes: null,
              data: {},
            },
          ],
        },
        w1: {
          total_guam_withholding: 500,
          monthly_liabilities: [],
        },
        swica: {
          totals: { total_wages: 5000, employee_count: 1 },
          employees: [],
          wage_record_export_ready: true,
          wage_record_export_note: 'Ready',
          filing_upload_note: 'Draft only',
        },
        federal_941: {
          deposit_schedule: {
            note: 'Monthly depositor',
            confirmed: true,
            suggested_schedule: 'monthly',
            line16_box: 2,
            monthly_liabilities: [],
            liability_ties_out: true,
          },
          report: {
            lines: {
              line12_total_after_credits: 765,
              line5e_total_ss_medicare: 765,
            },
          },
        },
        review_checks: [
          {
            key: 'basis_check',
            status: 'needs_review',
            message: 'Verify pay-date filing basis before filing.',
            details: { basis: 'wage_paid_date' },
          },
        ],
        pay_periods: [],
        form_500: { deposits: [] },
        component_taxability: [],
      },
    });
    apiMocks.payrollFilingResponsibilities.mockResolvedValue({
      data: {
        tax_year: 2026,
        quarter: 3,
        scope: 'quarterly',
        source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 2, mixed_sources: false },
        filings: {},
        blockers: [],
      },
      permissions: { can_record: false },
    });
    apiMocks.payrollFilingRecord.mockResolvedValue({
      filing: {
        id: 55,
        filing_type: 'w1',
        display_name: 'Guam W-1',
        tax_year: 2026,
        quarter: 3,
        status: 'accepted',
        confirmation_number: 'W1-CONF-55',
        submitted_at: '2026-10-15T09:00:00+10:00',
        resolved_at: '2026-10-16T09:00:00+10:00',
        events: [],
      },
      filings: [],
      amendments: [],
      downloads: [],
    });

    renderReportPanel(<QuarterlyCompliancePacketPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Packet' }));

    expect(await screen.findByText('Accepted')).toBeTruthy();
    expect(screen.getByText('Needs review')).toBeTruthy();
    expect(screen.queryByText('needs_review')).toBeNull();
    expect(screen.getByText(/Basis:/)).toBeTruthy();
    expect(screen.getByText('wage paid date')).toBeTruthy();
    expect(screen.queryByText('wage_paid_date')).toBeNull();
  });

  it('locks preparation status when packet-supplied filing_status is accepted even if evidence load fails', async () => {
    apiMocks.quarterlyCompliancePacket.mockResolvedValue({
      report: {
        meta: {
          company_name: 'Pacific Demo Co',
          quarter_label: 'Q3 2026',
          quarter_start: '2026-07-01',
          quarter_end: '2026-09-30',
        },
        due_dates: {
          official_due_date: '2026-11-02',
          internal_target_date: '2026-10-07',
        },
        employee_completeness: {
          total_employees: 1,
          blocking_count: 0,
          warning_count: 0,
          employees: [],
        },
        filing_gate: {
          tax_year: 2026,
          quarter: 3,
          scope: 'quarterly',
          source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 2, mixed_sources: false },
          filings: {},
          blockers: [],
        },
        workflow: {
          id: 10,
          status: 'in_progress',
          tasks: [
            {
              id: 101,
              task_type: 'w1',
              title: 'Guam W-1',
              status: 'ready_to_file',
              filing_status: 'accepted',
              due_date: '2026-11-02',
              internal_target_date: '2026-10-07',
              assigned_to: null,
              reviewed_by: null,
              reviewed_at: null,
              filed_at: null,
              paid_at: null,
              payment_amount: null,
              filing_confirmation_number: null,
              payment_confirmation_number: null,
              proof_attached: false,
              notes: null,
              data: {},
            },
          ],
        },
        w1: {
          total_guam_withholding: 500,
          monthly_liabilities: [],
        },
        swica: {
          totals: { total_wages: 5000, employee_count: 1 },
          employees: [],
          wage_record_export_ready: true,
          wage_record_export_note: 'Ready',
          filing_upload_note: 'Draft only',
        },
        federal_941: {
          deposit_schedule: {
            note: 'Monthly depositor',
            confirmed: true,
            suggested_schedule: 'monthly',
            line16_box: 2,
            monthly_liabilities: [],
            liability_ties_out: true,
          },
          report: {
            lines: {
              line12_total_after_credits: 765,
              line5e_total_ss_medicare: 765,
            },
          },
        },
        review_checks: [],
        pay_periods: [],
        form_500: { deposits: [] },
        component_taxability: [],
      },
    });
    apiMocks.payrollFilingResponsibilities.mockResolvedValue({
      data: {
        tax_year: 2026,
        quarter: 3,
        scope: 'quarterly',
        source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 1, mixed_sources: false },
        filings: {},
        blockers: [],
      },
      permissions: { can_record: false },
    });
    apiMocks.payrollFilingRecord.mockRejectedValue(new Error('network error'));

    renderReportPanel(<QuarterlyCompliancePacketPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Packet' }));
    expect(await screen.findByText('Accepted')).toBeTruthy();

    const statusSelect = screen.getByLabelText('Status') as HTMLSelectElement;
    expect(statusSelect.disabled).toBe(true);
    expect(screen.getByText('Agency acceptance recorded — preparation is complete.')).toBeTruthy();
    expect(apiMocks.updateQuarterlyComplianceTask).not.toHaveBeenCalled();
  });

  it('preserves packet-supplied filing_status on editable submitted filings after an evidence load error', async () => {
    apiMocks.quarterlyCompliancePacket.mockResolvedValue({
      report: {
        meta: {
          company_name: 'Pacific Demo Co',
          quarter_label: 'Q3 2026',
          quarter_start: '2026-07-01',
          quarter_end: '2026-09-30',
        },
        due_dates: {
          official_due_date: '2026-11-02',
          internal_target_date: '2026-10-07',
        },
        employee_completeness: {
          total_employees: 1,
          blocking_count: 0,
          warning_count: 0,
          employees: [],
        },
        filing_gate: {
          tax_year: 2026,
          quarter: 3,
          scope: 'quarterly',
          source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 2, mixed_sources: false },
          filings: {},
          blockers: [],
        },
        workflow: {
          id: 10,
          status: 'in_progress',
          tasks: [
            {
              id: 101,
              task_type: 'w1',
              title: 'Guam W-1',
              status: 'ready_to_file',
              filing_status: 'submitted',
              due_date: '2026-11-02',
              internal_target_date: '2026-10-07',
              assigned_to: null,
              reviewed_by: null,
              reviewed_at: null,
              filed_at: null,
              paid_at: null,
              payment_amount: null,
              filing_confirmation_number: null,
              payment_confirmation_number: null,
              proof_attached: false,
              notes: null,
              data: {},
            },
          ],
        },
        w1: { total_guam_withholding: 500, monthly_liabilities: [] },
        swica: { totals: { total_wages: 5000, employee_count: 1 }, employees: [], wage_record_export_ready: true, wage_record_export_note: 'Ready', filing_upload_note: 'Draft only' },
        federal_941: {
          deposit_schedule: { note: 'Monthly depositor', confirmed: true, suggested_schedule: 'monthly', line16_box: 2, monthly_liabilities: [], liability_ties_out: true },
          report: { lines: { line12_total_after_credits: 765, line5e_total_ss_medicare: 765 } },
        },
        review_checks: [],
        pay_periods: [],
        form_500: { deposits: [] },
        component_taxability: [],
      },
    });
    apiMocks.payrollFilingResponsibilities.mockResolvedValue({
      data: {
        tax_year: 2026,
        quarter: 3,
        scope: 'quarterly',
        source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 1, mixed_sources: false },
        filings: {},
        blockers: [],
      },
      permissions: { can_record: false },
    });
    apiMocks.payrollFilingRecord.mockRejectedValue(new Error('network error'));
    apiMocks.updateQuarterlyComplianceTask.mockResolvedValue({
      task: {
        id: 101,
        task_type: 'w1',
        title: 'Guam W-1',
        status: 'needs_review',
        due_date: '2026-11-02',
        internal_target_date: '2026-10-07',
        assigned_to: null,
        reviewed_by: null,
        reviewed_at: null,
        filed_at: null,
        paid_at: null,
        payment_amount: null,
        filing_confirmation_number: null,
        payment_confirmation_number: null,
        proof_attached: false,
        notes: null,
        data: {},
      },
    });

    renderReportPanel(<QuarterlyCompliancePacketPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Packet' }));
    expect(await screen.findByText('Submitted')).toBeTruthy();

    const statusSelect = screen.getByLabelText('Status') as HTMLSelectElement;
    expect(statusSelect.disabled).toBe(false);
    fireEvent.change(statusSelect, { target: { value: 'needs_review' } });
    await waitFor(() => expect(apiMocks.updateQuarterlyComplianceTask).toHaveBeenCalledWith(101, { status: 'needs_review' }));
    expect(screen.getByText('Submitted')).toBeTruthy();
  });

  it('locks Federal Form 941 worksheet inputs and Schedule B status when Form 941 is accepted', async () => {
    apiMocks.quarterlyCompliancePacket.mockResolvedValue({
      report: {
        meta: {
          company_name: 'Pacific Demo Co',
          year: new Date().getFullYear(),
          quarter_label: 'Q3 2026',
          quarter_start: '2026-07-01',
          quarter_end: '2026-09-30',
        },
        official_form_template: {
          available: true,
        },
        due_dates: {
          official_due_date: '2026-11-02',
          internal_target_date: '2026-10-07',
        },
        employee_completeness: {
          total_employees: 1,
          blocking_count: 0,
          warning_count: 0,
          employees: [],
        },
        filing_gate: {
          tax_year: 2026,
          quarter: 3,
          scope: 'quarterly',
          source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 1, mixed_sources: false },
          filings: {},
          blockers: [],
        },
        workflow: {
          id: 11,
          status: 'in_progress',
          tasks: [
            {
              id: 201,
              task_type: 'federal_941',
              title: 'Federal Form 941',
              status: 'ready_to_file',
              filing_status: 'accepted',
              due_date: '2026-11-02',
              internal_target_date: '2026-10-07',
              assigned_to: null,
              reviewed_by: null,
              reviewed_at: null,
              filed_at: null,
              paid_at: null,
              payment_amount: null,
              filing_confirmation_number: null,
              payment_confirmation_number: null,
              proof_attached: false,
              notes: 'Signed Q3 941',
              data: { final_line12: '1500.00' },
            },
            {
              id: 202,
              task_type: 'schedule_b',
              title: 'Schedule B liability schedule',
              status: 'ready_to_file',
              due_date: '2026-11-02',
              internal_target_date: '2026-10-07',
              assigned_to: null,
              reviewed_by: null,
              reviewed_at: null,
              filed_at: null,
              paid_at: null,
              payment_amount: null,
              filing_confirmation_number: null,
              payment_confirmation_number: null,
              proof_attached: false,
              notes: null,
              data: {},
            },
          ],
        },
        w1: {
          total_guam_withholding: 500,
          monthly_liabilities: [],
        },
        swica: {
          totals: { total_wages: 5000, employee_count: 1 },
          employees: [],
          wage_record_export_ready: true,
          wage_record_export_note: 'Ready',
          filing_upload_note: 'Draft only',
        },
        federal_941: {
          deposit_schedule: {
            note: 'Semiweekly depositor',
            confirmed: true,
            suggested_schedule: 'semiweekly',
            line16_box: 3,
            monthly_liabilities: [],
            liability_ties_out: true,
          },
          report: {
            lines: {
              line12_total_after_credits: 1500,
              line5e_total_ss_medicare: 1500,
            },
          },
        },
        review_checks: [],
        pay_periods: [],
        form_500: { deposits: [] },
        component_taxability: [],
      },
    });
    apiMocks.payrollFilingResponsibilities.mockResolvedValue({
      data: {
        tax_year: 2026,
        quarter: 3,
        scope: 'quarterly',
        source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 1, mixed_sources: false },
        filings: {},
        blockers: [],
      },
      permissions: { can_record: false },
    });
    apiMocks.payrollFilingRecord.mockResolvedValue({
      filing: {
        id: 88,
        filing_type: 'federal_941',
        tax_year: 2026,
        quarter: 3,
        status: 'accepted',
        confirmation_number: 'MEF-941-ACC',
        submitted_at: '2026-10-20T02:00:00Z',
        resolved_at: '2026-10-21T02:00:00Z',
        events: [],
      },
      filings: [],
      amendments: [],
      downloads: [],
    });

    renderReportPanel(<QuarterlyCompliancePacketPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Packet' }));
    expect(await screen.findByText('Accepted')).toBeTruthy();

    const federalStatus = document.getElementById('quarterly-task-status-201') as HTMLSelectElement;
    const scheduleBStatus = document.getElementById('quarterly-task-status-202') as HTMLSelectElement;
    expect(federalStatus.disabled).toBe(true);
    expect(scheduleBStatus.disabled).toBe(true);
    expect(screen.getByText('Agency acceptance recorded for Federal Form 941 — preparation is complete.')).toBeTruthy();

    const line12Input = screen.getByLabelText('Reviewed final line 12 ($)') as HTMLInputElement;
    const worksheetFieldset = line12Input.closest('fieldset') as HTMLFieldSetElement;
    const saveLine12Button = screen.getByRole('button', { name: /Save (final line 12|worksheet and date)/ }) as HTMLButtonElement;
    expect(worksheetFieldset.disabled).toBe(true);
    expect(line12Input.disabled).toBe(true);
    expect(saveLine12Button.disabled).toBe(true);
    expect(screen.getByText('Agency acceptance recorded — worksheet values are locked.')).toBeTruthy();

    apiMocks.quarterlyCompliancePacketOfficialFormDefaults.mockResolvedValue({
      data: {
        form_type: 'form_941',
        title: 'Federal Form 941',
        company_name: 'Pacific Demo Co',
        ein: '66-2026101',
        lines: {
          line5a_ss_wages: '5000.00',
          line12_total_after_credits: '1500.00',
        },
      },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Review 941' }));
    const reviewDialog = await screen.findByRole('dialog', { name: 'Government form review' });
    expect(await within(reviewDialog).findByText('Federal Form 941 — Accepted (Read-only)')).toBeTruthy();
    expect(within(reviewDialog).getByRole('status').textContent).toContain('locked read-only');
    const companyNameInput = within(reviewDialog).getByDisplayValue('Pacific Demo Co') as HTMLInputElement;
    const ssWagesInput = within(reviewDialog).getByDisplayValue('5000.00') as HTMLInputElement;
    expect(within(reviewDialog).getByText('Line 5a — Social Security wages')).toBeTruthy();
    expect(companyNameInput.disabled).toBe(true);
    expect(ssWagesInput.disabled).toBe(true);
    expect((within(reviewDialog).getByRole('button', { name: 'Preview PDF' }) as HTMLButtonElement).disabled).toBe(false);
    expect((within(reviewDialog).getByRole('button', { name: 'Download PDF' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('locks Form 941, Schedule B, and Form 500 immediately and refreshes evidence when a stale tab hits a 409 accepted_filing_locked conflict', async () => {
    apiMocks.quarterlyCompliancePacket.mockResolvedValue({
      report: {
        meta: {
          company_name: 'Pacific Demo Co',
          quarter_label: 'Q3 2026',
          quarter_start: '2026-07-01',
          quarter_end: '2026-09-30',
        },
        due_dates: {
          official_due_date: '2026-11-02',
          internal_target_date: '2026-10-07',
        },
        employee_completeness: {
          total_employees: 1,
          blocking_count: 0,
          warning_count: 0,
          employees: [],
        },
        filing_gate: {
          tax_year: 2026,
          quarter: 3,
          scope: 'quarterly',
          source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 1, mixed_sources: false },
          filings: {},
          blockers: [],
        },
        workflow: {
          id: 12,
          status: 'in_progress',
          tasks: [
            {
              id: 300,
              task_type: 'form_500',
              title: 'Guam Form 500 deposits',
              status: 'ready_to_file',
              filing_status: 'submitted',
              due_date: '2026-11-02',
              internal_target_date: '2026-10-07',
              assigned_to: null,
              reviewed_by: null,
              reviewed_at: null,
              filed_at: null,
              paid_at: null,
              payment_amount: null,
              filing_confirmation_number: null,
              payment_confirmation_number: null,
              proof_attached: false,
              notes: null,
              data: {},
            },
            {
              id: 301,
              task_type: 'federal_941',
              title: 'Federal Form 941',
              status: 'ready_to_file',
              filing_status: 'submitted',
              due_date: '2026-11-02',
              internal_target_date: '2026-10-07',
              assigned_to: null,
              reviewed_by: null,
              reviewed_at: null,
              filed_at: null,
              paid_at: null,
              payment_amount: null,
              filing_confirmation_number: null,
              payment_confirmation_number: null,
              proof_attached: false,
              notes: null,
              data: { final_line12: '1500.00' },
            },
            {
              id: 302,
              task_type: 'schedule_b',
              title: 'Schedule B liability schedule',
              status: 'ready_to_file',
              due_date: '2026-11-02',
              internal_target_date: '2026-10-07',
              assigned_to: null,
              reviewed_by: null,
              reviewed_at: null,
              filed_at: null,
              paid_at: null,
              payment_amount: null,
              filing_confirmation_number: null,
              payment_confirmation_number: null,
              proof_attached: false,
              notes: null,
              data: {},
            },
          ],
        },
        w1: { total_guam_withholding: 500, monthly_liabilities: [] },
        swica: {
          totals: { total_wages: 5000, employee_count: 1 },
          employees: [],
          wage_record_export_ready: true,
          wage_record_export_note: 'Ready',
          filing_upload_note: 'Draft only',
        },
        federal_941: {
          deposit_schedule: {
            note: 'Semiweekly depositor',
            confirmed: true,
            suggested_schedule: 'semiweekly',
            line16_box: 3,
            monthly_liabilities: [],
            liability_ties_out: true,
          },
          report: {
            lines: {
              line12_total_after_credits: 1500,
              line5e_total_ss_medicare: 1500,
            },
          },
        },
        review_checks: [],
        pay_periods: [],
        form_500: { deposits: [] },
        component_taxability: [],
      },
    });
    apiMocks.payrollFilingResponsibilities.mockResolvedValue({
      data: {
        tax_year: 2026,
        quarter: 3,
        scope: 'quarterly',
        source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 1, mixed_sources: false },
        filings: {},
        blockers: [],
      },
      permissions: { can_record: false },
    });
    apiMocks.payrollFilingRecord.mockRejectedValue(new Error('network error'));
    apiMocks.updateQuarterlyComplianceTask.mockRejectedValue(
      new ApiError(
        'Agency acceptance is recorded for Federal Form 941; record a correction-needed filing event before changing preparation status or worksheet data.',
        409,
        undefined,
        { code: 'accepted_filing_locked' },
      ),
    );

    renderReportPanel(<QuarterlyCompliancePacketPanel />);
    fireEvent.click(screen.getByRole('button', { name: 'View Packet' }));
    await waitFor(() => expect(screen.getAllByText('Submitted')).toHaveLength(2));

    const form500Status = document.getElementById('quarterly-task-status-300') as HTMLSelectElement;
    const federalStatus = document.getElementById('quarterly-task-status-301') as HTMLSelectElement;
    const scheduleBStatus = document.getElementById('quarterly-task-status-302') as HTMLSelectElement;
    expect(form500Status.disabled).toBe(false);
    expect(federalStatus.disabled).toBe(false);
    expect(scheduleBStatus.disabled).toBe(false);

    const initialForm500Loads = apiMocks.payrollFilingRecord.mock.calls.filter(
      ([filingType]) => filingType === 'form_500_payment',
    ).length;

    fireEvent.change(federalStatus, { target: { value: 'in_progress' } });

    expect(await screen.findByText(/Agency acceptance is recorded for Federal Form 941;/)).toBeTruthy();
    await waitFor(() => {
      expect(federalStatus.disabled).toBe(true);
      expect(scheduleBStatus.disabled).toBe(true);
    });
    expect(screen.getByText('Agency acceptance recorded for Federal Form 941 — preparation is complete.')).toBeTruthy();

    fireEvent.change(form500Status, { target: { value: 'in_progress' } });
    await waitFor(() => expect(form500Status.disabled).toBe(true));
    expect(screen.getAllByText('Accepted')).toHaveLength(2);
    await waitFor(() => {
      const refreshedForm500Loads = apiMocks.payrollFilingRecord.mock.calls.filter(
        ([filingType]) => filingType === 'form_500_payment',
      ).length;
      expect(refreshedForm500Loads).toBeGreaterThan(initialForm500Loads);
    });
  });
});
