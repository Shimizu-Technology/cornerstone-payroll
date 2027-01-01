// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { WorkProfileReviewList, WorkProfileReviewRow } from '@/services/work-profile-reviews';

const company = vi.hoisted(() => ({ active: { id: 7, name: 'Harbor Synthetic Co' } as Record<string, unknown> }));
const api = vi.hoisted(() => ({ list: vi.fn(), confirm: vi.fn() }));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: 7, activeCompany: company.active }),
}));
vi.mock('@/services/work-profile-reviews', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/work-profile-reviews')>()),
  workProfileReviewsApi: api,
}));

const { WorkProfilesPage } = await import('./WorkProfilesPage');
const { ApiError } = await import('@/services/api');

const SCHEDULE = { sunday: 0, monday: 8, tuesday: 8, wednesday: 8, thursday: 8, friday: 8, saturday: 0 };

function row(overrides: Partial<WorkProfileReviewRow>): WorkProfileReviewRow {
  return {
    employee_id: 1, name: 'Avery Synthetic', job_title: 'Cook', department_name: null, employment_type: 'hourly',
    salary_type: null, pay_rate: '18.5', multiple_hourly_rates: false, pay_frequency: 'biweekly', hire_date: '2026-03-02', status: 'suggested',
    status_reason: 'No work profile yet.', fixable: true, mode: 'replace', profile_id: null, current_profile: null, earliest_effective_on: '2026-03-02',
    suggested_effective_on: '2026-12-13',
    suggestion: {
      effective_on: '2026-12-13', pay_basis: 'hourly', overtime_status: 'nonexempt', daily_schedule: {},
      timekeeping_mode: 'manual', source: 'operator_confirmed',
    },
    ...overrides,
  };
}

const salaried = row({
  employee_id: 2, name: 'Blake Synthetic', job_title: 'Office lead', employment_type: 'salary', salary_type: 'annual',
  pay_rate: '52000', earliest_effective_on: '2026-01-05',
  suggestion: {
    effective_on: '2026-12-13', pay_basis: 'salary', overtime_status: 'needs_review', standard_weekly_hours: 40,
    salary_covers_weekly_hours: 40, daily_schedule: SCHEDULE, timekeeping_mode: 'schedule_with_exceptions', source: 'operator_confirmed',
  },
});

const confirmed = row({
  employee_id: 3, name: 'Casey Synthetic', status: 'confirmed', status_reason: null, suggestion: null, fixable: false,
  current_profile: {
    id: 90, employee_id: 3, company_id: 7, effective_on: '2025-06-01', pay_basis: 'hourly', overtime_status: 'nonexempt',
    daily_schedule: {}, timekeeping_mode: 'manual', source: 'operator_confirmed', confirmation_status: 'confirmed',
  },
});

function list(overrides: Partial<WorkProfileReviewList> = {}): WorkProfileReviewList {
  return {
    rows: [confirmed, row({}), salaried], counts: { suggested: 2, confirmed: 1 }, can_confirm: true, max_rows: 200,
    open_period_start: '2026-12-16', coverage_start: '2026-12-13', ...overrides,
  };
}

function renderPage() {
  return render(<MemoryRouter><WorkProfilesPage /></MemoryRouter>);
}

function rowFor(name: string): HTMLElement {
  return screen.getAllByTestId('work-profile-row').find((element) => within(element).queryByText(name)) as HTMLElement;
}

