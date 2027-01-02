// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import TimekeepingWorkforceExports from '@/pages/TimekeepingWorkforceExports';
import type { TimekeepingWorkforceExportsApi, WorkforceHoursPreview, WorkforceHoursTotals } from '@/services/timekeeping-workforce-exports';

vi.mock('@/lib/useGuamToday', () => ({ useGuamToday: () => '2026-12-19' }));
const saveBlob = vi.hoisted(() => vi.fn());
vi.mock('@/lib/save-blob', () => ({ saveBlob }));
const company = vi.hoisted(() => ({ id: 14 }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: company.id }) }));

function totals(worked: string, overtime = '0.00'): WorkforceHoursTotals {
  return {
    shift_count: 6, denied_shift_count: 1, worked_seconds: 0, regular_seconds: 0, overtime_seconds: 0, paid_break_seconds: 0,
    unpaid_break_seconds: 0, approved_seconds: 0, pending_seconds: 0, needs_correction_seconds: 0, denied_seconds: 0,
    worked_hours: worked, regular_hours: worked, overtime_hours: overtime, paid_break_hours: '0.17', unpaid_break_hours: '2.50',
    approved_hours: worked, pending_hours: '4.33', needs_correction_hours: '4.25', denied_hours: '3.00',
  };
}

function preview(overrides: Partial<WorkforceHoursPreview> = {}): WorkforceHoursPreview {
  return {
    company: { id: 14, name: 'Harbor Finch Kitchen', demo: true },
    scope: {
      from_date: '2026-12-06', to_date: '2026-12-19', review_groups: [{ id: 3, name: 'North Group' }], unassigned_included: false,
      employee_id: null, timezone: 'Pacific/Guam',
    },
    audience: 'staff',
    formats: [],
    review_group_options: [{ id: 3, name: 'North Group' }, { id: 4, name: 'South Group' }],
    pay_periods: [{ id: 77, start_date: '2026-12-06', end_date: '2026-12-19' }],
    rows: [],
    open_shifts: [{
      shift_id: 9, clock_subject_id: 21, employee_id: 1, worker_name: 'Ana Cruz', review_group: { id: 3, name: 'North Group' },
      work_date: '2026-12-19', clocked_in_at: '2026-12-19T17:00:00+10:00',
    }],
    workers: [{ clock_subject_id: 21, employee_id: 1, name: 'Ana Cruz', review_groups: ['North Group'], totals: totals('62.17', '6.50'), open_shift_count: 1, shift_ids: [] }],
    totals: totals('62.17', '6.50'),
    notes: ['Hours are rounded to two decimals per shift and per total.'],
    reference: 'abc123def456',
    generated_at: '2026-12-19T18:00:00+10:00',
    ...overrides,
  };
}

function fakeApi(): TimekeepingWorkforceExportsApi {
  return { preview: vi.fn(), download: vi.fn() };
}

