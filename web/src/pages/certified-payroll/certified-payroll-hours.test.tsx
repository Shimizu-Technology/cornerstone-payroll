// @vitest-environment jsdom
import { cleanup, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import type { CertifiedHoursResponse, CertifiedTimeEntry, HoursImportPreview, HoursPayPeriod } from '@/services/certified-payroll';
import { CertifiedPayrollHours } from './CertifiedPayrollHours';
import { gridPayload, moveWithinDay, periodDates, type GridLine } from './hours-grid';

const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ isClient: false }),
}));

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title }: { title: string }) => <header><h1>{title}</h1></header>,
}));

vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), put: vi.fn(), patch: vi.fn(), delete: vi.fn() },
}));

const PROJECT = 31;
const LABORER = 41;
const CARPENTER = 42;

function payPeriod(overrides: Partial<HoursPayPeriod> = {}): HoursPayPeriod {
  return {
    id: 9, start_date: '2026-06-07', end_date: '2026-06-13', pay_date: '2026-06-19', status: 'draft', voided: false,
    correction_run: false, open: true, days: 7, locked_message: null, ...overrides,
  };
}

function entry(overrides: Partial<CertifiedTimeEntry>): CertifiedTimeEntry {
  return {
    id: 1, employee_id: 5, work_date: '2026-06-08', workweek_started_on: '2026-06-07', sequence_in_day: 1, start_time: null,
    started_at: null, project_id: PROJECT, project_code: 'PROJ-A', classification_id: LABORER, classification_name: 'Laborer: Common or General',
    employee_wage_rate_id: null, hours_worked: '8', source_type: 'manual_entry', ...overrides,
  };
}

// J2 as the server returns it: day order, the Wednesday split in sequence order.
const j2Entries: CertifiedTimeEntry[] = [
  entry({ id: 1, work_date: '2026-06-08' }),
  entry({ id: 2, work_date: '2026-06-09' }),
  entry({ id: 3, work_date: '2026-06-10', hours_worked: '4', start_time: '07:00' }),
  entry({ id: 4, work_date: '2026-06-10', sequence_in_day: 2, hours_worked: '4', start_time: '11:00', classification_id: CARPENTER, classification_name: 'Carpenter (Form Work Only)' }),
  entry({ id: 5, work_date: '2026-06-11', classification_id: CARPENTER }),
  entry({ id: 6, work_date: '2026-06-12', hours_worked: '4', classification_id: CARPENTER }),
  entry({ id: 7, work_date: '2026-06-12', sequence_in_day: 2, hours_worked: '6', project_id: null, project_code: null, classification_id: null, classification_name: null }),
  entry({ id: 8, work_date: '2026-06-13', hours_worked: '4', project_id: null, project_code: null, classification_id: null, classification_name: null }),
];

function screenData(overrides: Partial<CertifiedHoursResponse> = {}): CertifiedHoursResponse {
  return {
    can_manage: true,
    pay_periods: [payPeriod()],
    pay_period: payPeriod(),
    workweek: { starts_on_weekday: 0, timezone: 'Pacific/Guam' },
    employees: [{ id: 5, name: 'Joaquin Cruz', employment_type: 'hourly', wage_rates: [] }, { id: 6, name: 'Ana Reyes', employment_type: 'hourly', wage_rates: [] }],
    projects: [{ id: PROJECT, code: 'PROJ-A', name: 'Project A', status: 'active' }],
    classifications: [
      { id: CARPENTER, code: 'CARP', name: 'Carpenter (Form Work Only)', status: 'active' },
      { id: LABORER, code: 'LAB', name: 'Laborer: Common or General', status: 'active' },
    ],
    entries: [],
    warnings: [],
    schedule_alignment_warning: null,
    ...overrides,
  };
}

function renderHours() {
  const router = createMemoryRouter([
    { path: '/companies/:companyId/certified-payroll/hours', element: <CertifiedPayrollHours /> },
    { path: '/companies/:companyId/operating-profile', element: <p>Client modules page</p> },
  ], { initialEntries: ['/companies/7/certified-payroll/hours'] });
  render(<RouterProvider router={router} />);
  return router;
}

