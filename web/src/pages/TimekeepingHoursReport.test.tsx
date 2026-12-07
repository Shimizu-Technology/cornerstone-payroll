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
    expect(within(row).getByText('1 entry was recorded after this export.')).toBeTruthy();
  });

  it('downloads a person’s timesheet from People', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockResolvedValue(workspace());
    const create = vi.spyOn(timekeepingHoursReportApi, 'createExport')
      .mockResolvedValue({ export: savedExport({ kind: 'timesheet_pdf', kind_label: 'Timesheet PDF', person_key: 'employee:7', person_name: 'Ana Cruz' }) });
    vi.spyOn(timekeepingHoursReportApi, 'downloadExport').mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'timesheet.pdf' });
    renderPage('/companies/7/timekeeping-hours-report?period=2026-11-30..2026-12-13&view=people');

    await user.click(await screen.findByRole('button', { name: 'Download timesheet PDF for Ana Cruz' }));
    await waitFor(() => expect(create).toHaveBeenCalledWith({ period: '2026-11-30..2026-12-13', kind: 'timesheet_pdf', person_key: 'employee:7' }));
    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'timesheet.pdf'));
  });

  it('says Phone clock is off instead of showing hours', async () => {
    vi.spyOn(timekeepingHoursReportApi, 'getWorkspace').mockRejectedValue(new ApiError('Not found', 404, undefined, { code: 'module_switched_off' }));
    renderPage();
    expect(await screen.findByText(/Phone clock is switched off for this company/)).toBeTruthy();
  });
});
