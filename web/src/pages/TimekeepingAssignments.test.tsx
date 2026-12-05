// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { timekeepingAssignmentsApi, type TimekeepingAssignmentsWorkspace, type TimekeepingWorkerDetail } from '@/services/timekeeping-assignments';
import TimekeepingAssignments from './TimekeepingAssignments';

afterEach(cleanup);

const workspaceFixture: TimekeepingAssignmentsWorkspace = {
  company_id: 7,
  timezone: 'Pacific/Guam',
  workweek_starts_on_weekday: 0,
  sites: [
    { id: 1, name: 'North Yard', code: 'NY', timezone: 'Pacific/Guam', status: 'active', archived_at: null },
  ],
  review_groups: [
    { id: 2, name: 'Field Crew A', code: null, status: 'active', archived_at: null },
  ],
  work_categories: [
    { id: 3, name: 'Installation', code: 'INST', status: 'active', archived_at: null },
  ],
  schedules: [
    {
      id: 4,
      name: 'Weekday Day',
      timezone: 'Pacific/Guam',
      workdays: [1, 2, 3, 4, 5],
      start_time_minutes: 480,
      end_time_minutes: 1020,
      crosses_midnight: false,
      early_clock_in_minutes: 5,
      status: 'active',
      archived_at: null,
    },
  ],
  workers: [
    {
      employee_id: 55,
      full_name: 'Alex Rivera',
      status: 'active',
      assignment: null,
      evidence_count: 1,
    },
  ],
};

const workerDetailFixture: TimekeepingWorkerDetail = {
  employee: { id: 55, full_name: 'Alex Rivera', status: 'active' },
  current_assignment: null,
  assignment_history: [],
  work_choice_evidence: [
    {
      id: 99,
      worker_assignment_id: 12,
      site_id: 1,
      site_name: 'North Yard',
      site_status: 'archived',
      work_category_id: 3,
      work_category_name: 'Installation',
      work_category_status: 'active',
      schedule_id: 4,
      schedule_name: 'Weekday Day',
      schedule_status: 'active',
      review_group_id: 2,
      review_group_name: 'Field Crew A',
      review_group_status: 'active',
      note: 'Historical shift',
      recorded_at: '2026-12-05T08:00:00Z',
      work_date: '2026-12-05',
      timezone: 'Pacific/Guam',
    },
  ],
};

describe('TimekeepingAssignments', () => {
  it('renders catalog, manages a worker assignment, and displays archived historical evidence', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockResolvedValue(workspaceFixture);
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkerDetail').mockResolvedValue(workerDetailFixture);
    const assignSpy = vi.spyOn(timekeepingAssignmentsApi, 'assignWorker').mockResolvedValue({
      assignment: {
        id: 13,
        employee_id: 55,
        version: 1,
        status: 'active',
        assigned_at: '2026-12-05T09:00:00Z',
        assigned_by_name: 'Manager',
        superseded_at: null,
        schedule: workspaceFixture.schedules[0],
        review_group: workspaceFixture.review_groups[0],
        sites: [{ ...workspaceFixture.sites[0], is_primary: true }],
        work_categories: [workspaceFixture.work_categories[0]],
      },
    });

    render(<TimekeepingAssignments />);

    expect(await screen.findByText('Schedules & work choices')).toBeTruthy();
    expect(screen.getByText('North Yard (NY)')).toBeTruthy();
    expect(screen.getByText('Alex Rivera')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Manage' }));
    expect(await screen.findByText('Assign Alex Rivera')).toBeTruthy();
    expect(screen.getByText('North Yard (archived) · Installation (active)')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Save worker assignment' }));
    await waitFor(() => {
      expect(assignSpy).toHaveBeenCalledWith(55, {
        schedule_id: null,
        review_group_id: null,
        site_ids: [],
        primary_site_id: null,
        work_category_ids: [],
      });
    });
  });

  it('shows switched-off alert when Phone clock is off', async () => {
    vi.spyOn(timekeepingAssignmentsApi, 'getWorkspace').mockRejectedValue(
      new ApiError('Phone clock is switched off', 404),
    );

    render(<TimekeepingAssignments />);
    expect(await screen.findByText(/Phone clock is switched off for this company/i)).toBeTruthy();
  });
});
