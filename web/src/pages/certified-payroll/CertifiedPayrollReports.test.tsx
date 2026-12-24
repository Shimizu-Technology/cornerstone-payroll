// @vitest-environment jsdom
import { act, cleanup, render as rtlRender, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import type { CertifiedReportRecord, CertifiedReportsResponse } from '@/services/certified-payroll';
import { CertifiedPayrollReports } from './CertifiedPayrollReports';
import { shortDate } from './labels';

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isClient: false }) }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title }: { title: string }) => <header><h1>{title}</h1></header>,
}));
vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn() },
}));

const days = ['2026-06-07', '2026-06-08', '2026-06-09', '2026-06-10', '2026-06-11', '2026-06-12', '2026-06-13'];
const zero = '0.0000';

function report(overrides: Partial<CertifiedReportRecord> = {}): CertifiedReportRecord {
  const totals = { workers: 1, rows: 2, st_hours: '36.0000', ot_hours: zero, fringe_credit_total: '0.00', cash_in_lieu_total: '20.00', project_gross: '599.68' };
  return {
    id: 31, project_id: 5, project_code: 'PROJ-A', label: '#1', payroll_sequence_number: 1, revision_number: 0, revision_reason: null,
    supersedes_report_id: null, week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', no_work_performed: false, final_report: false,
    status: 'draft', wd_references: [{ regime_key: 'federal_dbra', wd_number: 'GU20260010', modification_number: '1' }], totals,
    snapshot_sha256: 'a'.repeat(64), built_at: '2026-06-20T00:00:00Z', built_by_name: 'Sample Admin', ready_at: null, ready_by_name: null,
    stale: false,
    snapshot: {
      days, totals,
      rows: [
        { entry_number: 1, employee_id: 9, worker_name: 'Joaquin Cruz', classification_code: 'LAB', classification_name: 'Laborer: Common or General',
          apprentice: false, apprentice_level: null, daily: days.map((date, index) => ({ date, st_hours: [1, 2].includes(index) ? '8.0000' : index === 3 ? '4.0000' : zero, ot_hours: zero })),
          st_hours: '20.0000', ot_hours: zero, basic_rate: '15.0000', basic_rate_display: '15.00', ot_rate: null, ot_rate_display: null,
          cash_in_lieu_total: '0.00', fringe_credit_total: '0.00', project_gross: '300.00', wd_references: [] },
        { entry_number: 2, employee_id: 9, worker_name: 'Joaquin Cruz', classification_code: 'CARP', classification_name: 'Carpenter (Form Work Only)',
          apprentice: false, apprentice_level: null, daily: days.map((date) => ({ date, st_hours: zero, ot_hours: zero })),
          st_hours: '16.0000', ot_hours: zero, basic_rate: '17.4800', basic_rate_display: '17.48', ot_rate: null, ot_rate_display: null,
          cash_in_lieu_total: '20.00', fringe_credit_total: '0.00', project_gross: '299.68', wd_references: [] },
      ],
      workers: [{ employee_id: 9, worker_name: 'Joaquin Cruz', worker_identifier: 'XXX-XX-6789',
        all_work: { paycheck_covers: [{ start_date: '2026-06-07', end_date: '2026-06-13', pay_date: '2026-06-19' }],
          gross: '797.27', net: '700.00', other_net_additions: '0.00',
          deductions: { withholding_tax: '40.00', social_security_tax: '49.43', medicare_tax: '7.84', other: [], total: '97.27' } } }],
    },
    ...overrides,
  };
}

