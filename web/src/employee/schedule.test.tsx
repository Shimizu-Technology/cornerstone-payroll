// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, type EmployeeApi } from './api';
import { EmployeeSessionContext, type EmployeeSessionContextValue } from './contexts';
import { ScheduleScreen } from './schedule';
import type { WorkerScheduleState } from './schedule-contracts';

afterEach(cleanup);

function makeScheduleState(overrides: Partial<WorkerScheduleState> = {}): WorkerScheduleState {
  return {
    canSelectWork: true,
    assignmentVersion: 1,
    assignedAt: '2026-12-05T08:00:00Z',
    schedule: {
      id: '10',
      name: 'Weekday Day Shift',
      timezone: 'Pacific/Guam',
      workdays: [1, 2, 3, 4, 5],
      startTimeMinutes: 480,
      endTimeMinutes: 1020,
      crossesMidnight: false,
      earlyClockInMinutes: 5,
      status: 'active',
    },
    reviewGroup: { id: '20', name: 'Field Crew A', code: null, status: 'active' },
    allowedSites: [
      { id: '30', name: 'North Yard', code: 'NY', timezone: 'Pacific/Guam', status: 'active', isPrimary: true },
    ],
    allowedWorkCategories: [
      { id: '40', name: 'Installation', code: 'INST', status: 'active' },
    ],
    recordedChoices: [
      {
        id: '99',
        workerAssignmentId: '5',
        siteId: '29',
        siteName: 'Old Depot',
        siteStatus: 'archived',
        workCategoryId: '39',
        workCategoryName: 'Legacy Survey',
        workCategoryStatus: 'archived',
        scheduleId: '10',
        scheduleName: 'Weekday Day Shift',
        scheduleStatus: 'active',
        reviewGroupId: '20',
        reviewGroupName: 'Field Crew A',
        reviewGroupStatus: 'active',
        note: 'Prior shift note',
        recordedAt: '2026-12-04T22:15:00Z',
        workDate: '2026-12-05',
        timezone: 'Pacific/Guam',
      },
    ],
    ...overrides,
  };
}

function renderSchedule(apiOverrides: Partial<EmployeeApi>, phoneClock = true) {
  const api = {
    schedule: vi.fn().mockResolvedValue(makeScheduleState()),
    recordWorkChoice: vi.fn(),
    ...apiOverrides,
  } as unknown as EmployeeApi;

  const session: EmployeeSessionContextValue = {
    api,
    state: {
      status: 'ready',
      link: {
        id: '1',
        companyName: 'Harbor Demo Works',
        subdomainSlug: 'harbor-demo',
        demo: true,
        status: 'active',
        formerAccessUntil: null,
        latestPayDate: null,
      },
      links: [],
      info: {
        firstName: 'Alex',
        status: 'active',
        formerAccessUntil: null,
        nextPayday: null,
        w2Delivery: null,
        demo: true,
        features: {
          stubs: true,
          taxForms: true,
          profileRequests: true,
          deliveryConsent: true,
          withholding: false,
          w4Drafts: false,
          phoneClock,
        },
        w4Task: null,
      },
    },
    isViewOnly: false,
    memory: new Map<string, unknown>(),
    retry: vi.fn(),
    chooseLink: vi.fn(),
    refreshContext: vi.fn(),
    reportError: vi.fn(),
  } as unknown as EmployeeSessionContextValue;

  return {
    api,
    ...render(
      <MemoryRouter initialEntries={['/schedule']}>
        <EmployeeSessionContext.Provider value={session}>
          <ScheduleScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    ),
  };
}

describe('ScheduleScreen', () => {
  it('shows the assigned schedule, active choices, and archived historical evidence, and records a new choice', async () => {
    const user = userEvent.setup();
    const updatedState = makeScheduleState({
      recordedChoices: [
        {
          id: '100',
          workerAssignmentId: '5',
          siteId: '30',
          siteName: 'North Yard',
          siteStatus: 'active',
          workCategoryId: '40',
          workCategoryName: 'Installation',
          workCategoryStatus: 'active',
          scheduleId: '10',
          scheduleName: 'Weekday Day Shift',
          scheduleStatus: 'active',
          reviewGroupId: '20',
          reviewGroupName: 'Field Crew A',
          reviewGroupStatus: 'active',
          note: 'Start route',
          recordedAt: '2026-12-05T09:00:00Z',
          workDate: '2026-12-05',
          timezone: 'Pacific/Guam',
        },
        ...makeScheduleState().recordedChoices,
      ],
    });
    const recordWorkChoice = vi.fn().mockResolvedValue({
      selection: updatedState.recordedChoices[0],
      scheduleState: updatedState,
    });

    renderSchedule({ recordWorkChoice });

    expect(await screen.findByText('Weekday Day Shift')).toBeTruthy();
    expect(screen.getAllByText(/Field Crew A/).length).toBeGreaterThan(0);
    expect(screen.getByText('Old Depot · Legacy Survey')).toBeTruthy();
    expect(screen.getByText('Site archived')).toBeTruthy();
    expect(screen.getByText('Category archived')).toBeTruthy();

    await user.type(screen.getByPlaceholderText('Optional work note'), 'Start route');
    await user.click(screen.getByRole('button', { name: 'Save work choice' }));

    await waitFor(() => {
      expect(recordWorkChoice).toHaveBeenCalledWith('1', {
        siteId: '30',
        workCategoryId: '40',
        expectedAssignmentVersion: 1,
        note: 'Start route',
      });
    });
    expect(await screen.findByText('Saved North Yard · Installation.')).toBeTruthy();
  });

  it('surfaces server-side stale assignment errors and refreshes choices', async () => {
    const user = userEvent.setup();
    const schedule = vi.fn().mockResolvedValue(makeScheduleState());
    const recordWorkChoice = vi.fn().mockRejectedValue(new EmployeeApiError('assignment_changed', 409));

    renderSchedule({ schedule, recordWorkChoice });
    await screen.findByText('Weekday Day Shift');

    await user.click(screen.getByRole('button', { name: 'Save work choice' }));

    expect(
      await screen.findByText('Your assigned schedule or work choices changed. We refreshed your current choices.'),
    ).toBeTruthy();
    await waitFor(() => {
      expect(schedule).toHaveBeenCalledTimes(2);
    });
  });

  it('renders disabled placeholder when phoneClock is switched off', () => {
    renderSchedule({}, false);
    expect(screen.getByText('Schedule not enabled')).toBeTruthy();
  });
});
