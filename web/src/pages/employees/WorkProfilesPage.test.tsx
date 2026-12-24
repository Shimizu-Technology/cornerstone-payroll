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
    salary_type: null, pay_rate: '18.5', pay_frequency: 'biweekly', hire_date: '2026-03-02', status: 'suggested',
    status_reason: 'No work profile yet.', current_profile: null, earliest_effective_on: '2026-03-02',
    suggestion: {
      effective_on: '2026-03-02', pay_basis: 'hourly', overtime_status: 'nonexempt', daily_schedule: {},
      timekeeping_mode: 'manual', source: 'operator_confirmed',
    },
    ...overrides,
  };
}

const salaried = row({
  employee_id: 2, name: 'Blake Synthetic', job_title: 'Office lead', employment_type: 'salary', salary_type: 'annual',
  pay_rate: '52000', earliest_effective_on: '2026-01-05',
  suggestion: {
    effective_on: '2026-01-05', pay_basis: 'salary', overtime_status: 'needs_review', standard_weekly_hours: 40,
    salary_covers_weekly_hours: 40, daily_schedule: SCHEDULE, timekeeping_mode: 'schedule_with_exceptions', source: 'operator_confirmed',
  },
});

const confirmed = row({
  employee_id: 3, name: 'Casey Synthetic', status: 'confirmed', status_reason: null, suggestion: null,
  current_profile: {
    id: 90, employee_id: 3, company_id: 7, effective_on: '2025-06-01', pay_basis: 'hourly', overtime_status: 'nonexempt',
    daily_schedule: {}, timekeeping_mode: 'manual', source: 'operator_confirmed', confirmation_status: 'confirmed',
  },
});

function list(overrides: Partial<WorkProfileReviewList> = {}): WorkProfileReviewList {
  return { rows: [confirmed, row({}), salaried], counts: { suggested: 2, confirmed: 1 }, can_confirm: true, ...overrides };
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
    expect(within(dialog).getByText('1 hourly, eligible for overtime')).toBeTruthy();
    expect(within(dialog).getByText('1 salaried, exempt from overtime')).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Confirm 2' }));

    await waitFor(() => expect(api.confirm).toHaveBeenCalledTimes(1));
    const [companyId, rows] = api.confirm.mock.calls[0];
    expect(companyId).toBe(7);
    expect(rows).toEqual([
      { employee_id: 1, work_profile: expect.objectContaining({ pay_basis: 'hourly', overtime_status: 'nonexempt', daily_schedule: {} }) },
      { employee_id: 2, work_profile: expect.objectContaining({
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
  });

  it('is read-only in a workspace that cannot be changed', async () => {
    company.active = { id: 7, name: 'Harbor Synthetic Co', workspace_can_write: false };
    renderPage();
    await screen.findByText('Avery Synthetic');

    expect(screen.queryByRole('checkbox')).toBeNull();
  });
});
