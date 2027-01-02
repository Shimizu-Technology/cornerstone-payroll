// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, type EmployeeApi } from './api';
import { ClockScreen } from './clock';
import type { PhoneClockActionResult, PhoneClockState } from './contracts';
import { EmployeeSessionContext, type EmployeeSessionValue } from './contexts';
import { ScheduleHomeCard, ScheduleScreen } from './schedule';
import { ScheduleWindowNote } from './schedule-shifts';
import { parseScheduleWindow, parseWorkerScheduleState, type WorkerScheduledShift, type WorkerScheduleState } from './schedule-contracts';

afterEach(() => {
  cleanup();
  Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
  sessionStorage.clear();
});

function makeScheduleState(overrides: Partial<WorkerScheduleState> = {}): WorkerScheduleState {
  return {
    mySchedule: null,
    upcomingShifts: [],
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
    observedAtMs: Date.now(),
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

function makeSession(api: EmployeeApi, phoneClock = true, leaveRequests = true): EmployeeSessionValue {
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
          leaveRequests,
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

function makeShift(overrides: Partial<WorkerScheduledShift> = {}): WorkerScheduledShift {
  return {
    id: '801',
    workDate: '2026-12-07',
    startsAt: '2026-12-07T09:00:00+10:00',
    endsAt: '2026-12-07T17:00:00+10:00',
    earlyClockInMinutes: 5,
    earliestClockInAt: '2026-12-07T08:55:00+10:00',
    durationSeconds: 28_800,
    crossesMidnight: false,
    state: 'upcoming',
    attendanceStatus: null,
    ...overrides,
  };
}

function weekOf(start: string, shifts: WorkerScheduledShift[]): NonNullable<WorkerScheduleState['mySchedule']> {
  const first = new Date(`${start}T00:00:00Z`);
  const iso = (offset: number) => new Date(first.getTime() + offset * 86_400_000).toISOString().slice(0, 10);
  return {
    weekStart: iso(0),
    weekEnd: iso(6),
    previousWeekStart: iso(-7),
    nextWeekStart: iso(7),
    today: '2026-12-07',
    days: [0, 1, 2, 3, 4, 5, 6].map((offset) => ({ date: iso(offset), shifts: shifts.filter((shift) => shift.workDate === iso(offset)), approvedLeave: [] })),
  };
}

describe('My Schedule and My Upcoming Shifts', () => {
  it('lists upcoming shifts with the clock-in window and moves between Guam weeks', async () => {
    const user = userEvent.setup();
    const monday = makeShift();
    const tuesday = makeShift({ id: '802', workDate: '2026-12-08', startsAt: '2026-12-08T09:00:00+10:00', endsAt: '2026-12-08T17:00:00+10:00', earliestClockInAt: '2026-12-08T08:55:00+10:00' });
    const nextMonday = makeShift({ id: '803', workDate: '2026-12-14', startsAt: '2026-12-14T22:00:00+10:00', endsAt: '2026-12-15T06:00:00+10:00', earliestClockInAt: '2026-12-14T21:55:00+10:00', crossesMidnight: true });
    const thisWeek = makeScheduleState({
      upcomingShifts: [monday, tuesday, nextMonday],
      mySchedule: weekOf('2026-12-06', [{ ...monday, state: 'worked', attendanceStatus: 'late' }, tuesday]),
    });
    const nextWeek = makeScheduleState({ upcomingShifts: [monday, tuesday, nextMonday], mySchedule: weekOf('2026-12-13', [nextMonday]) });
    const schedule = vi.fn().mockImplementation((_linkId: string, opts?: { weekStart?: string }) => (
      Promise.resolve(opts?.weekStart === '2026-12-13' ? nextWeek : thisWeek)
    ));
    const api = { schedule } as unknown as EmployeeApi;

    const { container } = render(
      <MemoryRouter initialEntries={['/schedule']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ScheduleScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );

    expect(await screen.findByText('Your week')).toBeTruthy();
    // The week is listed once, not again as "My upcoming shifts" (round 2).
    expect(screen.queryByText('My upcoming shifts')).toBeNull();
    expect(screen.getByText('Mon, Dec 7')).toBeTruthy();
    expect(screen.getAllByText(/clock in from 8:55 AM/).length).toBeGreaterThan(0);
    expect(screen.getByText('Clocked in late')).toBeTruthy();
    expect(screen.getByText('Dec 6 – Dec 12')).toBeTruthy();
    expect(screen.getAllByText('Off').length).toBe(5);

    const next = screen.getByRole('button', { name: 'Next week' });
    expect(next.className).toContain('emp-btn');
    await user.click(next);
    expect(await screen.findByText('Dec 13 – Dec 19')).toBeTruthy();
    expect(screen.getByText(/10:00 PM – 6:00 AM \(next day\)/)).toBeTruthy();
    expect(schedule).toHaveBeenLastCalledWith('1', { page: 1, weekStart: '2026-12-13' }, expect.anything());
    expect(container.textContent).not.toMatch(/Cornerstone/i);
  });

  it('names the next shift when it is after this week and none are left', async () => {
    const nextMonday = makeShift({ id: '803', workDate: '2026-12-14', startsAt: '2026-12-14T09:00:00+10:00', endsAt: '2026-12-14T17:00:00+10:00' });
    const api = { schedule: vi.fn().mockResolvedValue(makeScheduleState({ upcomingShifts: [nextMonday], mySchedule: weekOf('2026-12-06', []) })) } as unknown as EmployeeApi;
    render(
      <MemoryRouter initialEntries={['/schedule']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ScheduleScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );
    expect((await screen.findByText('Next shift:')).parentElement?.textContent).toBe('Next shift: Monday, Dec 14, 9:00 AM – 5:00 PM');
  });

  it('shows an empty week without inventing shifts', async () => {
    const api = { schedule: vi.fn().mockResolvedValue(makeScheduleState({ mySchedule: weekOf('2026-12-06', []) })) } as unknown as EmployeeApi;
    render(
      <MemoryRouter initialEntries={['/schedule']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ScheduleScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );
    expect(await screen.findByText('Your week')).toBeTruthy();
    expect(screen.getAllByText('Off')).toHaveLength(7);
  });

  it('parses the schedule payload and drops malformed shifts', () => {
    const parsed = parseWorkerScheduleState({
      can_select_work: false,
      upcoming_shifts: [
        { id: '9', work_date: '2026-12-07', starts_at: '2026-12-07T09:00:00+10:00', ends_at: '2026-12-07T17:00:00+10:00',
          earliest_clock_in_at: '2026-12-07T08:55:00+10:00', early_clock_in_minutes: 5, duration_seconds: 28800, state: 'upcoming' },
        { id: 'x', work_date: 'tomorrow' },
      ],
      my_schedule: { week_start: '2026-12-06', week_end: '2026-12-12', previous_week_start: '2026-11-29', next_week_start: '2026-12-13',
        today: '2026-12-07', days: [{ date: '2026-12-06', shifts: [] }] },
    });
    expect(parsed?.upcomingShifts.map((shift) => shift.id)).toEqual(['9']);
    expect(parsed?.mySchedule?.days).toEqual([{ date: '2026-12-06', shifts: [], approvedLeave: [] }]);
    expect(parseScheduleWindow({ state: 'nonsense', message: 'x' })).toBeNull();
    expect(parseScheduleWindow({ state: 'too_early', message: 'Your shift starts at 9:00 AM.', today_shifts: [] })?.state).toBe('too_early');
  });
});

describe('My Schedule week navigation', () => {
  it('keeps the shown week and focus while the next week loads, and offers a way back when a week fails to load', async () => {
    const user = userEvent.setup();
    const thisWeek = makeScheduleState({ upcomingShifts: [makeShift()], mySchedule: weekOf('2026-12-06', [makeShift()]) });
    const nextWeek = makeScheduleState({ upcomingShifts: [makeShift()], mySchedule: weekOf('2026-12-13', []) });
    let resolveNext!: (value: WorkerScheduleState) => void;
    const schedule = vi.fn()
      .mockResolvedValueOnce(thisWeek)
      .mockReturnValueOnce(new Promise<WorkerScheduleState>((resolve) => { resolveNext = resolve; }))
      .mockRejectedValueOnce(new EmployeeApiError('network'))
      .mockResolvedValue(thisWeek);
    const api = { schedule } as unknown as EmployeeApi;

    render(
      <MemoryRouter initialEntries={['/schedule']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ScheduleScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );

    expect(await screen.findByText('Dec 6 – Dec 12')).toBeTruthy();
    const next = screen.getByRole('button', { name: 'Next week' });
    await user.click(next);
    // Still showing this week, with an inline note, and the arrow keeps focus.
    expect(screen.getByText('Dec 6 – Dec 12')).toBeTruthy();
    expect(screen.getByText('Loading that week…')).toBeTruthy();
    expect(screen.getByText('Your week')).toBeTruthy();
    expect(screen.queryByText('Loading your schedule')).toBeNull();
    expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Next week' }));
    expect(screen.getByRole('button', { name: 'Next week' }).getAttribute('aria-disabled')).toBe('true');

    await act(async () => resolveNext(nextWeek));
    expect(await screen.findByText('Dec 13 – Dec 19')).toBeTruthy();
    expect(screen.queryByText('Loading that week…')).toBeNull();

    await user.click(screen.getByRole('button', { name: 'Next week' }));
    expect(await screen.findByText(/We couldn.t load that week/)).toBeTruthy();
    expect(screen.getByText('Dec 13 – Dec 19')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Previous week' }).getAttribute('aria-disabled')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Back to this week' }));
    expect(await screen.findByText('Dec 6 – Dec 12')).toBeTruthy();
    expect(schedule).toHaveBeenLastCalledWith('1', { page: 1, weekStart: undefined }, expect.anything());
  });
});

describe('ScheduleWindowNote', () => {
  it('names the open overnight shift instead of saying no shift is scheduled', () => {
    const overnight = makeShift({ id: '810', workDate: '2026-12-06', startsAt: '2026-12-06T22:00:00+10:00', endsAt: '2026-12-07T06:00:00+10:00', crossesMidnight: true });
    render(<ScheduleWindowNote window={{
      state: 'open', message: 'Your shift runs 10:00 PM to 6:00 AM.', flexibleHours: false,
      todayShifts: [overnight], nextShift: overnight, matchedShift: overnight,
    }} />);
    expect(screen.getByText('Your shift: 10:00 PM – 6:00 AM')).toBeTruthy();
    expect(screen.queryByText('No shift scheduled today')).toBeNull();
  });

  it("shows today's ended shift instead of saying no shift is scheduled", () => {
    render(<ScheduleWindowNote window={{
      state: 'shift_ended', message: 'Your shift ended at 5:00 PM. Ask your manager to record any time you worked after it.', flexibleHours: false,
      todayShifts: [makeShift({ state: 'past' })], nextShift: null, matchedShift: null,
    }} />);
    expect(screen.getByText("Today's shift: 9:00 AM – 5:00 PM")).toBeTruthy();
    expect(screen.queryByText('No shift scheduled today')).toBeNull();
  });

  it('says no shift is scheduled only when there is none', () => {
    render(<ScheduleWindowNote window={{
      state: 'unscheduled', message: 'You have no shift scheduled now.', flexibleHours: true, todayShifts: [], nextShift: null, matchedShift: null,
    }} />);
    expect(screen.getByText('No shift scheduled today')).toBeTruthy();
  });
});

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
    expect(screen.getByText('Site no longer used')).toBeTruthy();
    expect(screen.getByText('Job no longer used')).toBeTruthy();
    expect(screen.getByText('Page 1 of 2 (55 total)')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Older Wharf · Archive Maintenance')).toBeTruthy();
    expect(screen.getByText('Page 2 of 2 (55 total)')).toBeTruthy();
  });

  it('offers Time off only where leave requests are available, never on a real company with the phone clock on', async () => {
    const api = { schedule: vi.fn().mockResolvedValue(makeScheduleState()) } as unknown as EmployeeApi;
    const open = (leaveRequests: boolean) => render(
      <MemoryRouter initialEntries={['/schedule']}>
        <EmployeeSessionContext.Provider value={makeSession(api, true, leaveRequests)}>
          <ScheduleScreen />
          <ScheduleHomeCard />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );
    const demo = open(true);
    expect((await screen.findAllByRole('link', { name: /Time off/ })).length).toBe(2);
    demo.unmount();
    open(false);
    await screen.findAllByRole('link', { name: 'Open schedule' });
    expect(screen.queryByRole('link', { name: /Time off/ })).toBeNull();
    expect(screen.queryByText(/ask for time off/)).toBeNull();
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

describe('ClockScreen schedule window', () => {
  const window = {
    state: 'too_early' as const,
    message: 'Your shift starts at 9:00 AM. You can clock in from 8:55 AM.',
    flexibleHours: false,
    todayShifts: [makeShift()],
    nextShift: makeShift(),
    matchedShift: null,
  };

  it('shows the next shift and the early window before clocking in', async () => {
    const api = { clockStatus: vi.fn().mockResolvedValue(makeClockState({ scheduleWindow: window })), cutoffNotice: vi.fn().mockResolvedValue(null), entryChanges: vi.fn().mockResolvedValue({ shifts: {}, withdrawnEntries: [] }) } as unknown as EmployeeApi;
    render(
      <MemoryRouter initialEntries={['/clock']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ClockScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );
    expect(await screen.findByText('Next shift: Mon, Dec 7, 9:00 AM – 5:00 PM')).toBeTruthy();
    expect(screen.getByText('Your shift starts at 9:00 AM. You can clock in from 8:55 AM.')).toBeTruthy();
  });

  it.each([
    ['clock_in_too_early', 'It is too early to clock in for your shift. Check when you can clock in under your next shift.'],
    ['scheduled_shift_ended', 'Your shift has already ended, so the clock cannot start a new one. Ask your manager to record any time you worked after it.'],
  ] as const)('explains a %s refusal in plain English without starting a shift', async (kind, message) => {
    const user = userEvent.setup();
    const clockStatus = vi.fn().mockResolvedValue(makeClockState({ scheduleWindow: window, workChoices: undefined }));
    const clockIn = vi.fn().mockRejectedValue(new EmployeeApiError(kind, 409));
    const api = { clockStatus, clockIn, cutoffNotice: vi.fn().mockResolvedValue(null), entryChanges: vi.fn().mockResolvedValue({ shifts: {}, withdrawnEntries: [] }) } as unknown as EmployeeApi;
    render(
      <MemoryRouter initialEntries={['/clock']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ClockScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );
    const scrolled: { text: string | null; options: unknown }[] = [];
    Element.prototype.scrollIntoView = function scroll(this: Element, options?: unknown) { scrolled.push({ text: this.textContent, options }); };
    await user.click(await screen.findByRole('button', { name: 'Clock in' }));
    expect(await screen.findByText(message)).toBeTruthy();
    // It shows under the button, below a phone's fold: the page brings it into view.
    expect(scrolled).toContainEqual({ text: message, options: { block: 'nearest' } });
    expect(screen.queryByText('Clock out')).toBeNull();
  });

  it('leaves someone who moved on to another form where they are when a refusal comes late', async () => {
    const user = userEvent.setup();
    let refuse: (error: Error) => void = () => undefined;
    const clockStatus = vi.fn().mockResolvedValue(makeClockState({ scheduleWindow: window, workChoices: undefined }));
    const clockIn = vi.fn().mockReturnValue(new Promise((_, reject) => { refuse = reject; }));
    const api = { clockStatus, clockIn, cutoffNotice: vi.fn().mockResolvedValue(null), entryChanges: vi.fn().mockResolvedValue({ shifts: {}, withdrawnEntries: [] }) } as unknown as EmployeeApi;
    render(
      <MemoryRouter initialEntries={['/clock']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ClockScreen />
          <input aria-label="Another form" />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );
    const scroll = vi.fn();
    await user.click(await screen.findByRole('button', { name: 'Clock in' }));
    await waitFor(() => expect(clockIn).toHaveBeenCalled());
    Element.prototype.scrollIntoView = scroll;
    await user.click(screen.getByLabelText('Another form'));
    refuse(new EmployeeApiError('clock_in_too_early', 409));
    expect(await screen.findByText(/^It is too early to clock in/)).toBeTruthy();
    expect(scroll).not.toHaveBeenCalled();
  });

  it('clears the pending punch on a window refusal, offers no Retry, and uses a fresh key for the next punch', async () => {
    const user = userEvent.setup();
    const clockStatus = vi.fn().mockResolvedValue(makeClockState({ scheduleWindow: window, workChoices: undefined }));
    let storedDuringCall: string | null = null;
    const clockIn = vi.fn().mockImplementation(() => {
      storedDuringCall = sessionStorage.getItem('emp-clock-pending:1');
      return Promise.reject(new EmployeeApiError('clock_in_too_early', 409));
    });
    const api = { clockStatus, clockIn, cutoffNotice: vi.fn().mockResolvedValue(null), entryChanges: vi.fn().mockResolvedValue({ shifts: {}, withdrawnEntries: [] }) } as unknown as EmployeeApi;
    render(
      <MemoryRouter initialEntries={['/clock']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ClockScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );
    await user.click(await screen.findByRole('button', { name: 'Clock in' }));
    expect(await screen.findByText(/too early to clock in/)).toBeTruthy();
    expect(storedDuringCall).toContain('clock_in');
    expect(sessionStorage.getItem('emp-clock-pending:1')).toBeNull();
    expect(screen.queryByRole('button', { name: /Retry/ })).toBeNull();

    await user.click(screen.getByRole('button', { name: 'Clock in' }));
    await waitFor(() => expect(clockIn).toHaveBeenCalledTimes(2));
    expect(clockIn.mock.calls[1][1]).not.toBe(clockIn.mock.calls[0][1]);
  });
});

describe('ClockScreen with work choices', () => {
  it('submits the only site and work category, started picked, with the assignment version to normal clock-in', async () => {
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
    const api = { clockStatus, clockIn, cutoffNotice: vi.fn().mockResolvedValue(null), entryChanges: vi.fn().mockResolvedValue({ shifts: {}, withdrawnEntries: [] }) } as unknown as EmployeeApi;

    render(
      <MemoryRouter initialEntries={['/clock']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ClockScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );

    const siteSelect = await screen.findByLabelText('Site') as HTMLSelectElement;
    // A few categories show as quick-tap chips (AP-3).
    const categoryChip = screen.getByRole('button', { name: 'Installation' });
    // No last-used job yet, but only one site and one category: both start picked (PR-D #14).
    await waitFor(() => expect(siteSelect.value).toBe('30'));
    expect(categoryChip.getAttribute('aria-pressed')).toBe('true');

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
    const api = { clockStatus, clockIn, cutoffNotice: vi.fn().mockResolvedValue(null), entryChanges: vi.fn().mockResolvedValue({ shifts: {}, withdrawnEntries: [] }) } as unknown as EmployeeApi;

    render(
      <MemoryRouter initialEntries={['/clock']}>
        <EmployeeSessionContext.Provider value={makeSession(api)}>
          <ClockScreen />
        </EmployeeSessionContext.Provider>
      </MemoryRouter>,
    );

    // The only site and category start picked (PR-D #14).
    await waitFor(() => expect((screen.getByLabelText('Site') as HTMLSelectElement).value).toBe('30'));
    expect(screen.getByRole('button', { name: 'Installation' }).getAttribute('aria-pressed')).toBe('true');
    await user.click(screen.getByRole('button', { name: 'Clock in' }));

    expect(
      await screen.findByText('Your assigned schedule or work choices changed. We refreshed your current choices below.'),
    ).toBeTruthy();
    await waitFor(() => {
      expect(clockStatus).toHaveBeenCalledTimes(2);
    });
  });
});