describe('certified hours screen', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(() => cleanup());

  it('shows the off state while the module is off', async () => {
    vi.mocked(api.get).mockRejectedValue(new ApiError('Certified payroll is turned off for this company.', 403, undefined, {
      code: 'module_off', error: 'Certified payroll is turned off for this company.',
    }));
    renderHours();
    expect(await screen.findByText('Certified payroll is turned off for this company.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Enter hours' })).toBeNull();
  });

  describe('the weekly grid', () => {
    it('totals each worker by day and loads their lines in day order for editing', async () => {
      vi.mocked(api.get).mockResolvedValue(screenData({ entries: j2Entries }));
      const user = userEvent.setup();
      renderHours();

      const table = await screen.findByRole('table', { name: 'Hours by worker and day' });
      const row = within(table).getByRole('row', { name: /Joaquin Cruz/ });
      expect(within(row).getAllByRole('cell').map((cell) => cell.textContent)).toEqual(['—', '8', '8', '8', '8', '10', '4', '46', 'Edit']);

      await user.click(screen.getByRole('button', { name: 'Edit hours for Joaquin Cruz' }));
      const wednesday = screen.getByRole('listitem', { name: 'Wed, Jun 10' });
      expect(within(wednesday).getByLabelText('Wed, Jun 10 line 1 classification')).toHaveProperty('value', String(LABORER));
      expect(within(wednesday).getByLabelText('Wed, Jun 10 line 2 classification')).toHaveProperty('value', String(CARPENTER));
      expect(within(wednesday).getByLabelText('Wed, Jun 10 line 1 start time')).toHaveProperty('value', '07:00');
      expect(screen.getByText('Total for the pay period: 46 hours')).toBeTruthy();

      // Saving unchanged sends back the same lines in the same order.
      vi.mocked(api.put).mockResolvedValue(screenData({ entries: j2Entries }));
      await user.click(screen.getByRole('button', { name: 'Save hours for Joaquin Cruz' }));
      await waitFor(() => expect(api.put).toHaveBeenCalledTimes(1));
      const [endpoint, body] = vi.mocked(api.put).mock.calls[0];
      expect(endpoint).toBe('/admin/certified_payroll/time_entries/replace');
      expect(body).toEqual({
        pay_period_id: 9, employee_id: 5,
        entries: j2Entries.map((saved) => ({
          work_date: saved.work_date, sequence_in_day: saved.sequence_in_day, start_time: saved.start_time,
          project_id: saved.project_id, classification_id: saved.classification_id, employee_wage_rate_id: null,
          hours_worked: saved.hours_worked,
        })),
      });
      expect(await screen.findByText('Saved hours for Joaquin Cruz.')).toBeTruthy();
    });

    // CALCULATION_DESIGN.md §1.5: a worker with more than one pay rate names the one each line is paid at.
    it('offers the worker\'s pay rates on each line, reloads the saved choice and sends it back', async () => {
      const wageRates = [
        { id: 31, label: 'Shop', rate: '15.0', active: true, is_primary: true },
        { id: 32, label: 'Field', rate: '22.0', active: true, is_primary: false },
      ];
      const saved = [entry({ id: 1, work_date: '2026-06-08', employee_wage_rate_id: 32 })];
      vi.mocked(api.get).mockResolvedValue(screenData({
        entries: saved,
        employees: [{ id: 5, name: 'Joaquin Cruz', employment_type: 'hourly', wage_rates: wageRates }],
      }));
      const user = userEvent.setup();
      renderHours();

      await user.click(await screen.findByRole('button', { name: 'Edit hours for Joaquin Cruz' }));
      const rate = screen.getByLabelText('Mon, Jun 8 line 1 pay rate');
      expect(rate).toHaveProperty('value', '32');
      await user.selectOptions(rate, '31');

      vi.mocked(api.put).mockResolvedValue(screenData({ entries: saved }));
      await user.click(screen.getByRole('button', { name: 'Save hours for Joaquin Cruz' }));
      await waitFor(() => expect(api.put).toHaveBeenCalledTimes(1));
      expect(vi.mocked(api.put).mock.calls[0][1]).toMatchObject({
        entries: [{ work_date: '2026-06-08', employee_wage_rate_id: 31, hours_worked: '8' }],
      });
    });

    it('shows the pay schedule alignment warning as a banner', async () => {
      vi.mocked(api.get).mockResolvedValue(screenData({
        schedule_alignment_warning: 'Covered work needs a weekly pay schedule aligned to the workweek. These pay periods split a workweek, so certified hours in the split weeks can\'t be approved: Jun 1–Jun 15.',
      }));
      renderHours();
      expect(await screen.findByText(/These pay periods split a workweek/)).toBeTruthy();
    });

    it('enters a split day line by line, numbers each day in grid order, and can reorder within the day', async () => {
      vi.mocked(api.get).mockResolvedValue(screenData());
      const user = userEvent.setup();
      renderHours();

      await user.click(await screen.findByRole('button', { name: 'Enter hours' }));
      await user.selectOptions(screen.getByRole('combobox', { name: 'Worker' }), '5');
      await user.click(screen.getByRole('button', { name: 'Add line on Wed, Jun 10' }));
      await user.click(screen.getByRole('button', { name: 'Add line on Wed, Jun 10' }));
      await user.click(screen.getByRole('button', { name: 'Add line on Mon, Jun 8' }));

      await user.selectOptions(screen.getByLabelText('Wed, Jun 10 line 1 project'), String(PROJECT));
      await user.selectOptions(screen.getByLabelText('Wed, Jun 10 line 1 classification'), String(CARPENTER));
      await user.type(screen.getByLabelText('Wed, Jun 10 line 1 hours'), '4');
      await user.selectOptions(screen.getByLabelText('Wed, Jun 10 line 2 project'), String(PROJECT));
      await user.selectOptions(screen.getByLabelText('Wed, Jun 10 line 2 classification'), String(LABORER));
      await user.type(screen.getByLabelText('Wed, Jun 10 line 2 hours'), '4');
      await user.type(screen.getByLabelText('Mon, Jun 8 line 1 hours'), '10');
      // The laborer work came first that day.
      await user.click(screen.getByRole('button', { name: 'Move Wed, Jun 10 line 2 earlier' }));
      expect(screen.getByText('Total for the pay period: 18 hours')).toBeTruthy();

      vi.mocked(api.put).mockResolvedValue(screenData());
      await user.click(screen.getByRole('button', { name: 'Save hours for Joaquin Cruz' }));
      await waitFor(() => expect(api.put).toHaveBeenCalledTimes(1));
      expect(vi.mocked(api.put).mock.calls[0][1]).toEqual({
        pay_period_id: 9, employee_id: 5, entries: [
          { work_date: '2026-06-08', sequence_in_day: 1, start_time: null, project_id: null, classification_id: null, employee_wage_rate_id: null, hours_worked: '10' },
          { work_date: '2026-06-10', sequence_in_day: 1, start_time: null, project_id: PROJECT, classification_id: LABORER, employee_wage_rate_id: null, hours_worked: '4' },
          { work_date: '2026-06-10', sequence_in_day: 2, start_time: null, project_id: PROJECT, classification_id: CARPENTER, employee_wage_rate_id: null, hours_worked: '4' },
        ],
      });
    });

    it('shows each refused line under the line it came from and keeps the edits', async () => {
      vi.mocked(api.get).mockResolvedValue(screenData({ entries: j2Entries }));
      vi.mocked(api.put).mockRejectedValue(new ApiError('Some lines need a fix. Nothing was saved.', 422, undefined, {
        error: 'Some lines need a fix. Nothing was saved.', errors: [], warnings: [],
        line_errors: [{ line: 4, message: 'starts at 11:00, not after sequence 1 (12:00). Number the lines in the order they were worked.' }],
      }));
      const user = userEvent.setup();
      renderHours();

      await user.click(await screen.findByRole('button', { name: 'Edit hours for Joaquin Cruz' }));
      const start = screen.getByLabelText('Wed, Jun 10 line 1 start time');
      await user.clear(start);
      await user.type(start, '12:00');
      await user.click(screen.getByRole('button', { name: 'Save hours for Joaquin Cruz' }));

      expect(await screen.findByText('Some lines need a fix. Nothing was saved.')).toBeTruthy();
      const line = screen.getByRole('group', { name: 'Wed, Jun 10 line 2' });
      expect(within(line).getByText(/^Starts at 11:00, not after sequence 1/)).toBeTruthy();
      expect(screen.getByLabelText('Wed, Jun 10 line 1 start time')).toHaveProperty('value', '12:00');
    });

    it('offers no editing on an approved pay period and says why', async () => {
      const locked = payPeriod({ status: 'approved', open: false, locked_message: 'This pay period is approved or committed, so its certified hours are locked. Unapprove it to change them.' });
      vi.mocked(api.get).mockResolvedValue(screenData({ pay_period: locked, pay_periods: [locked], entries: j2Entries }));
      renderHours();

      expect(await screen.findByText(/its certified hours are locked/)).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Enter hours' })).toBeNull();
      expect(screen.queryByRole('button', { name: 'Import CSV' })).toBeNull();
      expect(screen.queryByRole('button', { name: /Edit hours for/ })).toBeNull();
    });
  });

  describe('the CSV import', () => {
    const csv = 'employee,work_date,project,classification,hours\nJoaquin Cruz,2026-06-10,PROJ-A,LAB,4\nJoaquin Cruz,2026-06-10,PROJ-A,Welder,4';
    const rejected: HoursImportPreview = {
      can_import: false, counts: { lines: 2, employees: 1, existing_entries: 0 }, errors: [],
      line_errors: [
        { line: 3, message: 'doesn’t match any classification: “Welder”. Add it on the Classifications page first, or fix the spelling.' },
      ],
      warnings: [],
      rows: [
        { line: 2, employee_id: 5, employee_name: 'Joaquin Cruz', work_date: '2026-06-10', sequence_in_day: null, start_time: null,
          project_code: 'PROJ-A', classification_name: 'Laborer: Common or General', hours_worked: '4', errors: [], warnings: [] },
        { line: 3, employee_id: 5, employee_name: 'Joaquin Cruz', work_date: '2026-06-10', sequence_in_day: null, start_time: null,
          project_code: 'PROJ-A', classification_name: 'Welder', hours_worked: '4',
          errors: ['doesn’t match any classification: “Welder”. Add it on the Classifications page first, or fix the spelling.'], warnings: [] },
      ],
    };
    const ready: HoursImportPreview = {
      can_import: true, counts: { lines: 1, employees: 1, existing_entries: 8 }, errors: [], line_errors: [],
      warnings: [{ line: 2, message: 'Helper on project PROJ-A has no usable rate on 2026-06-10. Add it to the wage determination before approval.' }],
      rows: [
        { line: 2, employee_id: 5, employee_name: 'Joaquin Cruz', work_date: '2026-06-10', sequence_in_day: 1, start_time: null,
          project_code: 'PROJ-A', classification_name: 'Helper', hours_worked: '4', errors: [],
          warnings: ['Helper on project PROJ-A has no usable rate on 2026-06-10. Add it to the wage determination before approval.'] },
      ],
    };

    it('previews row by row, offers no import while a row needs a fix, then imports all at once', async () => {
      vi.mocked(api.get).mockResolvedValue(screenData({ entries: j2Entries }));
      const user = userEvent.setup();
      renderHours();

      await user.click(await screen.findByRole('button', { name: 'Import CSV' }));
      const box = screen.getByRole('textbox', { name: 'Hours to import' });
      await user.click(box);
      await user.paste(csv);
      vi.mocked(api.post).mockResolvedValueOnce({ import: rejected, committed: false });
      await user.click(screen.getByRole('button', { name: 'Check hours' }));

      const region = await screen.findByRole('region', { name: 'What the import will do' });
      expect(within(region).getByText('1 problem needs a fix. Nothing will be saved until every line is good.')).toBeTruthy();
      expect(within(region).getByText(/^Line 3 doesn’t match any classification/)).toBeTruthy();
      expect(within(region).getByText('Needs a fix')).toBeTruthy();
      expect(screen.queryByRole('button', { name: /^Import \d/ })).toBeNull();
      expect(vi.mocked(api.post).mock.calls[0]).toEqual(['/admin/certified_payroll/time_entries/import', { pay_period_id: 9, text: csv }, { companyId: 7 }]);

      // Editing the text drops the stale preview; a clean check offers the import.
      await user.clear(box);
      await user.paste('employee,work_date,project,classification,hours\nJoaquin Cruz,2026-06-10,PROJ-A,HELP,4');
      expect(screen.queryByRole('region', { name: 'What the import will do' })).toBeNull();
      vi.mocked(api.post).mockResolvedValueOnce({ import: ready, committed: false });
      await user.click(screen.getByRole('button', { name: 'Check hours' }));
      expect(await screen.findByText('1 lines for 1 worker. They replace 8 saved lines for those workers.')).toBeTruthy();
      expect(screen.getByText('Rate missing')).toBeTruthy();

      vi.mocked(api.post).mockResolvedValueOnce({ ...screenData({ entries: [entry({ id: 20, work_date: '2026-06-10', hours_worked: '4' })] }), import: ready, committed: true });
      await user.click(screen.getByRole('button', { name: 'Import 1 line' }));
      expect(await screen.findByText('Imported 1 line of hours for 1 worker.')).toBeTruthy();
      expect(vi.mocked(api.post).mock.calls[2][1]).toEqual({ pay_period_id: 9, text: 'employee,work_date,project,classification,hours\nJoaquin Cruz,2026-06-10,PROJ-A,HELP,4', commit: true });
      expect(screen.queryByRole('textbox', { name: 'Hours to import' })).toBeNull();
    });

    it('shows the rejected rows when the save finds a problem the check did not', async () => {
      vi.mocked(api.get).mockResolvedValue(screenData());
      const user = userEvent.setup();
      renderHours();

      await user.click(await screen.findByRole('button', { name: 'Import CSV' }));
      await user.click(screen.getByRole('textbox', { name: 'Hours to import' }));
      await user.paste(csv);
      vi.mocked(api.post).mockResolvedValueOnce({ import: { ...ready, warnings: [], rows: [{ ...ready.rows[0], warnings: [] }] }, committed: false });
      await user.click(screen.getByRole('button', { name: 'Check hours' }));
      vi.mocked(api.post).mockRejectedValueOnce(new ApiError('Some lines could not be imported. Nothing was changed.', 422, undefined, {
        error: 'Some lines could not be imported. Nothing was changed.', import: rejected,
      }));
      await user.click(await screen.findByRole('button', { name: 'Import 1 line' }));

      expect(await screen.findByText('Some lines could not be imported. Nothing was changed.')).toBeTruthy();
      expect(screen.getByText(/^Line 3 doesn’t match any classification/)).toBeTruthy();
      expect(screen.queryByRole('button', { name: /^Import \d/ })).toBeNull();
    });
  });
});

