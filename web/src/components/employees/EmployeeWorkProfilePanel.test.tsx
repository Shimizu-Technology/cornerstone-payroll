// @vitest-environment jsdom
import { waitFor, cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Employee } from '@/types';
import type { CompanyListItem } from '@/services/api';
import { EmployeeWorkProfilePanel } from './EmployeeWorkProfilePanel';

const mocks = vi.hoisted(() => ({ activeCompany: null as CompanyListItem | null, create: vi.fn(), confirm: vi.fn() }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: { id: 1, client_capabilities: ['manage_client_configuration'], ...mocks.activeCompany }, activeCompanyId: 1 }) }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({}) }));
vi.mock('@/services/api', () => ({ employeesApi: { createWorkProfile: mocks.create, confirmWorkProfile: mocks.confirm } }));
vi.mock('./EmployeeTimeRecordsDialog', () => ({ EmployeeTimeRecordsDialog: () => null }));
const employee = { id: 5, employment_type: 'salary', hire_date: '2026-01-01' } as Employee;

describe('work profile workspace permissions', () => {
  afterEach(cleanup);
  beforeEach(() => { vi.clearAllMocks(); mocks.activeCompany = null; });
  it('keeps daily time review while hiding configuration writes from a manager workspace operator', () => {
    mocks.activeCompany = { test_workspace: true, workspace_can_write: true, workspace_write_permissions: { manage_client_configuration: false } } as unknown as CompanyListItem;
    const view = render(<EmployeeWorkProfilePanel employee={employee} canManage onUpdated={vi.fn()} />);
    expect(screen.getByRole('button', { name: 'Review daily time' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Set up profile' })).toBeNull();
    mocks.activeCompany = { ...mocks.activeCompany, workspace_write_permissions: { manage_client_configuration: true } };
    view.rerender(<EmployeeWorkProfilePanel employee={employee} canManage onUpdated={vi.fn()} />);
    expect(screen.getByRole('button', { name: 'Set up profile' })).toBeTruthy();
    view.rerender(<EmployeeWorkProfilePanel employee={employee} canManage={false} onUpdated={vi.fn()} />);
    expect(screen.queryByRole('button', { name: 'Set up profile' })).toBeNull();
  });
  it('preserves an open draft and Cancel when effective configuration permission disappears', async () => {
    const user = userEvent.setup();
    const configuredEmployee = { ...employee, current_work_profile: {
      id: 7, effective_on: '2026-01-01', overtime_status: 'nonexempt', standard_weekly_hours: 40,
      salary_covers_weekly_hours: 40, salary_coverage_reason: 'Confirmed employment agreement',
      timekeeping_mode: 'schedule_with_exceptions', daily_schedule: { monday: 8, tuesday: 8, wednesday: 8, thursday: 8, friday: 8, saturday: 0, sunday: 0 },
    } } as unknown as Employee;
    const view = render(<EmployeeWorkProfilePanel employee={configuredEmployee} canManage onUpdated={vi.fn()} />);
    await user.click(screen.getByRole('button', { name: 'Change profile' }));
    const confirmation = screen.getByPlaceholderText('Example: Employment agreement confirms the weekly salary covers 45 straight-time hours.');
    await user.type(confirmation, ' Retained draft');
    expect(screen.getByRole('button', { name: 'Confirm new profile' }).hasAttribute('disabled')).toBe(false);
    mocks.activeCompany = { test_workspace: true, workspace_can_write: true, workspace_write_permissions: { manage_client_configuration: false } } as unknown as CompanyListItem;
    view.rerender(<EmployeeWorkProfilePanel employee={configuredEmployee} canManage onUpdated={vi.fn()} />);
    expect((confirmation as HTMLTextAreaElement).value).toContain('Retained draft');
    expect(screen.getByRole('button', { name: 'Confirm new profile' }).hasAttribute('disabled')).toBe(true);
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(mocks.create).not.toHaveBeenCalled();
  });

  it('gives an hourly worker a dated profile that is always eligible for overtime, with no salary fields', async () => {
    const user = userEvent.setup();
    const onUpdated = vi.fn();
    mocks.create.mockResolvedValue({ data: { id: 9 } });
    const hourly = { id: 6, employment_type: 'hourly', hire_date: '2026-01-01', current_work_profile: {
      id: 8, effective_on: '2026-01-01', pay_basis: 'hourly', overtime_status: 'nonexempt', timekeeping_mode: 'manual', daily_schedule: {},
    } } as unknown as Employee;
    render(<EmployeeWorkProfilePanel employee={hourly} canManage onUpdated={onUpdated} />);

    expect(screen.getByText('Timekeeping & overtime profile')).toBeTruthy();
    expect(screen.getByText('Hourly · overtime eligible')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Change profile' }));
    expect(screen.getByRole('heading', { name: 'Confirm a new work profile' })).toBeTruthy();
    expect(screen.getByText('Eligible for overtime')).toBeTruthy();
    expect(screen.queryByRole('option', { name: 'Exempt from overtime' })).toBeNull();
    expect(screen.queryByText(/Weekly hours covered by salary/)).toBeNull();
    expect(screen.getByRole<HTMLInputElement>('checkbox', { name: /overtime uses the average/ }).checked).toBe(true);

    await user.click(screen.getByRole('button', { name: 'Confirm new profile' }));
    await waitFor(() => expect(mocks.create).toHaveBeenCalledTimes(1));
    const [, payload] = mocks.create.mock.calls[0];
    expect(payload).toMatchObject({ pay_basis: 'hourly', overtime_status: 'nonexempt', timekeeping_mode: 'manual', daily_schedule: {}, mixed_rate_pay_basis: 'weighted_average_778_115' });
    expect(payload).not.toHaveProperty('salary_covers_weekly_hours');
    expect(payload).not.toHaveProperty('exemption_category');
    expect(onUpdated).toHaveBeenCalled();
  });

  it('labels a contractor as paid straight time and lets their profile be set up', async () => {
    const user = userEvent.setup();
    const contractor = { id: 7, employment_type: 'contractor', hire_date: '2026-01-01' } as Employee;
    render(<EmployeeWorkProfilePanel employee={contractor} canManage onUpdated={vi.fn()} />);

    expect(screen.getByText('Work profile is not confirmed')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Set up profile' }));
    expect(screen.getByText('Contractor · paid straight time')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Confirm new profile' }).hasAttribute('disabled')).toBe(false);
  });

  it('shows an hourly profile that still needs review as needing review, not confirmed', () => {
    const hourly = { id: 6, employment_type: 'hourly', hire_date: '2026-01-01', current_work_profile: {
      id: 8, effective_on: '2026-01-01', pay_basis: 'hourly', overtime_status: 'needs_review', confirmation_status: 'confirmed',
      timekeeping_mode: 'manual', daily_schedule: {},
    } } as unknown as Employee;
    render(<EmployeeWorkProfilePanel employee={hourly} canManage onUpdated={vi.fn()} />);

    expect(screen.getByText('Overtime status needs review')).toBeTruthy();
    expect(screen.queryByText('Hourly · overtime eligible')).toBeNull();
    expect(screen.getByText('Needs review')).toBeTruthy();
    expect(screen.queryByText('Confirmed')).toBeNull();
    // An hourly worker is never exempt, so the tile doesn't ask to choose.
    expect(screen.getByText(/Confirm this worker’s profile so their overtime status is recorded/)).toBeTruthy();
    expect(screen.queryByText(/Choose exempt/)).toBeNull();
  });

  it('confirms an unconfirmed profile in place, keeping its start date', async () => {
    const user = userEvent.setup();
    const onUpdated = vi.fn();
    mocks.confirm.mockResolvedValue({ data: { id: 9 } });
    const copied = { id: 6, employment_type: 'hourly', hire_date: '2026-01-01', current_work_profile: {
      id: 9, effective_on: '2026-12-27', pay_basis: 'hourly', overtime_status: 'needs_review', confirmation_status: 'needs_confirmation',
      standard_weekly_hours: 30, timekeeping_mode: 'manual', daily_schedule: {}, source: 'production_migration',
    } } as unknown as Employee;
    render(<EmployeeWorkProfilePanel employee={copied} canManage onUpdated={onUpdated} />);

    await user.click(screen.getByRole('button', { name: 'Confirm this profile' }));
    expect(screen.getByRole('heading', { name: 'Confirm this work profile' })).toBeTruthy();
    expect(screen.getByTestId('in-place-effective-date').textContent).toContain('(kept)');
    expect(screen.queryByText('Timekeeping method')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Confirm profile' }));

    await waitFor(() => expect(mocks.confirm).toHaveBeenCalledTimes(1));
    const [employeeId, profileId, payload, expected] = mocks.confirm.mock.calls[0];
    expect([employeeId, profileId, expected]).toEqual([6, 9, 9]);
    expect(payload).toMatchObject({ overtime_status: 'nonexempt', mixed_rate_pay_basis: 'weighted_average_778_115' });
    expect(payload).not.toHaveProperty('effective_on');
    expect(payload).not.toHaveProperty('timekeeping_mode');
    expect(mocks.create).not.toHaveBeenCalled();
    expect(onUpdated).toHaveBeenCalled();
  });

  it('does not offer to confirm in place a profile that is already confirmed or no longer matches the pay type', () => {
    const confirmed = { id: 6, employment_type: 'hourly', hire_date: '2026-01-01', current_work_profile: {
      id: 8, effective_on: '2026-01-01', pay_basis: 'hourly', overtime_status: 'nonexempt', confirmation_status: 'confirmed',
      timekeeping_mode: 'manual', daily_schedule: {},
    } } as unknown as Employee;
    const view = render(<EmployeeWorkProfilePanel employee={confirmed} canManage onUpdated={vi.fn()} />);
    expect(screen.queryByRole('button', { name: 'Confirm this profile' })).toBeNull();

    const moved = { ...confirmed, employment_type: 'salary', current_work_profile: { ...confirmed.current_work_profile, confirmation_status: 'needs_confirmation' } } as unknown as Employee;
    view.rerender(<EmployeeWorkProfilePanel employee={moved} canManage onUpdated={vi.fn()} />);
    expect(screen.queryByRole('button', { name: 'Confirm this profile' })).toBeNull();
  });

  it('shows an unconfirmed profile as needing confirmation', () => {
    const copied = { ...employee, current_work_profile: {
      id: 9, effective_on: '2026-01-01', pay_basis: 'salary', overtime_status: 'exempt', confirmation_status: 'needs_confirmation',
      standard_weekly_hours: 40, timekeeping_mode: 'schedule_with_exceptions', daily_schedule: {},
    } } as unknown as Employee;
    render(<EmployeeWorkProfilePanel employee={copied} canManage onUpdated={vi.fn()} />);

    expect(screen.getByText('Needs confirmation')).toBeTruthy();
    expect(screen.queryByText('Confirmed')).toBeNull();
  });

  it('keeps the daily schedule optional for an hourly worker, with no hours-mismatch badge', async () => {
    const user = userEvent.setup();
    const hourly = { id: 6, employment_type: 'hourly', hire_date: '2026-01-01', current_work_profile: {
      id: 8, effective_on: '2026-01-01', pay_basis: 'hourly', overtime_status: 'nonexempt', confirmation_status: 'confirmed',
      standard_weekly_hours: 30, timekeeping_mode: 'schedule_with_exceptions', daily_schedule: { monday: 8 },
    } } as unknown as Employee;
    render(<EmployeeWorkProfilePanel employee={hourly} canManage onUpdated={vi.fn()} />);
    await user.click(screen.getByRole('button', { name: 'Change profile' }));

    const label = screen.getByText(/Normal daily schedule/);
    expect(label.textContent).toContain('(optional)');
    expect(label.textContent).not.toContain('*');
    expect(screen.queryByTestId('schedule-total')).toBeNull();
  });

  it('defaults the effective date from the Guam calendar, not the browser clock', async () => {
    const previousTz = process.env.TZ;
    process.env.TZ = 'America/Los_Angeles';
    vi.useFakeTimers({ toFake: ['Date'] });
    // 3:30 PM Dec 24 UTC is already 1:30 AM Dec 25 in Guam.
    vi.setSystemTime(new Date('2026-12-24T15:30:00Z'));
    try {
      const user = userEvent.setup();
      const hourly = { id: 6, employment_type: 'hourly', hire_date: '2026-01-01' } as Employee;
      render(<EmployeeWorkProfilePanel employee={hourly} canManage onUpdated={vi.fn()} />);
      await user.click(screen.getByRole('button', { name: 'Set up profile' }));
      expect(screen.getByDisplayValue('2026-12-25')).toBeTruthy();
    } finally {
      vi.useRealTimers();
      process.env.TZ = previousTz;
    }
  });
});