function listing(overrides: Partial<CertifiedReportsResponse> = {}): CertifiedReportsResponse {
  return {
    can_manage: true,
    projects: [{ id: 5, code: 'PROJ-A', name: 'Project A', status: 'active', requires_no_work_reports: true }],
    project: { id: 5, code: 'PROJ-A', name: 'Project A', status: 'active', requires_no_work_reports: true, next_payroll_sequence_number: 1, starts_on: '2026-06-07' },
    weeks: [
      { week_starting_on: '2026-06-14', week_ending_on: '2026-06-20', state: 'no_work_needed', message: null, report_id: null, report_label: null },
      { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', state: 'ready', message: null, report_id: null, report_label: null },
    ],
    reports: [],
    ...overrides,
  };
}

function renderPage() {
  const router = createMemoryRouter([
    { path: '/companies/:companyId/certified-payroll/reports', element: <CertifiedPayrollReports /> },
  ], { initialEntries: ['/companies/4/certified-payroll/reports'] });
  rtlRender(<RouterProvider router={router} />, { wrapper: FeedbackProvider });
  return router;
}

describe('CertifiedPayrollReports', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(cleanup);

  it('shows the off state when the module is off', async () => {
    vi.mocked(api.get).mockRejectedValue(new ApiError('Certified payroll is turned off for this company.', 403, undefined, { code: 'module_off', error: 'Certified payroll is turned off for this company.' }));
    renderPage();
    expect(await screen.findByRole('heading', { name: 'Certified payroll is turned off for this company.' })).toBeTruthy();
  });

  it('offers to build only the oldest open week, then opens the new report', async () => {
    vi.mocked(api.get).mockImplementation(async (path: string) => {
      if (path.endsWith('/reports/31')) return { can_manage: true, report: report() };
      return vi.mocked(api.post).mock.calls.length ? listing({ weeks: listing().weeks.slice(0, 1), reports: [report()] }) : listing();
    });
    vi.mocked(api.post).mockResolvedValue({ report: report() });
    renderPage();

    const buttons = await screen.findAllByRole('button', { name: /Build/ });
    expect(buttons).toHaveLength(1);
    expect(buttons[0].textContent).toContain('Build report #1');
    expect(screen.queryByText(/Build No Work report/)).toBeNull();
    await userEvent.click(buttons[0]);
    expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/reports', { project_id: 5, week_starting_on: '2026-06-07' }, { companyId: 4 });

    const rows = await screen.findAllByText('Laborer: Common or General');
    expect(rows.length).toBeGreaterThan(0);
    expect(screen.getAllByText('$299.68').length).toBeGreaterThan(0);
    expect(screen.getByText('Gross $797.27 · Deductions $97.27 · Net $700.00')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Mark ready for signature' })).toBeTruthy();
  });

  it('warns about a stale draft and disables marking it ready', async () => {
    vi.mocked(api.get).mockImplementation(async (path: string) => (path.endsWith('/reports/31')
      ? { can_manage: true, report: report({ stale: true }) }
      : listing({ weeks: [], reports: [report()] })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    const warning = await screen.findByText(/Payroll data for this week changed/);
    expect(within(warning).queryByText(/Rebuild it before marking it ready/) ?? warning).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Mark ready for signature' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('disables Mark as Final with the reason while a later report exists', async () => {
    const later = report({ id: 32, label: '#2', payroll_sequence_number: 2, week_starting_on: '2026-06-14', week_ending_on: '2026-06-20' });
    vi.mocked(api.get).mockImplementation(async (path: string) => (path.endsWith('/reports/31')
      ? { can_manage: true, report: report() }
      : listing({ weeks: [], reports: [later, report()] })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1 ·/ }));
    const button = await screen.findByRole('button', { name: 'Mark as Final report' }) as HTMLButtonElement;
    expect(button.disabled).toBe(true);
    expect(screen.getByText(/Report #2 covers a later week, so only the project's last report can be marked Final/)).toBeTruthy();
  });

  it('says when a paycheck covers dates outside the report week', async () => {
    const base = report();
    const snapshot = base.snapshot!;
    const worker = { ...snapshot.workers[0], all_work: { ...snapshot.workers[0].all_work,
      paycheck_covers: [{ start_date: '2026-06-07', end_date: '2026-06-20', pay_date: '2026-06-26' }] } };
    vi.mocked(api.get).mockImplementation(async (path: string) => (path.endsWith('/reports/31')
      ? { can_manage: true, report: { ...base, snapshot: { ...snapshot, workers: [worker] } } }
      : listing({ weeks: [], reports: [base] })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    expect(await screen.findByText(/Paycheck for Jun 7, 2026 – Jun 20, 2026\. Full paycheck; it also appears on the other week\(s\) it covers\./)).toBeTruthy();
  });

  it('drops the old company\'s project and open report when the company changes', async () => {
    const twoProjects = listing({
      projects: [...listing().projects, { id: 6, code: 'PROJ-B', name: 'Project B', status: 'active', requires_no_work_reports: false }],
    });
    vi.mocked(api.get).mockImplementation(async (path: string, params?: unknown) => {
      if (path.endsWith('/reports/31')) return { can_manage: true, report: report() };
      return params ? { ...twoProjects, project: { ...twoProjects.project!, id: 6, code: 'PROJ-B', name: 'Project B' } } : twoProjects;
    });
    const router = renderPage();
    await userEvent.selectOptions(await screen.findByLabelText('Project'), '6');
    await waitFor(() => expect(api.get).toHaveBeenCalledWith('/admin/certified_payroll/reports', { project_id: 6 }, expect.objectContaining({ companyId: 4 })));

    vi.mocked(api.get).mockClear();
    await act(() => router.navigate('/companies/9/certified-payroll/reports'));
    await waitFor(() => expect(api.get).toHaveBeenCalledWith('/admin/certified_payroll/reports', undefined, expect.objectContaining({ companyId: 9 })));
    expect(api.get).not.toHaveBeenCalledWith('/admin/certified_payroll/reports', { project_id: 6 }, expect.objectContaining({ companyId: 9 }));
  });

  it('formats ISO dates without shifting the day', () => {
    expect(shortDate('2026-06-07')).toBe('Jun 7, 2026');
  });
});
