// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import {
  timekeepingHoursReportApi,
  type HoursReportWorkspace,
  type HoursRow,
  type HoursSums,
  type SavedExport,
} from '@/services/timekeeping-hours-report';
import TimekeepingHoursReport from './TimekeepingHoursReport';

const saveBlob = vi.hoisted(() => vi.fn());
vi.mock('@/lib/save-blob', () => ({ saveBlob }));

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  saveBlob.mockReset();
});

const hours = (minutes: number) => (minutes / 60).toFixed(2);
const amount = (minutes: number) => ({ minutes, hours: hours(minutes) });
function sums(pending: number, approved = 0): HoursSums {
  return {
    ...amount(pending + approved),
    by_status: { approved: amount(approved), pending: amount(pending), needs_correction: amount(0), denied: amount(0), submitted: amount(0) },
  };
}
const flagTotals = (counts: [number, number, number, number]) => ({
  uncategorized: { count: counts[0], ...amount(0) }, client_less: { count: counts[1], ...amount(0) },
  overlapping: { count: counts[2], ...amount(0) }, unresolved: { count: counts[3], ...amount(0) },
});
const ana = { key: 'employee:7', name: 'Ana Cruz', kind: 'employee' as const };

const bareRow: HoursRow = {
  key: 'shift:501:1', target_key: 'shift:501', person: ana, work_date: '2026-12-03', source: 'clock', status: 'pending', minutes: 180, hours: '3.00',
  client: null, category: null, task: null, period_type: null, period_start: null, description: null, adjustment: false, shift_id: '501',
  work_log_id: null, entry_source: 'phone', clocked_in_at: '2026-12-03T08:00:00+10:00', clocked_out_at: '2026-12-03T11:00:00+10:00',
  flags: ['uncategorized', 'client_less', 'unresolved'], reasons: ['pending_review'], overlap_reasons: [],
};
const cleanRow: HoursRow = {
  ...bareRow, key: 'shift:502:1', target_key: 'shift:502', shift_id: '502', work_date: '2026-12-02', minutes: 60, hours: '1.00', status: 'approved',
  client: { id: '2', name: 'Alpha Co', status: 'active', internal: false }, category: { id: '10', name: 'Bookkeeping', status: 'active' },
  flags: [], reasons: [],
};

const choices = {
  clients: [{ id: '1', name: 'Internal – Cornerstone', internal: true }, { id: '2', name: 'Alpha Co', internal: false }],
  categories: [{ id: '10', name: 'Bookkeeping', internal: false, has_active_tasks: false }],
  tasks: [],
};

function savedExport(overrides: Partial<SavedExport> = {}): SavedExport {
  return {
    id: '31', reference: 'HR-20261205-ABCDEF1234', kind: 'detail_csv', kind_label: 'Detailed CSV',
    period: { start_date: '2026-12-01', end_date: '2026-12-07', source: 'custom', key: '2026-12-01..2026-12-07' }, person_key: null, person_name: null,
    readiness: 'draft', content_sha256: 'a'.repeat(64), source_fingerprint: 'b'.repeat(64), file_name: 'staff-hours-detail.csv', byte_size: 900,
    created_by: 'Rita Reviewer', created_at: '2026-12-05T09:00:00+10:00', totals: sums(240),
    status: { stale: false, saved_totals: sums(240), current_totals: sums(240), delta: sums(0), changes: [], changes_truncated: false, new_time: {} },
    ...overrides,
  };
}