describe('WorkProfilesPage', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    company.active = { id: 7, name: 'Harbor Synthetic Co' };
    api.list.mockResolvedValue({ data: list() });
  });

  it('suggests the average once, allows a worker to differ, and points staff to the missing setting', async () => {
    const user = userEvent.setup();
    const anotherHourly = row({ employee_id: 4, name: 'Drew Synthetic' });
    api.list.mockResolvedValue({ data: list({ rows: [row({ multiple_hourly_rates: true }), anotherHourly, { ...confirmed, multiple_hourly_rates: true }] }) });
    api.confirm.mockResolvedValue({ data: { confirmed: [] } });
    renderPage();

    expect(await screen.findByText('Multiple pay rates')).toBeTruthy();
    expect(screen.getAllByText(/If they work at two pay rates in a week/)).toHaveLength(1);
    const averyAverage = screen.getByRole<HTMLInputElement>('checkbox', { name: 'Use average for Avery Synthetic' });
    const drewAverage = screen.getByRole<HTMLInputElement>('checkbox', { name: 'Use average for Drew Synthetic' });
    expect(averyAverage.checked).toBe(true);
    expect(drewAverage.checked).toBe(true);
    drewAverage.focus();
    await user.keyboard(' ');
    expect(drewAverage.checked).toBe(false);
    expect(averyAverage.checked).toBe(true);

    await user.click(screen.getByRole('checkbox', { name: /Select all shown/ }));
    await user.click(screen.getByRole('button', { name: 'Confirm selected (2)' }));
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Confirm 2' }));
    await waitFor(() => expect(api.confirm).toHaveBeenCalledTimes(1));
    expect(api.confirm.mock.calls[0][1]).toEqual([
      expect.objectContaining({ employee_id: 1, work_profile: expect.objectContaining({ mixed_rate_pay_basis: 'weighted_average_778_115' }) }),
      expect.objectContaining({ employee_id: 4, work_profile: expect.objectContaining({ mixed_rate_pay_basis: null }) }),
    ]);

    await user.click(screen.getByRole('button', { name: 'Setting missing (1)' }));
    expect(screen.getByText('Two-rate overtime setting missing')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Set two-rate overtime' }).getAttribute('href')).toMatch(/\/employees\/3\/edit\?.*#employee-work-profile$/);
  });
  afterEach(cleanup);

  it('shows workers that need action first, with their status, and hides confirmed ones until asked', async () => {
    const user = userEvent.setup();
    renderPage();

    expect(await screen.findByText('Avery Synthetic')).toBeTruthy();
    expect(screen.getByText('Blake Synthetic')).toBeTruthy();
    expect(screen.queryByText('Casey Synthetic')).toBeNull();
    expect(within(rowFor('Avery Synthetic')).getByText('Suggested')).toBeTruthy();
    expect(within(rowFor('Avery Synthetic')).getByText(/Hourly · \$18\.50\/hr/)).toBeTruthy();
    expect(screen.getByRole('tab', { name: /Needs action\s*2/ }).getAttribute('aria-selected')).toBe('true');

    await user.click(screen.getByRole('tab', { name: /Confirmed\s*1/ }));
    expect(screen.getByText('Casey Synthetic')).toBeTruthy();
    expect(within(rowFor('Casey Synthetic')).getByText('Confirmed')).toBeTruthy();
    expect(within(rowFor('Casey Synthetic')).queryByRole('checkbox')).toBeNull();
  });

  it('searches by name', async () => {
    const user = userEvent.setup();
    renderPage();
    await screen.findByText('Avery Synthetic');

    await user.type(screen.getByRole('searchbox'), 'blake');

    expect(screen.queryByText('Avery Synthetic')).toBeNull();
    expect(screen.getByText('Blake Synthetic')).toBeTruthy();
  });

  it('shows the salary note and blocks confirming until an overtime status and its basis are recorded', async () => {
    const user = userEvent.setup();
    renderPage();
    await screen.findByText('Blake Synthetic');

    const blake = rowFor('Blake Synthetic');
    expect(within(blake).getByText(/Salary alone does not establish an overtime exemption/)).toBeTruthy();
    await user.click(within(blake).getByRole('checkbox', { name: 'Select Blake Synthetic' }));
    expect(within(blake).getByText('Choose an overtime status.')).toBeTruthy();
    expect(screen.getByRole('button', { name: /Confirm selected \(1\)/ })).toHaveProperty('disabled', true);

    await user.selectOptions(within(blake).getByLabelText('Overtime status for Blake Synthetic'), 'exempt');
    expect(within(blake).getByText('Choose the exemption category.')).toBeTruthy();
    await user.selectOptions(within(blake).getByLabelText('Exemption category'), 'administrative');
    await user.type(within(blake).getByLabelText('Basis for exemption'), 'Owner confirmed the duties test.');
    expect(screen.getByRole('button', { name: /Confirm selected \(1\)/ })).toHaveProperty('disabled', false);

    await user.selectOptions(within(blake).getByLabelText('Overtime status for Blake Synthetic'), 'nonexempt');
    expect(within(blake).getByText(/overtime already covered as straight time receives the additional half-time premium/)).toBeTruthy();
    expect(within(blake).getByText('Record where the covered hours come from.')).toBeTruthy();
  });

  it('confirms every selected worker in one request and reloads', async () => {
    const user = userEvent.setup();
    api.confirm.mockResolvedValue({ data: { confirmed: [{ employee_id: 1 }, { employee_id: 2 }] } });
    renderPage();
    await screen.findByText('Blake Synthetic');

    await user.click(screen.getByRole('checkbox', { name: /Select all shown \(2\)/ }));
    const blake = rowFor('Blake Synthetic');
    await user.selectOptions(within(blake).getByLabelText('Overtime status for Blake Synthetic'), 'exempt');
    await user.selectOptions(within(blake).getByLabelText('Exemption category'), 'administrative');
    await user.type(within(blake).getByLabelText('Basis for exemption'), 'Owner confirmed the duties test.');

    await user.click(screen.getByRole('button', { name: /Confirm selected \(2\)/ }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('1 hourly, eligible for overtime · 1 with the two-rate overtime setting')).toBeTruthy();
    expect(within(dialog).getByText('1 salaried, exempt from overtime')).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Confirm 2' }));

    await waitFor(() => expect(api.confirm).toHaveBeenCalledTimes(1));
    const [companyId, rows] = api.confirm.mock.calls[0];
    expect(companyId).toBe(7);
    expect(rows).toEqual([
      { employee_id: 1, mode: 'replace', expected_current_profile_id: null, work_profile: expect.objectContaining({ pay_basis: 'hourly', overtime_status: 'nonexempt', daily_schedule: {} }) },
      { employee_id: 2, mode: 'replace', expected_current_profile_id: null, work_profile: expect.objectContaining({
        pay_basis: 'salary', overtime_status: 'exempt', exemption_category: 'administrative',
        exemption_reason: 'Owner confirmed the duties test.', standard_weekly_hours: 40, daily_schedule: SCHEDULE,
        salary_covers_weekly_hours: undefined,
      }) },
    ]);
    expect(await screen.findByText('Confirmed 2 work profiles.')).toBeTruthy();
    expect(api.list).toHaveBeenCalledTimes(2);
  });

  it('shows each failing row and says nothing was saved', async () => {
    const user = userEvent.setup();
    api.confirm.mockRejectedValue(new ApiError('Nothing was saved.', 422, undefined, {
      error: 'Nothing was saved.',
      row_errors: [{ employee_id: 1, error: "The new work profile must begin after the current profile's effective date" }],
    }));
    renderPage();
    await screen.findByText('Avery Synthetic');

    await user.click(screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }));
    await user.click(screen.getByRole('button', { name: /Confirm selected \(1\)/ }));
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Confirm 1' }));

    expect(await screen.findByText(/Nothing was saved\. 1 row has a problem/)).toBeTruthy();
    expect(within(rowFor('Avery Synthetic')).getByRole('alert').textContent).toMatch(/must begin after the current profile/);
  });

  it('is read-only for someone who cannot confirm', async () => {
    api.list.mockResolvedValue({ data: list({ can_confirm: false }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.getByText(/Confirming them needs client configuration access/)).toBeTruthy();
    expect(screen.queryByRole('checkbox')).toBeNull();
    expect(screen.queryByRole('button', { name: /Confirm selected/ })).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'Setting missing (1)' }));
    expect(screen.getByText('Two-rate overtime setting missing')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Set two-rate overtime' })).toBeNull();
  });

  it('is read-only in a workspace that cannot be changed', async () => {
    company.active = { id: 7, name: 'Harbor Synthetic Co', workspace_can_write: false };
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.queryByRole('checkbox')).toBeNull();
  });

  it('shows hourly and contractor workers as eligible for overtime with no exempt choice or salary fields', async () => {
    api.list.mockResolvedValue({ data: list({
      rows: [row({}), row({
        employee_id: 4, name: 'Drew Synthetic', employment_type: 'contractor', pay_rate: '400', job_title: 'Bookkeeper',
        suggestion: { effective_on: '2026-12-13', pay_basis: 'contractor', overtime_status: 'nonexempt', daily_schedule: {}, timekeeping_mode: 'manual', source: 'operator_confirmed' },
      })],
      counts: { suggested: 2 },
    }) });
    renderPage();
    await screen.findByText('Drew Synthetic');

    const avery = rowFor('Avery Synthetic');
    expect(within(avery).getByText('Eligible for overtime')).toBeTruthy();
    expect(within(avery).queryByLabelText('Overtime status for Avery Synthetic', { selector: 'select' })).toBeNull();
    expect(within(avery).queryByText(/Hours covered by salary/)).toBeNull();
    expect(within(avery).getByText('Hours / week (optional)')).toBeTruthy();
    const drew = rowFor('Drew Synthetic');
    expect(within(drew).getByText('Contractor · straight time')).toBeTruthy();
    expect(within(drew).getByRole('checkbox', { name: 'Select Drew Synthetic' })).toBeTruthy();
  });

  it('shows the workspace read-only message instead of controls', async () => {
    company.active = { id: 7, name: 'Harbor Synthetic Co', workspace_can_write: false };
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.getByText(/You have read-only access to this workspace/)).toBeTruthy();
    expect(screen.queryByRole('checkbox')).toBeNull();
  });

  it('shows why a row cannot be fixed here and offers no checkbox for it', async () => {
    api.list.mockResolvedValue({ data: list({
      rows: [row({
        status: 'needs_confirmation', fixable: false, suggestion: null,
        status_reason: "The work profile starts on Dec 24, 2026, after the open pay period's first workweek (Dec 13, 2026). The existing profile's dates need correcting first.",
        current_profile: { id: 91, employee_id: 1, company_id: 7, effective_on: '2026-12-24', pay_basis: 'hourly', overtime_status: 'nonexempt',
          daily_schedule: {}, timekeeping_mode: 'manual', source: 'operator_confirmed', confirmation_status: 'confirmed' },
      })],
      counts: { needs_confirmation: 1 },
    }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    const avery = rowFor('Avery Synthetic');
    expect(within(avery).getByText(/dates need correcting first/)).toBeTruthy();
    expect(within(avery).queryByRole('checkbox')).toBeNull();
    expect(within(avery).getByRole('link', { name: 'Open employee' })).toBeTruthy();
  });

  it('says when a search matches no one, separately from everyone being confirmed', async () => {
    const user = userEvent.setup();
    renderPage();
    await screen.findByText('Avery Synthetic');

    await user.type(screen.getByRole('searchbox'), 'nobody');
    expect(screen.getByText('No one matches your search.')).toBeTruthy();
    expect(screen.queryByText(/Every active worker has a confirmed work profile/)).toBeNull();
  });

  it('will not confirm more workers than one request allows', async () => {
    const user = userEvent.setup();
    // Two hourly rows with complete suggestions, so only the limit can
    // disable Confirm.
    const second = row({ employee_id: 4, name: 'Devon Synthetic' });
    api.list.mockResolvedValue({ data: list({ max_rows: 1, rows: [row({}), second], counts: { suggested: 2 } }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    await user.click(screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }));
    expect(screen.getByRole('button', { name: /Confirm selected/ })).toHaveProperty('disabled', false);

    await user.click(screen.getByRole('checkbox', { name: 'Select Devon Synthetic' }));
    expect(screen.getByText(/Confirm at most 1 workers at a time/)).toBeTruthy();
    expect(screen.getByRole('button', { name: /Confirm selected/ })).toHaveProperty('disabled', true);

    await user.click(screen.getByRole('checkbox', { name: 'Select Devon Synthetic' }));
    expect(screen.queryByText(/Confirm at most 1 workers at a time/)).toBeNull();
    expect(screen.getByRole('button', { name: /Confirm selected/ })).toHaveProperty('disabled', false);
  });

  it('warns when a start date is moved before the open pay period', async () => {
    const user = userEvent.setup();
    renderPage();
    await screen.findByText('Avery Synthetic');

    const avery = rowFor('Avery Synthetic');
    expect(within(avery).queryByTestId('backdate-warning')).toBeNull();
    const start = within(avery).getByLabelText('Start date for Avery Synthetic');
    await user.clear(start);
    await user.type(start, '2026-12-01');
    expect(within(avery).getByTestId('backdate-warning').textContent).toMatch(/before the open pay period/);
  });

  it('says "before this workweek" when no pay period is open', async () => {
    const user = userEvent.setup();
    api.list.mockResolvedValue({ data: list({ open_period_start: null, coverage_start: '2026-12-20' }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    const avery = rowFor('Avery Synthetic');
    const start = within(avery).getByLabelText('Start date for Avery Synthetic');
    await user.clear(start);
    await user.type(start, '2026-12-14');
    const warning = within(avery).getByTestId('backdate-warning').textContent;
    expect(warning).toMatch(/before this workweek/);
    expect(warning).not.toMatch(/open pay period/);
  });

  it('confirms an unconfirmed profile in place, keeping its start date and sending only the overtime decision', async () => {
    const user = userEvent.setup();
    const copy = row({
      employee_id: 5, name: 'Emery Synthetic', status: 'needs_confirmation', mode: 'confirm_existing', profile_id: 55,
      status_reason: 'This profile was set up but never confirmed. Confirm this profile to keep its start date of Dec 27, 2026.',
      earliest_effective_on: '2026-12-27', suggested_effective_on: '2026-12-27',
      current_profile: {
        id: 55, employee_id: 5, company_id: 7, effective_on: '2026-12-27', pay_basis: 'hourly', overtime_status: 'needs_review',
        daily_schedule: {}, timekeeping_mode: 'manual', source: 'production_migration', confirmation_status: 'needs_confirmation',
      },
      suggestion: {
        effective_on: '2026-12-27', pay_basis: 'hourly', overtime_status: 'nonexempt', daily_schedule: {},
        timekeeping_mode: 'manual', source: 'production_migration',
      },
    });
    api.list.mockResolvedValue({ data: list({ rows: [copy], counts: { needs_confirmation: 1 }, coverage_start: '2026-12-27', open_period_start: null }) });
    api.confirm.mockResolvedValue({ data: { confirmed: [] } });
    renderPage();
    await screen.findByText('Emery Synthetic');

    const emery = rowFor('Emery Synthetic');
    expect(within(emery).getByTestId('confirm-in-place-note').textContent).toMatch(/keeps its start date/);
    expect(within(emery).queryByLabelText('Start date for Emery Synthetic', { selector: 'input' })).toBeNull();
    expect(within(emery).queryByLabelText('Timekeeping method for Emery Synthetic')).toBeNull();
    expect(within(emery).queryByTestId('backdate-warning')).toBeNull();

    await user.click(within(emery).getByRole('checkbox', { name: 'Select Emery Synthetic' }));
    await user.click(screen.getByRole('button', { name: /Confirm selected \(1\)/ }));
    const dialog = screen.getByRole('dialog');
    expect(dialog.textContent).toMatch(/The existing profile is confirmed as it stands, keeping its start date/);
    expect(dialog.textContent).not.toMatch(/new dated profile/);
    await user.click(within(dialog).getByRole('button', { name: 'Confirm 1' }));

    await waitFor(() => expect(api.confirm).toHaveBeenCalledTimes(1));
    const [, rows] = api.confirm.mock.calls[0];
    expect(rows).toEqual([{
      employee_id: 5, mode: 'confirm_existing', profile_id: 55, expected_current_profile_id: 55,
      work_profile: {
        overtime_status: 'nonexempt', mixed_rate_pay_basis: 'weighted_average_778_115', exemption_category: undefined, exemption_reason: undefined,
        salary_covers_weekly_hours: undefined, salary_coverage_reason: undefined,
      },
    }]);
  });

  it('describes a mix of new profiles and profiles confirmed in place', async () => {
    const user = userEvent.setup();
    const inPlace = row({
      employee_id: 5, name: 'Emery Synthetic', status: 'needs_confirmation', mode: 'confirm_existing', profile_id: 55,
      suggested_effective_on: '2026-12-13',
    });
    api.list.mockResolvedValue({ data: list({ rows: [row({}), inPlace], counts: { suggested: 1, needs_confirmation: 1 } }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    await user.click(screen.getByRole('checkbox', { name: /Select all shown \(2\)/ }));
    await user.click(screen.getByRole('button', { name: /Confirm selected \(2\)/ }));
    expect(screen.getByRole('dialog').textContent).toMatch(
      /1 worker gets a new dated profile from the start date shown, and 1 existing profile is confirmed as it stands, keeping its start date/,
    );
  });

  it('warns about the go-live date when a go-live review is open', async () => {
    const user = userEvent.setup();
    api.list.mockResolvedValue({ data: list({ rows: [row({})], counts: { suggested: 1 }, go_live_effective_on: '2026-10-01', coverage_start: '2026-10-01' }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    const avery = rowFor('Avery Synthetic');
    const start = within(avery).getByLabelText('Start date for Avery Synthetic');
    await user.clear(start);
    await user.type(start, '2026-09-28');
    expect(within(avery).getByTestId('backdate-warning').textContent).toMatch(/before the go-live date/);
  });

  it('does not warn about a mid-workweek go-live suggestion that starts the go-live workweek', async () => {
    const user = userEvent.setup();
    const replacement = row({
      status: 'needs_confirmation', earliest_effective_on: '2026-03-03', suggested_effective_on: '2026-09-27',
      suggestion: { ...row({}).suggestion!, effective_on: '2026-09-27' },
    });
    api.list.mockResolvedValue({ data: list({ rows: [replacement], counts: { needs_confirmation: 1 }, go_live_effective_on: '2026-10-01', coverage_start: '2026-10-01' }) });
    renderPage();
    await screen.findByText('Avery Synthetic');

    const avery = rowFor('Avery Synthetic');
    expect(within(avery).queryByTestId('backdate-warning')).toBeNull();
    const start = within(avery).getByLabelText('Start date for Avery Synthetic');
    await user.clear(start);
    await user.type(start, '2026-09-20');
    expect(within(avery).getByTestId('backdate-warning').textContent).toMatch(/before the go-live date/);
  });

  it('sends a replacement row with mode replace', async () => {
    const user = userEvent.setup();
    api.list.mockResolvedValue({ data: list({ rows: [row({})], counts: { suggested: 1 } }) });
    api.confirm.mockResolvedValue({ data: { confirmed: [] } });
    renderPage();
    await screen.findByText('Avery Synthetic');

    await user.click(screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }));
    await user.click(screen.getByRole('button', { name: /Confirm selected \(1\)/ }));
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Confirm 1' }));

    await waitFor(() => expect(api.confirm).toHaveBeenCalledTimes(1));
    expect(api.confirm.mock.calls[0][1][0]).toMatchObject({ employee_id: 1, mode: 'replace', work_profile: { effective_on: '2026-12-13' } });
  });

  it('asks for a refresh when someone else changed a profile', async () => {
    const user = userEvent.setup();
    api.confirm.mockRejectedValue(new ApiError('Someone else changed a work profile on this page since you opened it. Nothing was saved. Refresh the page and review again.', 409, undefined, {
      code: 'stale_work_profile', row_errors: [{ employee_id: 1, error: "Someone else changed this worker's work profile." }],
    }));
    renderPage();
    await screen.findByText('Avery Synthetic');

    await user.click(screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }));
    await user.click(screen.getByRole('button', { name: /Confirm selected \(1\)/ }));
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Confirm 1' }));

    expect(await screen.findByText(/Someone else changed a work profile/)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
  });

  it('rebuilds a draft when a refresh changes the row from a new profile to confirming in place', async () => {
    const user = userEvent.setup();
    const inPlace = row({
      status: 'needs_confirmation', mode: 'confirm_existing', profile_id: 55, suggested_effective_on: '2026-12-13',
      suggestion: { ...row({}).suggestion!, effective_on: '2026-12-13' },
    });
    api.list.mockResolvedValueOnce({ data: list({ rows: [row({})], counts: { suggested: 1 } }) })
      .mockResolvedValueOnce({ data: list({ rows: [inPlace], counts: { needs_confirmation: 1 } }) });
    api.confirm.mockRejectedValue(new ApiError('Someone else changed a work profile on this page since you opened it. Nothing was saved. Refresh the page and review again.', 409, undefined, {
      code: 'stale_work_profile', row_errors: [{ employee_id: 1, error: "Someone else changed this worker's work profile." }],
    }));
    renderPage();
    await screen.findByText('Avery Synthetic');

    const start = within(rowFor('Avery Synthetic')).getByLabelText('Start date for Avery Synthetic');
    await user.clear(start);
    await user.type(start, '2026-12-27');
    await user.click(screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }));
    await user.click(screen.getByRole('button', { name: /Confirm selected \(1\)/ }));
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Confirm 1' }));
    await user.click(await screen.findByRole('button', { name: 'Refresh' }));

    await waitFor(() => expect(within(rowFor('Avery Synthetic')).queryByTestId('confirm-in-place-note')).not.toBeNull());
    const avery = rowFor('Avery Synthetic');
    expect(within(avery).getByTestId('confirm-in-place-note').textContent).toMatch(/Dec 13, 2026/);
    expect(within(avery).queryByLabelText('Start date for Avery Synthetic', { selector: 'input' })).toBeNull();
    expect((screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }) as HTMLInputElement).checked).toBe(false);
  });

  it('rebuilds a replacement draft when a refresh changes the suggested pay type', async () => {
    const user = userEvent.setup();
    const contractor = row({ employment_type: 'contractor', suggestion: { ...row({}).suggestion!, pay_basis: 'contractor' } });
    api.list.mockResolvedValueOnce({ data: list({ rows: [row({})], counts: { suggested: 1 } }) })
      .mockResolvedValueOnce({ data: list({ rows: [contractor], counts: { suggested: 1 } }) });
    api.confirm.mockRejectedValue(new ApiError('Someone else changed a work profile on this page since you opened it. Nothing was saved. Refresh the page and review again.', 409, undefined, {
      code: 'stale_work_profile', row_errors: [{ employee_id: 1, error: "Someone else changed this worker's work profile." }],
    }));
    renderPage();
    await screen.findByText('Avery Synthetic');

    const start = within(rowFor('Avery Synthetic')).getByLabelText('Start date for Avery Synthetic');
    await user.clear(start);
    await user.type(start, '2026-12-27');
    await user.click(screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }));
    await user.click(screen.getByRole('button', { name: /Confirm selected \(1\)/ }));
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Confirm 1' }));
    await user.click(await screen.findByRole('button', { name: 'Refresh' }));

    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
    await waitFor(() => expect((within(rowFor('Avery Synthetic')).getByLabelText('Start date for Avery Synthetic') as HTMLInputElement).value)
      .toBe('2026-12-13'));
    expect((screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }) as HTMLInputElement).checked).toBe(false);
  });

  it('keeps a confirmed worker shown as confirmed even if the reload fails', async () => {
    const user = userEvent.setup();
    api.list.mockResolvedValueOnce({ data: list() }).mockRejectedValueOnce(new Error('Network down'));
    api.confirm.mockResolvedValue({ data: { confirmed: [{ employee_id: 1, profile: {
      id: 95, employee_id: 1, company_id: 7, effective_on: '2026-12-13', pay_basis: 'hourly', overtime_status: 'nonexempt',
      daily_schedule: {}, timekeeping_mode: 'manual', source: 'operator_confirmed', confirmation_status: 'confirmed',
    } }] } });
    renderPage();
    await screen.findByText('Avery Synthetic');

    await user.click(screen.getByRole('checkbox', { name: 'Select Avery Synthetic' }));
    await user.click(screen.getByRole('button', { name: /Confirm selected \(1\)/ }));
    await user.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Confirm 1' }));

    expect(await screen.findByText('Confirmed 1 work profile.')).toBeTruthy();
    expect(await screen.findByText('Network down')).toBeTruthy();
    expect(screen.queryByText('Avery Synthetic')).toBeNull();
    await user.click(screen.getByRole('tab', { name: /Confirmed/ }));
    expect(within(rowFor('Avery Synthetic')).queryByRole('checkbox')).toBeNull();
  });
});
