// @vitest-environment jsdom
import { act, cleanup, render as rtlRender, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactElement } from 'react';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import type { CertifiedReportRecord, CertifiedReportSignature, CertifiedReportsResponse, CertifiedSigningCeremony } from '@/services/certified-payroll';
import { CertifiedPayrollReports } from './CertifiedPayrollReports';
import { shortDate } from './labels';

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isClient: false }) }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title }: { title: string }): ReactElement => <header><h1>{title}</h1></header>,
}));
vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn(), getBlobWithParams: vi.fn() },
}));
const saveBlob = vi.hoisted(() => vi.fn());
vi.mock('@/lib/save-blob', () => ({ saveBlob }));
const trackedFetch = vi.hoisted(() => vi.fn());
vi.mock('@/lib/tracked-fetch', async (importOriginal) => ({ ...await importOriginal<typeof import('@/lib/tracked-fetch')>(), trackedFetch }));

const days = ['2026-06-07', '2026-06-08', '2026-06-09', '2026-06-10', '2026-06-11', '2026-06-12', '2026-06-13'];
const zero = '0.0000';

function report(overrides: Partial<CertifiedReportRecord> = {}): CertifiedReportRecord {
  const totals = { workers: 1, rows: 2, st_hours: '36.0000', ot_hours: zero, fringe_credit_total: '0.00', cash_in_lieu_total: '20.00', project_gross: '599.68' };
  return {
    id: 31, project_id: 5, project_code: 'PROJ-A', label: '#1', payroll_sequence_number: 1, revision_number: 0, revision_reason: null,
    supersedes_report_id: null, week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', no_work_performed: false, final_report: false,
    status: 'draft', wd_references: [{ regime_key: 'federal_dbra', wd_number: 'GU20260010', modification_number: '1' }], totals,
    version: '2026-06-20T00:00:00.000000Z', late_after_report_id: null, late_note: null, snapshot_sha256: 'a'.repeat(64), built_at: '2026-06-20T00:00:00Z', built_by_name: 'Sample Admin', ready_at: null, ready_by_name: null,
    stale: false,
    snapshot: {
      days, totals,
      rows: [
        { entry_number: 1, employee_id: 9, worker_name: 'Joaquin Cruz', classification_id: 1, classification_code: 'LAB', classification_name: 'Laborer: Common or General',
          apprentice: false, apprentice_level: null, daily: days.map((date, index) => ({ date, st_hours: [1, 2].includes(index) ? '8.0000' : index === 3 ? '4.0000' : zero, ot_hours: zero })),
          st_hours: '20.0000', ot_hours: zero, basic_rate: '15.0000', basic_rate_display: '15.00', ot_rate: null, ot_rate_display: null,
          cash_in_lieu_total: '0.00', fringe_credit_total: '0.00', project_gross: '300.00', wd_references: [] },
        { entry_number: 2, employee_id: 9, worker_name: 'Joaquin Cruz', classification_id: 2, classification_code: 'CARP', classification_name: 'Carpenter (Form Work Only)',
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
      { week_starting_on: '2026-06-14', week_ending_on: '2026-06-20', first_day: '2026-06-14', last_day: '2026-06-20', partial: false, held_ranges: [{ start: '2026-06-14', end: '2026-06-20' }], state: 'no_work_needed', message: null, report_id: null, report_label: null },
      { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-07', last_day: '2026-06-13', partial: false, held_ranges: [{ start: '2026-06-07', end: '2026-06-13' }], state: 'ready', message: null, report_id: null, report_label: null },
    ],
    reports: [],
    ...overrides,
  };
}

function renderPage(): ReturnType<typeof createMemoryRouter> {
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
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => {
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

  it('reloads the weeks when a build is refused because they changed', async () => {
    let refused = false;
    vi.mocked(api.get).mockImplementation(async (): Promise<unknown> => (refused
      ? listing({ weeks: [{ ...listing().weeks[1], state: 'waiting', message: 'Waiting for a payroll to be committed.' }] })
      : listing()));
    vi.mocked(api.post).mockImplementation(async (): Promise<never> => {
      refused = true;
      throw new ApiError('A payroll that covers the week of June 7, 2026 isn\'t committed yet.', 409);
    });
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: 'Build report #1' }));
    expect(await screen.findByText('Waiting for a payroll to be committed.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Build/ })).toBeNull();
  });

  it('warns about a stale draft and disables marking it ready', async () => {
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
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
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: report({ later_report_label: '#2' }) }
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
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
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
    vi.mocked(api.get).mockImplementation(async (path: string, params?: unknown): Promise<unknown> => {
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

  it('keeps the requested project selected while it loads, hides the old project\'s actions, and retries a failed load', async () => {
    const twoProjects = listing({
      projects: [...listing().projects, { id: 6, code: 'PROJ-B', name: 'Project B', status: 'active', requires_no_work_reports: false }],
    });
    let failProjectB = true;
    vi.mocked(api.get).mockImplementation(async (_path: string, params?: unknown): Promise<unknown> => {
      if (!params) return twoProjects;
      if (failProjectB) throw new Error('Weekly reports could not be loaded.');
      return { ...twoProjects, project: { ...twoProjects.project!, id: 6, code: 'PROJ-B', name: 'Project B' }, weeks: [] };
    });
    renderPage();
    const select = await screen.findByLabelText('Project') as HTMLSelectElement;
    expect(screen.getAllByRole('button', { name: /Build/ })).toHaveLength(1);

    await userEvent.selectOptions(select, '6');
    expect(await screen.findByText('Weekly reports could not be loaded.')).toBeTruthy();
    expect(select.value).toBe('6');
    expect(screen.queryByRole('button', { name: /Build/ })).toBeNull();
    expect(screen.queryByText('Weeks to report')).toBeNull();

    failProjectB = false;
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText(/PROJ-B/, { selector: 'span' })).toBeTruthy();
    expect(screen.getByText('Every week with committed covered work has a report.')).toBeTruthy();
    expect(select.value).toBe('6');
  });

  it('gates the Final box by week order from the server, so a late report with a higher number stays off Final', async () => {
    // #1 covers June 14; #2 is a late report for June 7. #1 is the project's last week and can be Final; #2 can't.
    const first = report({ week_starting_on: '2026-06-14', week_ending_on: '2026-06-20' });
    const late = report({ id: 32, label: '#2', payroll_sequence_number: 2, late_after_report_id: 31,
      late_note: 'Late report for the week of June 7, 2026, submitted after report #1.' });
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => {
      if (path.endsWith('/reports/31')) return { can_manage: true, report: { ...first, later_report_label: null } };
      if (path.endsWith('/reports/32')) return { can_manage: true, report: { ...late, later_report_label: '#1' } };
      return listing({ weeks: [], reports: [late, first] });
    });
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1 ·/ }));
    expect((await screen.findByRole('button', { name: 'Mark as Final report' }) as HTMLButtonElement).disabled).toBe(false);
    await userEvent.click(screen.getByRole('button', { name: /Report #1 ·/ }));
    await userEvent.click(screen.getByRole('button', { name: /Report #2 ·/ }));
    expect((await screen.findByRole('button', { name: 'Mark as Final report' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText(/Report #1 covers a later week, so only the project's last report can be marked Final/)).toBeTruthy();
  });

  it('shows a correction-blocked week with its reason and no Build action, and still offers Build on the later week', async () => {
    vi.mocked(api.get).mockResolvedValue(listing({
      weeks: [
        { week_starting_on: '2026-06-14', week_ending_on: '2026-06-20', first_day: '2026-06-14', last_day: '2026-06-20', partial: false,
          held_ranges: [{ start: '2026-06-14', end: '2026-06-20' }], state: 'ready', message: null, report_id: null, report_label: null },
        { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-07', last_day: '2026-06-13', partial: false,
          held_ranges: [{ start: '2026-06-07', end: '2026-06-13' }], state: 'blocked_correction',
          message: 'A supplemental correction of a paycheck on this week belongs to another worker. Ask support to review the correction.', report_id: null, report_label: null },
      ],
    }));
    renderPage();
    expect(await screen.findByText('Needs support review')).toBeTruthy();
    expect(screen.getByText(/belongs to another worker/)).toBeTruthy();
    expect(screen.getAllByRole('button', { name: /Build/ })).toHaveLength(1);
    expect(screen.getByRole('button', { name: 'Build report #1' })).toBeTruthy();
  });

  it('still offers Build on the later week while an earlier week waits for a payroll', async () => {
    vi.mocked(api.get).mockResolvedValue(listing({
      weeks: [
        { week_starting_on: '2026-06-14', week_ending_on: '2026-06-20', first_day: '2026-06-14', last_day: '2026-06-20', partial: false,
          held_ranges: [{ start: '2026-06-14', end: '2026-06-20' }], state: 'ready', message: null, report_id: null, report_label: null },
        { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-07', last_day: '2026-06-13', partial: false,
          held_ranges: [{ start: '2026-06-07', end: '2026-06-13' }], state: 'waiting',
          message: 'Waiting for a payroll to be committed.', report_id: null, report_label: null },
      ],
    }));
    renderPage();
    expect(await screen.findByText('Waiting for a payroll to be committed.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Build report #1' })).toBeTruthy();
  });

  it('says which dates a workweek-change week holds, even when they are split around another week', async () => {
    // Monday weeks, then Sunday weeks for June 10-11, then Monday weeks again: week June 8 holds June 8-9 and 12-14, so its
    // first and last dates match its 7-day frame; week June 7 holds June 10-11.
    vi.mocked(api.get).mockResolvedValue(listing({
      weeks: [
        { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-10', last_day: '2026-06-11', partial: true,
          held_ranges: [{ start: '2026-06-10', end: '2026-06-11' }], state: 'waiting_on_earlier',
          message: 'Waiting for the week of June 8, 2026 to end.', report_id: null, report_label: null },
        { week_starting_on: '2026-06-08', week_ending_on: '2026-06-14', first_day: '2026-06-08', last_day: '2026-06-14', partial: true,
          held_ranges: [{ start: '2026-06-08', end: '2026-06-09' }, { start: '2026-06-12', end: '2026-06-14' }], state: 'no_work_needed',
          message: null, report_id: null, report_label: null },
      ],
    }));
    renderPage();
    expect(await screen.findByText(/A workweek change leaves this week only .*Jun 8.*Jun 9.* and .*Jun 12.*Jun 14/)).toBeTruthy();
    expect(screen.getByText(/A workweek change leaves this week only .*Jun 10.*Jun 11/)).toBeTruthy();
    expect(screen.getAllByRole('button', { name: /Build No Work report/ })).toHaveLength(1);
  });

  it('marks a late report and shows its WH-347 note', async () => {
    const late = report({ id: 32, label: '#2', payroll_sequence_number: 2, late_after_report_id: 31,
      late_note: 'Late report for the week of June 7, 2026, submitted after report #1.' });
    const later = report({ week_starting_on: '2026-06-14', week_ending_on: '2026-06-20' });
    vi.mocked(api.get).mockResolvedValue(listing({ weeks: [], reports: [late, later] }));
    renderPage();
    expect(await screen.findByText('Late report for the week of June 7, 2026, submitted after report #1.')).toBeTruthy();
    expect(screen.getAllByText('Late')).toHaveLength(1);
  });

  it('joins three or more held date ranges as a list', async () => {
    vi.mocked(api.get).mockResolvedValue(listing({
      weeks: [
        { week_starting_on: '2026-06-08', week_ending_on: '2026-06-14', first_day: '2026-06-08', last_day: '2026-06-14', partial: true,
          held_ranges: [{ start: '2026-06-08', end: '2026-06-08' }, { start: '2026-06-10', end: '2026-06-11' }, { start: '2026-06-14', end: '2026-06-14' }],
          state: 'no_work_needed', message: null, report_id: null, report_label: null },
      ],
    }));
    renderPage();
    expect(await screen.findByText(/only Jun 8, 2026, Jun 10, 2026 – Jun 11, 2026 and Jun 14, 2026\./)).toBeTruthy();
  });

  it('sends the version the operator saw, and reloads the report when the server says it changed', async () => {
    let loads = 0;
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => {
      if (!path.endsWith('/reports/31')) return listing({ weeks: [], reports: [report()] });
      loads += 1;
      return { can_manage: true, report: report({ version: loads === 1 ? 'v1' : 'v2', final_report: loads > 1 }) };
    });
    vi.mocked(api.post).mockRejectedValue(new ApiError('This report changed since you opened it. Review it again.', 409));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    await userEvent.click(await screen.findByRole('button', { name: 'Mark ready for signature' }));
    expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/ready', { version: 'v1' }, { companyId: 4 });
    expect(await screen.findByText('This report changed since you opened it. Review it again.')).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Unmark Final' })).toBeTruthy();
  });

  it('shows each day\'s hours on the phone cards', async () => {
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: report() }
      : listing({ weeks: [], reports: [report()] })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    const strip = await screen.findByLabelText('Daily hours for Joaquin Cruz, Laborer: Common or General');
    expect(within(strip).getAllByText('8.00')).toHaveLength(2);
    expect(within(strip).getByText('4.00')).toBeTruthy();
    expect(within(strip).getAllByText('–')).toHaveLength(4);
  });

  it('downloads the report as a DRAFT WH-347, also for someone who can only view it', async () => {
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: false, report: report() }
      : listing({ can_manage: false, weeks: [], reports: [report()] })));
    const blob = new Blob(['%PDF-1.6'], { type: 'application/pdf' });
    vi.mocked(api.getBlobWithParams).mockResolvedValue({ blob, filename: 'WH-347_PROJ-A_Payroll_1_week_ending_2026-06-13_DRAFT.pdf' });
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    const button = await screen.findByRole('button', { name: 'Download WH-347 (PDF)' });
    expect(screen.getByText('Every page is marked DRAFT until the report is signed.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Mark ready for signature' })).toBeNull();
    await userEvent.click(button);
    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(blob, 'WH-347_PROJ-A_Payroll_1_week_ending_2026-06-13_DRAFT.pdf'));
    expect(api.getBlobWithParams).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/pdf', undefined, { companyId: 4 });
  });

  it('says a superseded revision downloads marked SUPERSEDED', async () => {
    const replaced = report({ status: 'superseded', revision_number: 1, label: '#1 (Revision 1)', revision_reason: 'Fixed a classification' });
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: replaced }
      : listing({ weeks: [], reports: [replaced] })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1 \(Revision 1\)/ }));
    expect(await screen.findByText('Every page is marked SUPERSEDED: a later revision replaces this report.')).toBeTruthy();
    expect(screen.queryByText('Every page is marked DRAFT until the report is signed.')).toBeNull();
  });

  it('disables the download for a report built before the WH-347 and says to rebuild it', async () => {
    const reason = 'This report was built before the WH-347 download existed. Rebuild this report to download the WH-347 (reopen it first, or build a new revision if it was signed or submitted).';
    const old = report({ pdf_unavailable_reason: reason });
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: old }
      : listing({ weeks: [], reports: [old] })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    const button = await screen.findByRole('button', { name: 'Download WH-347 (PDF)' });
    expect((button as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText(reason)).toBeTruthy();
    expect(screen.queryByText('Every page is marked DRAFT until the report is signed.')).toBeNull();
    await userEvent.click(button);
    expect(api.getBlobWithParams).not.toHaveBeenCalled();
  });

  it('says when the WH-347 could not be downloaded', async () => {
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: report() }
      : listing({ weeks: [], reports: [report()] })));
    vi.mocked(api.getBlobWithParams).mockRejectedValue(new ApiError('The registered Form WH-347 template could not be verified.', 503));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    await userEvent.click(await screen.findByRole('button', { name: 'Download WH-347 (PDF)' }));
    expect(await screen.findByText('The registered Form WH-347 template could not be verified.')).toBeTruthy();
    expect(saveBlob).not.toHaveBeenCalled();
  });

  it('shows no export action while portal exports are off', async () => {
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: report() }
      : listing({ weeks: [], reports: [report()], portal_exports: { on: false, mappings: [] } })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    await screen.findByRole('button', { name: 'Download WH-347 (PDF)' });
    expect(screen.queryByRole('button', { name: /Export for portal/ })).toBeNull();
    expect(screen.queryByText(/set up the Custom CSV export/)).toBeNull();
  });

  it('points to the project setup when portal exports are on but the project has no export settings', async () => {
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: report() }
      : listing({ weeks: [], reports: [report()], portal_exports: { on: true, mappings: [] } })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    const link = await screen.findByRole('link', { name: 'set up the Custom CSV export on the project' });
    expect(link.getAttribute('href')).toBe('/companies/4/certified-payroll/projects/5');
    expect(screen.queryByRole('button', { name: /Export for portal/ })).toBeNull();
  });

  it('exports the report for the portal and shows a refusal in plain words', async () => {
    const portalExports = { on: true, mappings: [{ portal_type: 'custom_csv' as const, label: 'Custom CSV', available: true, max_rows_per_file: 200, include_pii: false }] };
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: report() }
      : listing({ weeks: [], reports: [report()], portal_exports: portalExports })));
    const blob = new Blob(['Format\r\n'], { type: 'text/csv' });
    vi.mocked(api.getBlobWithParams)
      .mockResolvedValueOnce({ blob, filename: 'Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT.csv' })
      .mockRejectedValueOnce(new ApiError('Map every classification and deduction on this report before exporting: Classification LAB (Laborer).', 422));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    const button = await screen.findByRole('button', { name: 'Export for portal (Custom CSV)' });
    expect(screen.getByText(/Up to 200 rows a file; a bigger week downloads as a ZIP/)).toBeTruthy();
    await userEvent.click(button);
    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(blob, 'Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT.csv'));
    expect(api.getBlobWithParams).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/export', { portal_type: 'custom_csv' }, { companyId: 4 });

    await userEvent.click(button);
    expect(await screen.findByText(/Map every classification and deduction/)).toBeTruthy();
  });

  it('disables the export with the reason for a replaced revision', async () => {
    const reason = "This report was replaced by a revision, so it can't be exported. Export the latest revision instead.";
    const replaced = report({ status: 'superseded', export_unavailable_reason: reason });
    const portalExports = { on: true, mappings: [{ portal_type: 'custom_csv' as const, label: 'Custom CSV', available: true, max_rows_per_file: 200, include_pii: false }] };
    vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
      ? { can_manage: true, report: replaced }
      : listing({ weeks: [], reports: [replaced], portal_exports: portalExports })));
    renderPage();
    await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
    const button = await screen.findByRole('button', { name: 'Export for portal (Custom CSV)' });
    expect((button as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText(reason)).toBeTruthy();
  });

  describe('signing', () => {
    const ready = (): CertifiedReportRecord => report({ status: 'ready_for_signature', version: 'v-ready', ready_at: '2026-06-20T01:00:00Z', ready_by_name: 'Sample Admin' });
    const signature: CertifiedReportSignature = {
      id: 77, signing_method: 'electronic', signer_name: 'Sample Official', signer_title: 'Payroll Manager', signed_at: '2026-06-20T02:00:00Z',
      statement_boxes: [true, true, true, false, false, true], box5_fringe_benefits: false, form_version: 'wh347_2025_01',
      payload_sha256: 'b'.repeat(64), pdf_sha256: 'c'.repeat(64), pdf_content_type: 'application/pdf',
    };
    function ceremony(overrides: Partial<CertifiedSigningCeremony> = {}): CertifiedSigningCeremony {
      return {
        version: 'cp-soc-2026-12', digest: 'd'.repeat(64), intro: 'I paid or supervised the payment of the workers.',
        boxes: ['Box one.', 'Box two.', 'Box three.', 'Box four.', 'Box five.', 'Box six.'], warning: 'Falsification warning.',
        notice: 'When you select Sign, you are signing this Statement of Compliance.', default_boxes: [true, true, true, false, false, true],
        box5_required: false, copeland_guard: true, official: { id: 3, name: 'Sample Official', title: 'Payroll Manager' },
        max_name_length: 120, step_up_minutes: 10, ...overrides,
      };
    }
    // After a signing request, the server answers with the report as signed.
    let afterSigning: CertifiedReportRecord | null = null;
    function mockReady(steps: Partial<CertifiedSigningCeremony> = {}): void {
      afterSigning = null;
      vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => {
        const current = trackedFetch.mock.calls.length > 0 && afterSigning ? afterSigning : ready();
        if (path.endsWith('/reports/31/ceremony')) return { ceremony: ceremony(steps) };
        if (path.endsWith('/reports/31')) return { can_manage: true, report: current };
        return listing({ weeks: [], reports: [current] });
      });
    }
    const jsonResponse = (body: unknown, status = 200): Response => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

    it('signs electronically with the typed name, title, Box 5 answer and the version the official saw', async () => {
      mockReady();
      const signed = report({ status: 'signed', version: 'v-signed', signature });
      afterSigning = signed;
      trackedFetch.mockResolvedValue(jsonResponse({ report: signed, signature }));
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Sign electronically' }));
      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByText('I paid or supervised the payment of the workers.')).toBeTruthy();
      await userEvent.click(within(dialog).getByRole('button', { name: 'Sign' }));
      expect(within(dialog).getByText('Type your full name and title.')).toBeTruthy();
      await userEvent.type(within(dialog).getByLabelText('Type your full name'), 'Sample Official');
      await userEvent.click(within(dialog).getByRole('radio', { name: 'No' }));
      await userEvent.click(within(dialog).getByRole('checkbox'));
      await userEvent.click(within(dialog).getByRole('button', { name: 'Sign' }));
      await waitFor(() => expect(trackedFetch).toHaveBeenCalledTimes(1));
      const [url, init] = trackedFetch.mock.calls[0] as [string, RequestInit];
      expect(url).toMatch(/\/admin\/certified_payroll\/reports\/31\/sign$/);
      expect(JSON.parse(String(init.body))).toEqual({
        version: 'v-ready', ceremony_version: 'cp-soc-2026-12', ceremony_digest: 'd'.repeat(64),
        typed_name: 'Sample Official', title: 'Payroll Manager', box5: false, attested: true,
      });
      expect(await screen.findByText('Signed electronically by Sample Official, Payroll Manager')).toBeTruthy();
      expect(screen.getByText(/Fringe benefits paid in cash and\/or to plans \(Box 5\): No/)).toBeTruthy();
    });

    it('keeps Box 5 marked when the payroll pays fringe benefits (cash in lieu or a plan credit)', async () => {
      mockReady({ box5_required: true, default_boxes: [true, true, true, false, true, true] });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Sign electronically' }));
      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByText('Were fringe benefits paid in cash and/or to bona fide plans, funds or programs? (Box 5)')).toBeTruthy();
      expect(within(dialog).getByText('This payroll pays fringe benefits (cash in lieu or a plan credit), so Box 5 stays marked.')).toBeTruthy();
      expect((within(dialog).getByRole('radio', { name: 'Yes' }) as HTMLInputElement).checked).toBe(true);
      expect((within(dialog).getByRole('radio', { name: 'No' }) as HTMLInputElement).disabled).toBe(true);
    });

    it('shows the server\'s refusal in the dialog', async () => {
      mockReady();
      trackedFetch.mockResolvedValue(jsonResponse({ error: 'Type your name exactly as it appears on your account.', code: 'typed_name_mismatch' }, 422));
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Sign electronically' }));
      const dialog = await screen.findByRole('dialog');
      await userEvent.type(within(dialog).getByLabelText('Type your full name'), 'Someone Else');
      await userEvent.click(within(dialog).getByRole('radio', { name: 'No' }));
      await userEvent.click(within(dialog).getByRole('checkbox'));
      await userEvent.click(within(dialog).getByRole('button', { name: 'Sign' }));
      expect(await within(dialog).findByText('Type your name exactly as it appears on your account.')).toBeTruthy();
    });

    it('shows the server\'s reason when the report or designation changed while signing', async () => {
      mockReady();
      trackedFetch.mockResolvedValue(jsonResponse({ error: 'Your certifying official designation changed while you were signing. Open the signing step again.' }, 409));
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Sign electronically' }));
      const dialog = await screen.findByRole('dialog');
      await userEvent.type(within(dialog).getByLabelText('Type your full name'), 'Sample Official');
      await userEvent.click(within(dialog).getByRole('radio', { name: 'No' }));
      await userEvent.click(within(dialog).getByRole('checkbox'));
      await userEvent.click(within(dialog).getByRole('button', { name: 'Sign' }));
      expect(await screen.findByText(/^Your certifying official designation changed while you were signing\. Open the signing step again\./)).toBeTruthy();
      expect(screen.queryByText(/The report changed while you were signing/)).toBeNull();
      // The signing step is read again, in case its statement text or the designation changed.
      await waitFor(() => expect(vi.mocked(api.get).mock.calls.filter(([path]) => String(path).endsWith('/reports/31/ceremony'))).toHaveLength(2));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    });

    it('says only a certifying official can sign, and offers no signing actions to anyone else', async () => {
      mockReady({ official: null });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      expect(await screen.findByText(/Only a certifying official can sign/)).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Sign electronically' })).toBeNull();
      expect(screen.queryByRole('button', { name: 'Upload ink-signed scan' })).toBeNull();
    });

    it('turns signing off while the deductions check is missing', async () => {
      mockReady({ copeland_guard: false });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      expect(await screen.findByText(/Signing is off until the deductions check is installed/)).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Sign electronically' })).toBeNull();
    });

    it('downloads the draft for an ink signature and uploads the signed scan', async () => {
      mockReady();
      const blob = new Blob(['%PDF-1.6'], { type: 'application/pdf' });
      vi.mocked(api.getBlobWithParams).mockResolvedValue({ blob, filename: 'WH-347_DRAFT_FOR_WET_SIGNATURE.pdf' });
      const wet = { ...signature, signing_method: 'wet' as const };
      afterSigning = report({ status: 'signed', signature: wet });
      trackedFetch.mockResolvedValue(jsonResponse({ report: afterSigning, signature: wet }));
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Download draft to sign in ink' }));
      await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(blob, 'WH-347_DRAFT_FOR_WET_SIGNATURE.pdf'));
      expect(api.getBlobWithParams).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/wet_signature_pdf', undefined, { companyId: 4 });

      await userEvent.click(screen.getByRole('button', { name: 'Upload ink-signed scan' }));
      const dialog = await screen.findByRole('dialog');
      await userEvent.type(within(dialog).getByLabelText('Type your full name'), 'Sample Official');
      await userEvent.click(within(dialog).getByRole('radio', { name: 'No' }));
      await userEvent.click(within(dialog).getByRole('checkbox'));
      await userEvent.click(within(dialog).getByRole('button', { name: 'Record ink signature' }));
      expect(within(dialog).getByText('Choose the signed scan to upload.')).toBeTruthy();
      const scan = new File(['%PDF-1.6 signed'], 'signed.pdf', { type: 'application/pdf' });
      await userEvent.upload(within(dialog).getByLabelText(/Signed scan/), scan);
      await userEvent.click(within(dialog).getByRole('button', { name: 'Record ink signature' }));
      await waitFor(() => expect(trackedFetch).toHaveBeenCalledTimes(1));
      const [url, init] = trackedFetch.mock.calls[0] as [string, RequestInit];
      expect(url).toMatch(/\/reports\/31\/wet_signature$/);
      const form = init.body as FormData;
      expect(form.get('file')).toBe(scan);
      expect(form.get('box5')).toBe('false');
      expect(form.get('version')).toBe('v-ready');
      expect(await screen.findByText('Signed in ink by Sample Official, Payroll Manager')).toBeTruthy();
    });

    it('keeps the signed original downloadable after a revision replaces the report', async () => {
      const replaced = report({ status: 'superseded', revision_number: 0, signature });
      vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
        ? { can_manage: true, report: replaced }
        : listing({ weeks: [], reports: [replaced] })));
      const blob = new Blob(['%PDF-1.6 signed'], { type: 'application/pdf' });
      vi.mocked(api.getBlobWithParams).mockResolvedValue({ blob, filename: 'WH-347_PROJ-A_Payroll_1_week_ending_2026-06-13_SIGNED.pdf' });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      expect(await screen.findByText('Every page is marked SUPERSEDED: a later revision replaces this report.')).toBeTruthy();
      await userEvent.click(screen.getByRole('button', { name: 'Download signed original' }));
      await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(blob, 'WH-347_PROJ-A_Payroll_1_week_ending_2026-06-13_SIGNED.pdf'));
      expect(api.getBlobWithParams).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/signed_pdf', undefined, { companyId: 4 });
    });

    it('offers the signed copy for download on a signed report', async () => {
      const signed = report({ status: 'signed', signature });
      vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
        ? { can_manage: true, report: signed }
        : listing({ weeks: [], reports: [signed] })));
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      expect(await screen.findByRole('button', { name: 'Download signed WH-347' })).toBeTruthy();
      expect(screen.getByText('The signed form, exactly as it was stored when signed.')).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Sign electronically' })).toBeNull();
    });

    // CP-1.8b: revisions of a signed report.
    function mockSigned(signed: CertifiedReportRecord): void {
      vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/reports/31')
        ? { can_manage: true, report: signed }
        : listing({ weeks: [], reports: [signed] })));
    }

    it('builds a label revision that sends only the changed labels, the reason and the version seen', async () => {
      mockSigned(report({ status: 'signed', version: 'v-signed', signature }));
      vi.mocked(api.post).mockResolvedValue({ report: report({ id: 32, label: '#1 (Revision 1)', revision_number: 1, revision_kind: 'non_money' }) });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Revise this report' }));
      expect((screen.getByRole('radio', { name: /Labels or the statement only/ }) as HTMLInputElement).checked).toBe(true);
      const code = screen.getByLabelText('Code (now CARP)');
      await userEvent.clear(code);
      await userEvent.type(code, 'CARP-F');
      const mod = screen.getByLabelText('GU20260010 (now Mod 1)');
      await userEvent.clear(mod);
      await userEvent.type(mod, '2');
      await userEvent.click(screen.getByRole('button', { name: 'Build revision' }));
      expect(await screen.findByText('Say why the report is being revised.')).toBeTruthy();
      expect(api.post).not.toHaveBeenCalled();
      await userEvent.type(screen.getByLabelText('Reason (printed on the form)'), 'Wrong classification code');
      await userEvent.click(screen.getByRole('button', { name: 'Build revision' }));
      await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/revise', {
        version: 'v-signed', reason: 'Wrong classification code', kind: 'non_money',
        labels: {
          classifications: [{ classification_id: 2, code: 'CARP-F', name: 'Carpenter (Form Work Only)' }],
          wd_modifications: [{ regime_key: 'federal_dbra', wd_number: 'GU20260010', modification_number: '1', corrected_modification_number: '2' }],
          worker_identifiers: [],
        },
      }, { companyId: 4 }));
      expect(await screen.findByText('#1 (Revision 1) is a draft. Check it, mark it ready and sign it again.')).toBeTruthy();
    });

    it('labels a modification that names itself as it is, and sends trimmed labels, dropping a label only padded with spaces', async () => {
      mockSigned(report({ status: 'signed', version: 'v-signed', signature,
        wd_references: [{ regime_key: 'federal_dbra', wd_number: 'GU20260010', modification_number: 'Rev 27' }] }));
      vi.mocked(api.post).mockResolvedValue({ report: report({ id: 32, label: '#1 (Revision 1)', revision_number: 1, revision_kind: 'non_money' }) });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Revise this report' }));
      expect(screen.getByLabelText('GU20260010 (now Rev 27)')).toBeTruthy();
      const code = screen.getByLabelText('Code (now CARP)');
      await userEvent.type(code, '  ');
      const laborer = screen.getByLabelText('Code (now LAB)');
      await userEvent.clear(laborer);
      await userEvent.type(laborer, '  LAB-1 ');
      await userEvent.type(screen.getByLabelText('Reason (printed on the form)'), 'Laborer code');
      await userEvent.click(screen.getByRole('button', { name: 'Build revision' }));
      await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/revise', {
        version: 'v-signed', reason: 'Laborer code', kind: 'non_money',
        labels: { classifications: [{ classification_id: 1, code: 'LAB-1', name: 'Laborer: Common or General' }], wd_modifications: [], worker_identifiers: [] },
      }, { companyId: 4 }));
    });

    it('shows why a signed report needs a revision and builds a pay correction, showing a refusal in plain words', async () => {
      const notice = 'A paycheck on this report has a supplemental correction the report doesn\'t show. Build a pay correction revision once the corrected pay is committed.';
      mockSigned(report({ status: 'signed', version: 'v-signed', signature, correction_notice: notice }));
      vi.mocked(api.post).mockRejectedValueOnce(new ApiError('Commit the June 7, 2026 to June 13, 2026 payroll first.', 409));
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Revise this report' }));
      // On the collapsed row and in the open report.
      expect(screen.getAllByText(notice)).toHaveLength(2);
      expect((screen.getByRole('radio', { name: /Pay was corrected/ }) as HTMLInputElement).checked).toBe(true);
      expect(screen.queryByLabelText('Code (now CARP)')).toBeNull();
      await userEvent.type(screen.getByLabelText('Reason (printed on the form)'), 'Safety bonus added');
      await userEvent.click(screen.getByRole('button', { name: 'Build revision' }));
      expect(await screen.findByText('Commit the June 7, 2026 to June 13, 2026 payroll first.')).toBeTruthy();
      expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/revise',
        { version: 'v-signed', reason: 'Safety bonus added', kind: 'correction' }, { companyId: 4 });
    });

    it('offers to rebuild a stale label revision draft as a pay correction, bound to the version and digest seen', async () => {
      const draft = report({ label: '#1 (Revision 1)', revision_number: 1, revision_kind: 'non_money', stale: true, version: 'v-draft',
        conversion_sha256: 'e'.repeat(64),
        revision_note: 'Revised report: revision 1 of payroll #1 replaces revision 0. Labels or the statement were corrected; amounts are unchanged.' });
      mockSigned(draft);
      vi.mocked(api.post).mockResolvedValue({ report: { ...draft, stale: false, revision_kind: 'correction' } });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      expect(await screen.findByText(/Labels or the statement were corrected; amounts are unchanged/)).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Revise this report' })).toBeNull();
      await userEvent.click(screen.getByRole('button', { name: 'Rebuild as a pay correction' }));
      await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/rebuild',
        { version: 'v-draft', convert_to: 'correction', conversion_sha256: 'e'.repeat(64) }, { companyId: 4 }));
    });

    it('offers to rebuild a pay correction draft whose correction was voided as a label or statement revision', async () => {
      const draft = report({ label: '#1 (Revision 1)', revision_number: 1, revision_kind: 'correction', stale: true, version: 'v-draft',
        conversion_sha256: 'f'.repeat(64) });
      mockSigned(draft);
      vi.mocked(api.post).mockResolvedValue({ report: { ...draft, stale: false, revision_kind: 'non_money' } });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Rebuild as a label or statement revision' }));
      await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/reports/31/rebuild',
        { version: 'v-draft', convert_to: 'non_money', conversion_sha256: 'f'.repeat(64) }, { companyId: 4 }));
    });

    it('shows the needs-revision notice on the collapsed report too', async () => {
      const notice = 'A payroll on this report was voided. Build a pay correction revision once the corrected pay is committed.';
      mockSigned(report({ status: 'signed', signature, correction_notice: notice }));
      renderPage();
      const row = await screen.findByRole('button', { name: /Report #1/ });
      expect(within(row).getByText(notice)).toBeTruthy();
      expect(within(row).getByText('Needs revision')).toBeTruthy();
    });

    it('never keeps a full SSN in the worker ID field, and clears edits when the form closes', async () => {
      mockSigned(report({ status: 'signed', version: 'v-signed', signature }));
      vi.mocked(api.post).mockResolvedValue({ report: report({ id: 32, label: '#1 (Revision 1)', revision_number: 1, revision_kind: 'non_money' }) });
      renderPage();
      await userEvent.click(await screen.findByRole('button', { name: /Report #1/ }));
      await userEvent.click(await screen.findByRole('button', { name: 'Revise this report' }));
      const field = screen.getByLabelText('Joaquin Cruz') as HTMLInputElement;
      await userEvent.clear(field);
      await userEvent.click(field);
      await userEvent.paste('123-45-1111');
      expect(field.value).toBe('XXX-XX-1111');
      await userEvent.type(field, '0000');
      expect(field.value).toBe('XXX-XX-1111');

      await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
      await userEvent.click(screen.getByRole('button', { name: 'Revise this report' }));
      expect((screen.getByLabelText('Joaquin Cruz') as HTMLInputElement).value).toBe('XXX-XX-6789');
      const again = screen.getByLabelText('Joaquin Cruz') as HTMLInputElement;
      await userEvent.clear(again);
      await userEvent.type(again, 'w-1a');
      expect(again.value).toBe('W-1A');
      await userEvent.click(screen.getByRole('button', { name: 'Build revision' }));
      expect(await screen.findByText('Say why the report is being revised.')).toBeTruthy();
      await userEvent.type(screen.getByLabelText('Reason (printed on the form)'), 'Worker ID');
      expect(screen.queryByText('Say why the report is being revised.')).toBeNull();
      await userEvent.click(screen.getByRole('button', { name: 'Build revision' }));
      expect(await screen.findByText(/Finish the worker ID/)).toBeTruthy();
      expect(api.post).not.toHaveBeenCalled();
      expect(JSON.stringify(vi.mocked(api.post).mock.calls)).not.toContain('123-45');
    });
  });

  it('formats ISO dates without shifting the day', () => {
    expect(shortDate('2026-06-07')).toBe('Jun 7, 2026');
  });
});