function workspace(overrides: Partial<HoursReportWorkspace> = {}, covered = false): HoursReportWorkspace {
  const period = { key: '2026-12-01..2026-12-07', start_date: '2026-12-01', end_date: '2026-12-07', label: 'Dec 1 – Dec 7, 2026', source: 'custom' as const,
    source_label: 'Custom dates', current: true };
  return {
    enabled: true, reviewer_scope: true, time_only_included: false, period,
    periods: [{ ...period, key: '2026-11-30..2026-12-13', start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', source: 'pay_run', source_label: 'Pay period' }],
    limits: { max_range_days: 62 }, rules: { required_from: null, task_required: false, version: 0 }, choices,
    report: {
      company: { name: 'Harbor Hours Demo', demo: true }, period,
      statuses: [
        { key: 'approved', label: 'Approved' }, { key: 'pending', label: 'Pending review' }, { key: 'needs_correction', label: 'Needs correction' },
        { key: 'denied', label: 'Denied' }, { key: 'submitted', label: 'Time for costing' },
      ],
      sources: [{ key: 'clock', label: 'Clock sessions' }, { key: 'day_log', label: 'Log my day' }, { key: 'time_only', label: 'Time for costing' }],
      flags: [
        { key: 'uncategorized', label: 'Uncategorized', note: 'No category.' }, { key: 'client_less', label: 'No client', note: 'No client.' },
        { key: 'overlapping', label: 'Overlapping', note: 'Overlaps.' }, { key: 'unresolved', label: 'Unresolved', note: 'Not settled.' },
      ],
      totals: { ...sums(180, 60), by_source: { clock: amount(240), day_log: amount(0), time_only: amount(0) }, by_flag: flagTotals([1, 1, 0, 1]),
        people_count: 1, row_count: 2, open_session_count: 0 },
      readiness: 'draft',
      people: [{ ...ana, ...sums(180, 60), by_flag: flagTotals([1, 1, 0, 1]), days: 2, clients: [], categories: [] }],
      daily: [
        { date: '2026-12-02', ...sums(0, 60), flagged_count: 0, people: [{ ...ana, ...sums(0, 60), flags: [] }] },
        { date: '2026-12-03', ...sums(180), flagged_count: 1, people: [{ ...ana, ...sums(180), flags: ['uncategorized', 'client_less', 'unresolved'] }] },
      ],
      clients: [{ name: 'Unassigned', unassigned: true, internal: false, ...sums(180) }, { name: 'Alpha Co', unassigned: false, internal: false, ...sums(0, 60) }],
      categories: [{ name: 'Uncategorized', unassigned: true, internal: false, ...sums(180) }],
      rows: [cleanRow, bareRow],
      open_sessions: [],
      targets: {
        'shift:501': { key: 'shift:501', kind: 'shift', shift_id: '501', work_log_id: null, work_date: '2026-12-03', person: ana, entry_source: 'phone',
          worked_minutes: 180, total_minutes: 180, version: 0, review_status: null, self_review_blocked: false, covered_by_export: covered,
          lines: [{ position: 1, minutes: 180, client: null, category: null, task: null, period_type: null, period_start: null, description: null, missing: [], implicit: true }] },
      },
      notes: [], fingerprint: 'f'.repeat(64), generated_at: '2026-12-05T09:00:00+10:00',
    },
    exports: [],
    ...overrides,
  };
}

function renderPage(entry = '/companies/7/timekeeping-hours-report?from=2026-12-01&to=2026-12-07') {
  return render(<MemoryRouter initialEntries={[entry]}><TimekeepingHoursReport /></MemoryRouter>);
}

describe('TimekeepingHoursReport', () => {
  it('loads the dates in the address and shows totals and the data-quality flags', async () => {
    const get = vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(workspace());
    renderPage();

    expect(await screen.findByRole('heading', { name: 'Staff hours' })).toBeTruthy();
    expect(get).toHaveBeenCalledWith({ from: '2026-12-01', to: '2026-12-07' });
    expect(screen.getByText('Total hours').parentElement?.textContent).toContain('4.00');
    expect(screen.getByText('Not ready').parentElement?.textContent).toContain('1 unresolved');
    const quality = screen.getByRole('region', { name: 'Data quality' });
    expect(within(quality).getByRole('button', { name: /Uncategorized\s*1/ })).toBeTruthy();
    expect(screen.getByRole('tab', { name: 'Review (1)' })).toBeTruthy();
  });

  it('opens Review filtered by a flag, and corrects exported time only with a reason and a confirmation', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(workspace({}, true));
    const correct = vi.spyOn(timekeepingHoursReportApi, 'correct').mockResolvedValue({
      work_log: { id: '950', version: 1, review_status: 'not_required', total_minutes: 180 }, covered_exports: ['HR-1'], export_acknowledged: true,
    });
    renderPage();
    await user.click(await screen.findByRole('button', { name: /Uncategorized\s*1/ }));
    expect(screen.getByRole('button', { name: 'Uncategorized (1)' }).getAttribute('aria-pressed')).toBe('true');

    const item = screen.getByTestId('review-shift:501');
    expect(within(item).getByText('In a saved export')).toBeTruthy();
    expect(within(item).getByText(/Waiting for shift review/)).toBeTruthy();
    expect(screen.queryByTestId('review-shift:502')).toBeNull();
    await user.click(within(item).getByRole('button', { name: 'Correct' }));
    const form = within(item).getByRole('form', { name: 'Correct Ana Cruz on 2026-12-03' });
    const line = within(form).getByTestId('correction-line');
    await user.selectOptions(within(line).getByLabelText('Client'), '2');
    await user.selectOptions(within(line).getByLabelText('Category'), '10');
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));
    expect(within(form).getByText('Enter a reason for the correction.')).toBeTruthy();

    await user.type(within(form).getByLabelText('Reason for the correction'), 'Client confirmed');
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));
    expect(within(form).getByText('Confirm that you are correcting time in a saved export.')).toBeTruthy();
    expect(correct).not.toHaveBeenCalled();

    await user.click(within(form).getByLabelText(/I understand this time is in a saved export/));
    await user.click(within(form).getByRole('button', { name: 'Save correction' }));
    await waitFor(() => expect(correct).toHaveBeenCalledTimes(1));
    expect(correct.mock.calls[0][0]).toMatchObject({
      target_kind: 'shift', target_id: '501', expected_version: 0, reason: 'Client confirmed', export_acknowledged: true,
      lines: [{ minutes: 180, client_id: '2', category_id: '10' }],
    });
    expect(await screen.findByText("Corrected Ana Cruz's time for Thu, Dec 3, 2026.")).toBeTruthy();
  });

  it('saves and downloads an export for the chosen dates, then shows a stale export with the changes that explain it', async () => {
    const user = userEvent.setup();
    const stale = savedExport({
      status: {
        stale: true, saved_totals: sums(240), current_totals: sums(180), delta: { ...sums(0), minutes: -60, hours: '-1.00' }, changes_truncated: false,
        new_time: { day_logs: 1 },
        changes: [{ kind: 'work_details_corrected', label: 'Work details corrected', actor: 'Rita Reviewer', at: '2026-12-05T09:31:00+10:00',
          reason: 'Client confirmed', person: 'Ana Cruz', work_date: '2026-12-03' }],
      },
    });
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValueOnce(workspace()).mockResolvedValue(workspace({ exports: [stale] }));
    const create = vi.spyOn(timekeepingHoursReportApi, 'createExport').mockResolvedValue({ export: savedExport() });
    const download = vi.spyOn(timekeepingHoursReportApi, 'downloadExport').mockResolvedValue({ blob: new Blob(['x']), filename: 'staff-hours-detail.csv' });
    renderPage();

    await user.click(await screen.findByRole('button', { name: 'Detailed CSV' }));
    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'staff-hours-detail.csv'));
    expect(create).toHaveBeenCalledWith({ from: '2026-12-01', to: '2026-12-07', kind: 'detail_csv' });
    expect(download).toHaveBeenCalledWith('31');
    expect(await screen.findByText('Saved Detailed CSV HR-20261205-ABCDEF1234.')).toBeTruthy();

    const row = await screen.findByTestId('export-HR-20261205-ABCDEF1234');
    expect(within(row).getByText('Stale')).toBeTruthy();
    expect(within(row).getByText(`SHA-256 ${'a'.repeat(64)}`)).toBeTruthy();
    expect(within(row).getByText(/Saved 4.00 h, now 3.00 h \(-1.00 h\)/)).toBeTruthy();
    const changes = within(row).getByRole('list', { name: 'Changes after HR-20261205-ABCDEF1234' });
    expect(changes.textContent).toContain('Work details corrected for Ana Cruz on Thu, Dec 3, 2026 by Rita Reviewer');
    expect(changes.textContent).toContain('Client confirmed');
    expect(within(row).getByText('Recorded or changed after this export: 1 Log my day.')).toBeTruthy();
  });

  it('downloads a person’s timesheet from People', async () => {
    const user = userEvent.setup();
    const payRun = { ...workspace().period, key: '2026-11-30..2026-12-13', start_date: '2026-11-30', end_date: '2026-12-13', source: 'pay_run' as const, source_label: 'Pay period' };
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(workspace({ period: payRun }));
    const create = vi.spyOn(timekeepingHoursReportApi, 'createExport')
      .mockResolvedValue({ export: savedExport({ kind: 'timesheet_pdf', kind_label: 'Timesheet PDF', person_key: 'employee:7', person_name: 'Ana Cruz' }) });
    vi.spyOn(timekeepingHoursReportApi, 'downloadExport').mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'timesheet.pdf' });
    renderPage('/companies/7/timekeeping-hours-report?period=2026-11-30..2026-12-13&view=people');

    await user.click(await screen.findByRole('button', { name: 'Download timesheet PDF for Ana Cruz' }));
    await waitFor(() => expect(create).toHaveBeenCalledWith({ period: '2026-11-30..2026-12-13', kind: 'timesheet_pdf', person_key: 'employee:7' }));
    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'timesheet.pdf'));
  });

  it('exports the period on screen, not the one the address has moved to', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(workspace());
    const create = vi.spyOn(timekeepingHoursReportApi, 'createExport').mockResolvedValue({ export: savedExport() });
    vi.spyOn(timekeepingHoursReportApi, 'downloadExport').mockResolvedValue({ blob: new Blob(['x']), filename: 'staff-hours-detail.csv' });
    renderPage('/companies/7/timekeeping-hours-report?period=2026-11-30..2026-12-13');

    await user.click(await screen.findByRole('button', { name: 'Detailed CSV' }));
    await waitFor(() => expect(create).toHaveBeenCalledWith({ from: '2026-12-01', to: '2026-12-07', kind: 'detail_csv' }));
  });

  it('keeps the export button label and says why it is busy while the file is prepared', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(workspace());
    let finish: (value: { export: SavedExport }) => void = () => undefined;
    vi.spyOn(timekeepingHoursReportApi, 'createExport').mockReturnValue(new Promise((resolve) => { finish = resolve; }));
    vi.spyOn(timekeepingHoursReportApi, 'downloadExport').mockResolvedValue({ blob: new Blob(['x']), filename: 'staff-hours-detail.csv' });
    renderPage();

    const button = await screen.findByRole('button', { name: 'Detailed CSV' });
    await user.click(button);
    expect(button.getAttribute('aria-busy')).toBe('true');
    expect(button.textContent).toBe('Detailed CSV');
    expect(screen.getByRole('button', { name: 'Payroll-hours PDF' }).textContent).toBe('Payroll-hours PDF');
    expect(screen.getByText('Preparing the export…')).toBeTruthy();
    finish({ export: savedExport() });
    await waitFor(() => expect(screen.queryByText('Preparing the export…')).toBeNull());
  });

  it('says so when the same time was already saved, and refreshes the opened list of all saved exports', async () => {
    const user = userEvent.setup();
    const earlier = savedExport({ id: '30', reference: 'HR-20261204-AAAAAAAAAA' });
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValueOnce(workspace()).mockImplementation(async () => workspace({ exports: [savedExport()] }));
    const history = vi.spyOn(timekeepingHoursReportApi, 'getHistory').mockResolvedValue({ exports: [earlier], truncated: false });
    vi.spyOn(timekeepingHoursReportApi, 'createExport').mockResolvedValue({ export: savedExport(), reused: true });
    vi.spyOn(timekeepingHoursReportApi, 'downloadExport').mockResolvedValue({ blob: new Blob(['x']), filename: 'staff-hours-detail.csv' });
    renderPage();

    await user.click(await screen.findByRole('button', { name: 'Show all saved exports' }));
    expect(await screen.findByRole('heading', { name: 'All saved exports' })).toBeTruthy();
    expect(history).toHaveBeenCalledTimes(1);
    history.mockResolvedValue({ exports: [savedExport(), earlier], truncated: false });
    await user.click(screen.getByRole('button', { name: 'Detailed CSV' }));
    expect(await screen.findByText(/Nothing changed since Detailed CSV HR-20261205-ABCDEF1234 was saved/)).toBeTruthy();
    await waitFor(() => expect(history).toHaveBeenCalledTimes(2));
    expect(await screen.findByText(/HR-20261205-ABCDEF1234$/)).toBeTruthy();
  });

  it('offers Retry when the first load fails', async () => {
    const user = userEvent.setup();
    const get = vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockRejectedValueOnce(new Error('Network down')).mockResolvedValue(workspace());
    renderPage();

    expect(await screen.findByText('Network down')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Retry' }));
    expect(await screen.findByRole('heading', { name: 'Staff hours' })).toBeTruthy();
    expect(get).toHaveBeenCalledTimes(2);
  });

  it('shows only the newest period when slower requests for earlier choices finish last', async () => {
    const user = userEvent.setup();
    const payRun = { ...workspace().period, key: '2026-11-30..2026-12-13', start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026',
      source: 'pay_run' as const, source_label: 'Pay period' };
    const resolvers: Array<(value: HoursReportWorkspace) => void> = [];
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace')
      .mockResolvedValueOnce(workspace())
      .mockImplementation(() => new Promise((resolve) => { resolvers.push(resolve); }));
    renderPage();

    await screen.findByRole('heading', { name: 'Staff hours' });
    await user.selectOptions(screen.getByLabelText('Pay period'), '2026-11-30..2026-12-13');
    await waitFor(() => expect(resolvers).toHaveLength(1));
    await user.click(screen.getByRole('button', { name: 'Use these dates' }));
    await waitFor(() => expect(resolvers).toHaveLength(2));

    resolvers[1](workspace());
    await waitFor(() => expect(screen.getByText(/Custom dates: Tue, Dec 1, 2026/)).toBeTruthy());
    resolvers[0](workspace({ period: payRun }));
    await new Promise((resolve) => setTimeout(resolve, 20));
    expect(screen.getByText(/Custom dates: Tue, Dec 1, 2026/)).toBeTruthy();
    expect(screen.queryByText(/Pay period: Mon, Nov 30, 2026/)).toBeNull();
  });

  it('treats an unknown flag in the address as the unfiltered list', async () => {
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(workspace());
    renderPage('/companies/7/timekeeping-hours-report?from=2026-12-01&to=2026-12-07&view=review&flag=bogus');

    expect((await screen.findByRole('button', { name: /^All flags/ })).getAttribute('aria-pressed')).toBe('true');
    expect(screen.getByTestId('review-shift:501')).toBeTruthy();
  });

  it('lists short lunches as a note in Review without counting them as flags', async () => {
    const ws = workspace();
    ws.report.targets['shift:501'].short_lunches = [{ break_id: '91', shift_id: '501', work_date: '2026-12-03', label: 'Lunch',
      started_at: '2026-12-03T02:00:00Z', ended_at: '2026-12-03T02:12:00Z', duration_seconds: 720 }];
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(ws);
    renderPage('/companies/7/timekeeping-hours-report?from=2026-12-01&to=2026-12-07&view=review');

    const section = await screen.findByRole('region', { name: 'Short lunches' });
    const note = within(section).getByTestId('short-lunch-note');
    expect(note.textContent).toContain("Short lunch: 12 minutes. It's unpaid. If they kept working or it was just a quick break, mark it paid.");
    expect(note.textContent).toContain('Thu, Dec 3, 2026');
    expect(within(note).getByRole('link', { name: /^Open shift review for .+, Thu, Dec 3, 2026$/ })).toBeTruthy();
    expect(screen.getByRole('tab', { name: 'Review (1)' })).toBeTruthy();
  });

  it("doesn't tell people to mark their own short lunch paid", async () => {
    const ws = workspace();
    ws.report.targets['shift:501'].self_review_blocked = true;
    ws.report.targets['shift:501'].short_lunches = [{ break_id: '91', shift_id: '501', work_date: '2026-12-03', label: 'Lunch',
      started_at: '2026-12-03T02:00:00Z', ended_at: '2026-12-03T02:12:00Z', duration_seconds: 720 }];
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(ws);
    renderPage('/companies/7/timekeeping-hours-report?from=2026-12-01&to=2026-12-07&view=review');

    const note = within(await screen.findByRole('region', { name: 'Short lunches' })).getByTestId('short-lunch-note');
    expect(note.textContent).toContain("It's unpaid.");
    expect(note.textContent).not.toContain('mark it paid');
  });

  it('shows the whole session beside what is flagged on it', async () => {
    const ws = workspace();
    const twoLines = [{ ...bareRow, key: 'shift:501:1', minutes: 120, hours: '2.00' }, { ...bareRow, key: 'shift:501:2', minutes: 60, hours: '1.00', flags: [], reasons: [] }];
    ws.report.rows = twoLines;
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(ws);
    renderPage('/companies/7/timekeeping-hours-report?from=2026-12-01&to=2026-12-07&view=review');

    const item = await screen.findByTestId('review-shift:501');
    expect(within(item).getByText(/Clock session · 3 h · 2 h flagged/)).toBeTruthy();
  });

  it('explains an export whose time differs without a listed cause, and what was recovered or opened after it', async () => {
    const unexplained = savedExport({
      status: { stale: true, saved_totals: sums(240), current_totals: sums(240), delta: sums(0), changes: [], changes_truncated: false, new_time: {},
        other_changes_detected: true, evidence_changes: 0 },
    });
    const recovered = savedExport({
      id: '32', reference: 'HR-20261205-RECOVERED0',
      status: { stale: true, saved_totals: sums(240), current_totals: sums(300), delta: { ...sums(0), minutes: 60, hours: '1.00' }, changes: [], changes_truncated: false,
        new_time: { recovered_sessions: 1, open_sessions: 2, worker_splits: 1 }, evidence_changes: 3, other_changes_detected: true },
    });
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(workspace({ exports: [unexplained, recovered] }));
    renderPage();

    const first = await screen.findByTestId('export-HR-20261205-ABCDEF1234');
    expect(within(first).getByText(/the change isn.t one of the listed kinds/)).toBeTruthy();
    const second = screen.getByTestId('export-HR-20261205-RECOVERED0');
    expect(within(second).getByText('Recorded or changed after this export: 1 session recovered, 2 sessions opened, 1 session split by its worker.')).toBeTruthy();
    expect(within(second).getByText(/Breaks, punches or other evidence on this period.s sessions changed 3 times/)).toBeTruthy();
    expect(within(second).queryByText(/isn.t one of the listed kinds/)).toBeNull();
  });

  it('says Phone clock is off instead of showing hours', async () => {
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockRejectedValue(new ApiError('Not found', 404, undefined, { code: 'module_switched_off' }));
    renderPage();
    expect(await screen.findByText(/Phone clock is switched off for this company/)).toBeTruthy();
  });
});
