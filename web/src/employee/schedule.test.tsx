// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, type EmployeeApi } from './api';
import { ClockScreen } from './clock';
import type { PhoneClockActionResult, PhoneClockState } from './contracts';
import { EmployeeSessionContext, type EmployeeSessionValue } from './contexts';
import { ScheduleScreen } from './schedule';
import type { WorkerScheduleState } from './schedule-contracts';

afterEach(() => {
  cleanup();
  sessionStorage.clear();
});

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
        shiftId: '501',
        punchId: '601',
        workerAssignmentId: '5',
        assignmentVersion: 1,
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
        note: null,
        recordedAt: '2026-12-04T22:15:00Z',
        workDate: '2026-12-05',
        timezone: 'Pacific/Guam',
      },
    ],
    recordedChoicesPagination: {
      page: 1,
      perPage: 50,
      totalCount: 1,
      totalPages: 1,
      hasMore: false,
      nextPage: null,
      prevPage: null,
    },
    ...overrides,
  };
}

function makeClockState(overrides: Partial<PhoneClockState> = {}): PhoneClockState {
  return {
    status: 'clocked_out',
    canClock: true,
    timezone: 'Pacific/Guam',
    serverNow: '2026-12-05T08:00:00+10:00',
    localDate: '2026-12-05',
    activeShift: null,
    recentShifts: [],
    workChoices: {
      assignmentVersion: 2,
      allowedSites: [
        { id: '30', name: 'North Yard', code: 'NY', timezone: 'Pacific/Guam', isPrimary: true },
      ],
      allowedWorkCategories: [
        { id: '40', name: 'Installation', code: 'INST' },
      ],
    },
    ...overrides,
  };
}

function makeSession(api: EmployeeApi, phoneClock = true): EmployeeSessionValue {
  return {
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
      },
    },
    isFormer: false,
    isViewOnly: false,
    readOnly: false,
    memory: new Map<string, unknown>(),
    retry: vi.fn(),
    chooseLink: vi.fn(),
    reportError: vi.fn(),
  };
}