describe('TimekeepingWorkforceExports', () => {
  beforeEach(() => { vi.resetAllMocks(); company.id = 14; });
  afterEach(cleanup);

  it('marks individual missing clock-outs and the estimate included in the worked total', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview({
      rows: [{
        shift_id: 10, clock_subject_id: 21, employee_id: 1, worker_name: 'Ana Cruz',
        review_group: { id: 3, name: 'North Group' }, work_category: null, site: null,
        work_date: '2026-12-19', clocked_in_at: '2026-12-19T06:00:00+10:00', clocked_out_at: '2026-12-19T18:00:00+10:00',
        corrected: false, clock_out_missing: true, review_status: 'pending', counted: true,
        worked_seconds: 43_200, regular_seconds: 43_200, overtime_seconds: 0,
        paid_break_seconds: 0, unpaid_break_seconds: 0, exceptions: [], notes: [],
      }],
    }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);

    expect(await screen.findByText(/Clock-out missing · 12.00 h estimated/)).toBeTruthy();
    expect(screen.getByText('Includes 12.00 h of unconfirmed time')).toBeTruthy();
    expect(screen.getByText('Worked hours').parentElement?.textContent).toContain('62.17');
  });

  it('shows a denied shift is missing a clock-out without asking for approval or showing estimated hours', async () => {
    const api = fakeApi();
    const deniedTotals = { ...totals('0.00'), shift_count: 0, denied_seconds: 43_200, denied_hours: '12.00' };
    const worker = { ...preview().workers[0], totals: deniedTotals };
    vi.mocked(api.preview).mockResolvedValue(preview({
      totals: deniedTotals,
      workers: [worker],
      rows: [{
        shift_id: 10, clock_subject_id: 21, employee_id: 1, worker_name: 'Ana Cruz',
        review_group: { id: 3, name: 'North Group' }, work_category: null, site: null,
        work_date: '2026-12-19', clocked_in_at: '2026-12-19T06:00:00+10:00', clocked_out_at: '2026-12-19T18:00:00+10:00',
        corrected: false, clock_out_missing: true, review_status: 'denied', counted: false,
        worked_seconds: 43_200, regular_seconds: 0, overtime_seconds: 0,
        paid_break_seconds: 0, unpaid_break_seconds: 0, exceptions: [], notes: [],
      }],
    }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);

    const workerRow = await screen.findByRole('row', { name: /Ana Cruz/ });
    expect(within(workerRow).getByText(/Clock-out missing · Denied, not counted/)).toBeTruthy();
    expect(within(workerRow).getByText('Worked').parentElement?.textContent).toContain('0.00');
    expect(screen.queryByText(/before approving|12.00 h estimated|unconfirmed time/)).toBeNull();
    expect(screen.getByText('Worked hours').parentElement?.textContent).toContain('0.00');
  });

  it('opens a supervisor on this pay period and says what the total covers', async () => {
    const api = fakeApi();
    const quick = { current: { start_date: '2026-12-13', end_date: '2026-12-26' }, last: { start_date: '2026-11-29', end_date: '2026-12-12' } };
    vi.mocked(api.preview).mockImplementation(async (scope) => preview({
      quick_pay_periods: quick, scope: { ...preview().scope, from_date: scope.from_date, to_date: scope.to_date },
    }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);

    const coverage = await screen.findByTestId('hours-coverage');
    expect(vi.mocked(api.preview).mock.calls.at(-1)?.[0]).toMatchObject({ from_date: '2026-12-13', to_date: '2026-12-19' });
    expect(screen.getByRole('button', { name: /This pay period/ }).getAttribute('aria-pressed')).toBe('true');
    expect(coverage.textContent).toContain('(hours so far, through today)');
    expect(coverage.textContent).toContain('Not counted yet: Ana Cruz hasn’t clocked out.');

    fireEvent.click(screen.getByRole('button', { name: /Last 14 days/ }));
    await waitFor(() => expect(vi.mocked(api.preview).mock.calls.at(-1)?.[0]).toMatchObject({ from_date: '2026-12-06', to_date: '2026-12-19' }));
    expect(api.preview).toHaveBeenCalledTimes(3);
  });

  it('stays on the last 14 days when the pay period hasn’t started on this device yet, and names everyone still in', async () => {
    const api = fakeApi();
    const [open] = preview().open_shifts;
    vi.mocked(api.preview).mockResolvedValue(preview({
      quick_pay_periods: { current: { start_date: '2026-12-20', end_date: '2027-01-02' } },
      open_shifts: [open, { ...open, shift_id: 91, employee_id: 2, worker_name: 'Ben Diaz' }],
    }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);

    expect((await screen.findByTestId('hours-coverage')).textContent).toContain('Not counted yet: Ana Cruz and Ben Diaz haven’t clocked out.');
    expect(screen.queryByText('Loading hours…')).toBeNull();
    expect(screen.queryByText('The end date must be on or after the start date.')).toBeNull();
    expect(api.preview).toHaveBeenCalledTimes(1);
  });

  it('keeps dates a supervisor picked before the first hours arrived', async () => {
    const api = fakeApi();
    let answer: (value: WorkforceHoursPreview) => void = () => {};
    vi.mocked(api.preview).mockImplementationOnce(() => new Promise((resolve) => { answer = resolve; }));
    vi.mocked(api.preview).mockResolvedValue(preview({ quick_pay_periods: { current: { start_date: '2026-12-13', end_date: '2026-12-26' } } }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);

    fireEvent.click(screen.getByRole('button', { name: 'Last week' }));
    answer(preview());
    await screen.findByTestId('hours-coverage');
    expect(api.preview).toHaveBeenCalledTimes(2);
    expect(vi.mocked(api.preview).mock.calls.at(-1)?.[0]).toMatchObject({ from_date: '2026-12-06', to_date: '2026-12-12' });
  });

  it('loads the last 14 days, shows totals by worker and downloads each file for the same scope', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview());
    vi.mocked(api.download).mockResolvedValue({ blob: new Blob(['x']), filename: 'workforce-hours-summary.csv' });
    render(<TimekeepingWorkforceExports exportsApi={api} />);

    expect(await screen.findByRole('heading', { name: 'Hours exports' })).toBeTruthy();
    await waitFor(() => expect(api.preview).toHaveBeenCalledWith(expect.objectContaining({ from_date: '2026-12-06', to_date: '2026-12-19' })));
    const table = await screen.findByRole('table');
    expect(within(table).getByText('Ana Cruz')).toBeTruthy();
    expect(within(table).getAllByText('6.50').length).toBeGreaterThan(0);
    expect(screen.getByTestId('hours-coverage').textContent).toContain('Not counted yet: Ana Cruz hasn’t clocked out.');
    expect(screen.getByText('abc123def456')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Summary by worker/ }));
    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'workforce-hours-summary.csv'));
    expect(api.download).toHaveBeenCalledWith('summary_csv', expect.objectContaining({ from_date: '2026-12-06', to_date: '2026-12-19' }));
    expect(await screen.findByText('Summary by worker downloaded.')).toBeTruthy();
  });

  it('narrows to a review group, a worker and a pay period', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview());
    render(<TimekeepingWorkforceExports exportsApi={api} />);
    await screen.findByRole('table');

    fireEvent.change(screen.getByLabelText('Team'), { target: { value: '4' } });
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ review_group_id: 4 })));
    fireEvent.change(screen.getByLabelText('Worker'), { target: { value: '1' } });
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ employee_id: 1 })));
    fireEvent.change(screen.getByLabelText('Pay period'), { target: { value: '77' } });
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ pay_period_id: 77 })));
    expect((screen.getByLabelText('From') as HTMLInputElement).disabled).toBe(true);
  });

  it('checks the dates before asking and offers no pay periods to a supervisor', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview({ audience: 'supervisor', pay_periods: [] }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);
    expect(await screen.findByRole('heading', { name: 'Team hours' })).toBeTruthy();
    await screen.findByRole('table');
    expect(screen.queryByLabelText('Pay period')).toBeNull();

    const calls = vi.mocked(api.preview).mock.calls.length;
    fireEvent.change(screen.getByLabelText('From'), { target: { value: '2026-12-25' } });
    expect(await screen.findByText('The end date must be on or after the start date.')).toBeTruthy();
    expect(vi.mocked(api.preview).mock.calls.length).toBe(calls);
  });

  it('lights up only the range picked when this pay period and this week are the same dates', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview({
      audience: 'supervisor', pay_periods: [], quick_pay_periods: { current: { start_date: '2026-12-13', end_date: '2026-12-26' } },
    }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);
    const thisPeriod = await screen.findByRole('button', { name: /This pay period/ });
    const thisWeek = screen.getByRole('button', { name: 'This week' });
    const pressed = () => [thisPeriod, thisWeek].map((button) => button.getAttribute('aria-pressed'));

    fireEvent.click(thisPeriod);
    await waitFor(() => expect(pressed()).toEqual(['true', 'false']));
    fireEvent.click(thisWeek);
    await waitFor(() => expect(pressed()).toEqual(['false', 'true']));
  });

  it('offers this and last pay period with their dates to a supervisor, and puts the rounding note beside the total', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview({
      audience: 'supervisor',
      pay_periods: [],
      quick_pay_periods: { current: { start_date: '2026-12-16', end_date: '2026-12-31' }, last: { start_date: '2026-12-01', end_date: '2026-12-15' } },
    }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);
    await screen.findByRole('table');

    const thisPeriod = await screen.findByRole('button', { name: /This pay period/ });
    expect(thisPeriod.textContent).toContain('Dec 16 – 31, 2026');
    const lastPeriod = screen.getByRole('button', { name: /Last pay period/ });
    expect(lastPeriod.textContent).toContain('Dec 1 – 15, 2026');
    fireEvent.click(lastPeriod);
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ from_date: '2026-12-01', to_date: '2026-12-15' })));
    expect(lastPeriod.getAttribute('aria-pressed')).toBe('true');
    fireEvent.click(thisPeriod);
    // Hours exist only up to today, so this pay period runs to today.
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ from_date: '2026-12-16', to_date: '2026-12-19' })));

    expect(screen.getByTestId('team-hours-rounding-note').textContent).toBe('Hours are rounded to two decimals per shift and per total.');
    expect(screen.getAllByText('Hours are rounded to two decimals per shift and per total.')).toHaveLength(1);
  });

  it('explains a switched-off phone clock and a missing review group', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockRejectedValueOnce(new ApiError('off', 404, undefined, { code: 'module_switched_off' }));
    render(<TimekeepingWorkforceExports audience="supervisor" exportsApi={api} />);
    expect(await screen.findByText('Team time is not switched on for this company yet.')).toBeTruthy();
    cleanup();

    vi.mocked(api.preview).mockRejectedValueOnce(new ApiError('no', 403, undefined, {
      code: 'reviewer_scope_required', error: 'You are not assigned to any timekeeping review group for this company.',
    }));
    render(<TimekeepingWorkforceExports exportsApi={api} />);
    expect(await screen.findByText('You are not assigned to any timekeeping review group for this company.')).toBeTruthy();
  });
  it('shows an open-only worker with their open shift count', async () => {
    const api = fakeApi();
    const open = totals('0.00');
    open.shift_count = 0;
    open.denied_shift_count = 0;
    vi.mocked(api.preview).mockResolvedValue(preview({
      workers: [{ clock_subject_id: 30, employee_id: null, name: 'Open Only', review_groups: ['North Group'], totals: open, open_shift_count: 2, shift_ids: [] }],
    }));
    render(<TimekeepingWorkforceExports exportsApi={api} />);
    const table = await screen.findByRole('table');
    expect(within(table).getByText('Open Only')).toBeTruthy();
    expect(within(table).getByText('2 open shifts, not counted')).toBeTruthy();
  });

  it('holds the downloads while the scope reloads and when the dates are invalid', async () => {
    const api = fakeApi();
    let resolveReload: (value: WorkforceHoursPreview) => void = () => undefined;
    vi.mocked(api.preview)
      .mockResolvedValueOnce(preview())
      .mockImplementationOnce(() => new Promise<WorkforceHoursPreview>((resolve) => { resolveReload = resolve; }));
    render(<TimekeepingWorkforceExports exportsApi={api} />);
    await screen.findByRole('table');
    const summary = (): HTMLButtonElement => screen.getByRole('button', { name: /Summary by worker/ });
    expect(summary().disabled).toBe(false);

    fireEvent.change(screen.getByLabelText('Team'), { target: { value: '4' } });
    await waitFor(() => expect(summary().disabled).toBe(true));
    expect(screen.getByText('Updating hours…')).toBeTruthy();
    resolveReload(preview());
    await waitFor(() => expect(summary().disabled).toBe(false));

    fireEvent.change(screen.getByLabelText('From'), { target: { value: '2026-12-25' } });
    await waitFor(() => expect(summary().disabled).toBe(true));
    expect(screen.getByText('The end date must be on or after the start date.')).toBeTruthy();
  });

  it('ignores a reload that finishes after the dates became invalid', async () => {
    const api = fakeApi();
    let resolveReload: (value: WorkforceHoursPreview) => void = () => undefined;
    vi.mocked(api.preview)
      .mockResolvedValueOnce(preview())
      .mockImplementationOnce(() => new Promise<WorkforceHoursPreview>((resolve) => { resolveReload = resolve; }));
    render(<TimekeepingWorkforceExports exportsApi={api} />);
    await screen.findByRole('table');

    fireEvent.change(screen.getByLabelText('Team'), { target: { value: '4' } });
    await waitFor(() => expect(api.preview).toHaveBeenCalledTimes(2));
    fireEvent.change(screen.getByLabelText('From'), { target: { value: '2026-12-25' } });
    resolveReload(preview({ reference: 'late00000000' }));
    await waitFor(() => expect((screen.getByRole('button', { name: /Summary by worker/ }) as HTMLButtonElement).disabled).toBe(true));
    expect(screen.queryByText('late00000000')).toBeNull();
    expect(screen.getByText('abc123def456')).toBeTruthy();
  });

  it('clears the worker when the review group changes', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview());
    render(<TimekeepingWorkforceExports exportsApi={api} />);
    await screen.findByRole('table');

    fireEvent.change(screen.getByLabelText('Worker'), { target: { value: '1' } });
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ employee_id: 1 })));
    fireEvent.change(screen.getByLabelText('Team'), { target: { value: '4' } });
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ review_group_id: 4, employee_id: undefined })));
    expect((screen.getByLabelText('Worker') as HTMLSelectElement).value).toBe('');
    await waitFor(() => expect(within(screen.getByLabelText('Worker')).getByText('Ana Cruz')).toBeTruthy());
  });

  it('starts over when the company changes', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview());
    const { rerender } = render(<TimekeepingWorkforceExports exportsApi={api} />);
    await screen.findByRole('table');
    fireEvent.change(screen.getByLabelText('Team'), { target: { value: '4' } });
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ review_group_id: 4 })));

    company.id = 15;
    rerender(<TimekeepingWorkforceExports exportsApi={api} />);
    await waitFor(() => expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ review_group_id: undefined })));
    await screen.findByRole('table');
    expect((screen.getByLabelText('Team') as HTMLSelectElement).value).toBe('');
  });

  it('renders embedded inside Review shifts without a duplicate h1 while keeping totals, Approved vs Paid clarity, and downloads', async () => {
    const api = fakeApi();
    vi.mocked(api.preview).mockResolvedValue(preview());
    render(<TimekeepingWorkforceExports embedded exportsApi={api} />);

    expect(await screen.findByRole('heading', { level: 2, name: /Period hours & payroll readiness/ })).toBeTruthy();
    expect(screen.queryByRole('heading', { level: 1 })).toBeNull();
    expect(screen.getByText(/Approved hours are ready for payroll. Paid hours are set when payroll is final/)).toBeTruthy();
    const table = await screen.findByRole('table');
    expect(within(table).getByText('Ana Cruz')).toBeTruthy();
    expect(screen.getByRole('button', { name: /Hours summary/ })).toBeTruthy();
    expect(screen.getByRole('button', { name: /Detailed shifts/ })).toBeTruthy();
  });
});