describe('hours grid helpers', () => {
  const line = (key: string, work_date: string, hours: string, sequence: number | null = null): GridLine => (
    { key, sequence, work_date, project_id: '', classification_id: '', wage_rate_id: '', hours, start_time: '' }
  );

  it('lists every date of the period, including across a month end', () => {
    expect(periodDates('2026-06-28', '2026-07-04')).toEqual(['2026-06-28', '2026-06-29', '2026-06-30', '2026-07-01', '2026-07-02', '2026-07-03', '2026-07-04']);
  });

  it('sends days in date order and numbers each day from 1 in grid order', () => {
    const lines = [line('a', '2026-06-10', '4'), line('b', '2026-06-08', '8'), line('c', '2026-06-10', '4')];
    const { entries, keys } = gridPayload(lines, periodDates('2026-06-07', '2026-06-13'));
    expect(entries.map((sent) => [sent.work_date, sent.sequence_in_day])).toEqual([['2026-06-08', 1], ['2026-06-10', 1], ['2026-06-10', 2]]);
    expect(keys).toEqual(['b', 'a', 'c']);
  });

  it('keeps saved sequences while the day keeps its order, and renumbers a day that was reordered or added to', () => {
    const dates = periodDates('2026-06-07', '2026-06-13');
    const imported = [line('a', '2026-06-10', '4', 10), line('b', '2026-06-10', '4', 20), line('c', '2026-06-08', '8', 1)];
    expect(gridPayload(imported, dates).entries.map((sent) => sent.sequence_in_day)).toEqual([1, 10, 20]);
    expect(gridPayload(moveWithinDay(imported, 'b', -1), dates).entries.map((sent) => sent.sequence_in_day)).toEqual([1, 1, 2]);
    expect(gridPayload([...imported, line('d', '2026-06-10', '1')], dates).entries.map((sent) => sent.sequence_in_day)).toEqual([1, 1, 2, 3]);
    expect(gridPayload(imported.filter((kept) => kept.key !== 'a'), dates).entries.map((sent) => sent.sequence_in_day)).toEqual([1, 20]);
  });

  it('covers a long pay period day by day', () => {
    expect(periodDates('2026-01-01', '2026-03-31')).toHaveLength(90);
  });

  it('moves a line only among the lines of its own day', () => {
    const lines = [line('a', '2026-06-10', '4'), line('b', '2026-06-08', '8'), line('c', '2026-06-10', '4')];
    expect(moveWithinDay(lines, 'c', -1).map((moved) => moved.key)).toEqual(['c', 'b', 'a']);
    expect(moveWithinDay(lines, 'b', -1)).toBe(lines);
    expect(moveWithinDay(lines, 'a', -1)).toBe(lines);
  });
});