describe('ScheduleScreen', () => {
  it('shows assigned schedule, allowed choices, archived history, and paginates older evidence', async () => {
    const user = userEvent.setup();
    const page1 = makeScheduleState({
      recordedChoicesPagination: {
        page: 1,
        perPage: 50,
        totalCount: 55,
        totalPages: 2,
        hasMore: true,
        nextPage: 2,
        prevPage: null,
      },
    });
    const page2 = makeScheduleState({
      recordedChoices: [
        {
          ...page1.recordedChoices[0],
          id: '55',
          siteName: 'Older Wharf',
          workCategoryName: 'Archive Maintenance',
        },
      ],
      recordedChoicesPagination: {
        page: 2,
        perPage: 50,
        totalCount: 55,
        totalPages: 2,
        hasMore: false,
        nextPage: null,
        prevPage: 1,
      },
    });
    const schedule = vi.fn().mockImplementation((_linkId: string, opts?: { page?: number }) => (
      Promise.resolve(opts?.page === 2 ? page2 : page1)
    ));
    const api = { schedule } as unknown as EmployeeApi;

    render(
      <MemoryRouter initialEntries={['/schedule']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ScheduleScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );

    expect(await screen.findByText('Weekday Day Shift')).toBeTruthy();
    expect(screen.getAllByText(/Field Crew A/).length).toBeGreaterThan(0);
    expect(screen.getByText('Old Depot · Legacy Survey')).toBeTruthy();
    expect(screen.getByText('Site archived')).toBeTruthy();
    expect(screen.getByText('Category archived')).toBeTruthy();
    expect(screen.getByText('Page 1 of 2 (55 total)')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Older Wharf · Archive Maintenance')).toBeTruthy();
    expect(screen.getByText('Page 2 of 2 (55 total)')).toBeTruthy();
  });

  it('renders disabled placeholder when phoneClock is switched off', () => {
    const api = { schedule: vi.fn() } as unknown as EmployeeApi;
    render(
      <MemoryRouter initialEntries={['/schedule']}>
        <EmployeeSessionContext.Provider value={makeSession(api, false)}>
          <ScheduleScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );
    expect(screen.getByText('Schedule not enabled')).toBeTruthy();
  });
});

describe('ClockScreen with work choices', () => {
  it('submits selected site, work category, and assignment version to normal clock-in without auto-selecting', async () => {
    const user = userEvent.setup();
    const initialClockState = makeClockState();
    const clockInResult: PhoneClockActionResult = {
      action: 'clock_in',
      actionKey: 'ck_test',
      saved: true,
      status: 'working',
      timezone: 'Pacific/Guam',
      replayed: false,
      breakEntry: null,
      exception: null,
      recovery: null,
      reviewExceptions: [],
      punch: {
        id: '601',
        punchType: 'clock_in',
        captureChannel: 'phone',
        occurredAt: '2026-12-05T08:05:00+10:00',
        workDate: '2026-12-05',
        workweekStartedOn: '2026-11-29',
        timezone: 'Pacific/Guam',
      },
      shift: {
        id: '501',
        status: 'working',
        entrySource: 'phone',
        timezone: 'Pacific/Guam',
        clockedInAt: '2026-12-05T08:05:00+10:00',
        clockedOutAt: null,
        clockInWorkDate: '2026-12-05',
        clockOutWorkDate: null,
        workweekStartedOn: '2026-11-29',
        crossesMidnight: false,
        workedSeconds: null,
        paidBreakSeconds: 0,
        unpaidBreakSeconds: 0,
        breakTotals: {
          paidRestSeconds: 0,
          unpaidMealSeconds: 0,
          onDutyMealSeconds: 0,
          qualifyingUnpaidMealSeconds: 0,
          paidBreakSeconds: 0,
          unpaidBreakSeconds: 0,
          qualifyingUnpaidMealCount: 0,
        },
        policySummary: null,
        workChoice: {
          id: '701',
          shiftId: '501',
          punchId: '601',
          workerAssignmentId: '5',
          assignmentVersion: 2,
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
          recordedAt: '2026-12-05T08:05:00+10:00',
          workDate: '2026-12-05',
          timezone: 'Pacific/Guam',
        },
        punches: [],
        breaks: [],
        exceptions: [],
        recoveries: [],
        activeBreak: null,
      },
    };
    let currentClockState = initialClockState;
    const clockStatus = vi.fn(async () => currentClockState);
    const clockIn = vi.fn(async () => {
      currentClockState = {
        ...initialClockState,
        status: 'working',
        activeShift: clockInResult.shift,
        recentShifts: [clockInResult.shift],
      };
      return clockInResult;
    });
    const api = { clockStatus, clockIn, cutoffNotice: vi.fn().mockResolvedValue(null) } as unknown as EmployeeApi;

    render(
      <MemoryRouter initialEntries={['/clock']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ClockScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );

    const siteSelect = await screen.findByLabelText('Site') as HTMLSelectElement;
    const categorySelect = screen.getByLabelText('Work category') as HTMLSelectElement;
    // No auto-selection policy: starts blank.
    expect(siteSelect.value).toBe('');
    expect(categorySelect.value).toBe('');

    await user.selectOptions(siteSelect, '30');
    await user.selectOptions(categorySelect, '40');
    await user.click(screen.getByRole('button', { name: 'Clock in' }));

    await waitFor(() => {
      expect(clockIn).toHaveBeenCalledWith(
        '1',
        expect.any(String),
        { siteId: '30', workCategoryId: '40', assignmentVersion: 2 },
      );
    });
    expect(await screen.findAllByText('North Yard · Installation')).toHaveLength(2);
    expect(clockStatus).toHaveBeenCalledTimes(2);
  });

  it('surfaces assignment_changed conflict on clock-in and reloads fresh choices', async () => {
    const user = userEvent.setup();
    const clockStatus = vi.fn().mockResolvedValue(makeClockState());
    const clockIn = vi.fn().mockRejectedValue(new EmployeeApiError('assignment_changed', 409));
    const api = { clockStatus, clockIn, cutoffNotice: vi.fn().mockResolvedValue(null) } as unknown as EmployeeApi;

    render(
      <MemoryRouter initialEntries={['/clock']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ClockScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );

    await user.selectOptions(await screen.findByLabelText('Site'), '30');
    await user.selectOptions(screen.getByLabelText('Work category'), '40');
    await user.click(screen.getByRole('button', { name: 'Clock in' }));

    expect(
      await screen.findByText('Your assigned schedule or work choices changed. We refreshed your current choices below.'),
    ).toBeTruthy();
    await waitFor(() => {
      expect(clockStatus).toHaveBeenCalledTimes(2);
    });
  });
});
