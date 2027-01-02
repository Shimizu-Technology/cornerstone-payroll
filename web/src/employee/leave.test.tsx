// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError, type EmployeeApi } from './api';
import { EmployeeSessionContext, type EmployeeSessionValue } from './contexts';
import { LeaveScreen } from './leave';
import { parseWorkerLeaveState, type WorkerLeaveRequest, type WorkerLeaveState } from './leave-contracts';
import { MyScheduleCard } from './schedule-shifts';

afterEach(() => {
  cleanup();
  Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
  sessionStorage.clear();
});

function makeRequest(overrides: Partial<WorkerLeaveRequest> = {}): WorkerLeaveRequest {
  return {
    id: '71',
    version: 0,
    leaveType: 'vacation',
    leaveTypeLabel: 'Vacation',
    otherDescription: null,
    note: null,
    startDate: '2026-12-21',
    endDate: '2026-12-22',
    partialDay: false,
    startsAt: '2026-12-21T00:00:00+10:00',
    endsAt: '2026-12-23T00:00:00+10:00',
    dayCount: 2,
    status: 'pending',
    statusLabel: 'Waiting for review',
    decisionReason: null,
    decidedAt: null,
    decidedByName: null,
    submittedAt: '2026-12-08T09:00:00+10:00',
    canCancel: true,
    canUndoCancel: false,
    undoCancelUntil: null,
    history: [{ version: 0, eventType: 'submitted', label: 'Requested', toStatus: 'pending', actorLabel: 'You', reason: null, clearedShiftCount: 0, at: '2026-12-08T09:00:00+10:00' }],
    ...overrides,
  };
}

function makeState(requests: WorkerLeaveRequest[]): WorkerLeaveState {
  return {
    today: '2026-12-08',
    maxSpanDays: 31,
    cancellationUndoMinutes: 15,
    leaveTypes: [
      { key: 'vacation', label: 'Vacation', requiresDescription: false },
      { key: 'sick', label: 'Sick', requiresDescription: false },
      { key: 'other', label: 'Other', requiresDescription: true },
    ],
    requests,
  };
}

function makeSession(
  api: EmployeeApi,
  { phoneClock = true, leaveRequests, isViewOnly = false, isFormer = false }: { phoneClock?: boolean; leaveRequests?: boolean; isViewOnly?: boolean; isFormer?: boolean } = {},
): EmployeeSessionValue {
  return {
    api,
    state: {
      status: 'ready',
      link: { id: '1', companyName: 'Harbor Demo Works', subdomainSlug: 'harbor-demo', demo: true, status: 'active', formerAccessUntil: null, latestPayDate: null },
      links: [],
      info: {
        firstName: 'Alex',
        status: 'active',
        formerAccessUntil: null,
        nextPayday: null,
        w2Delivery: null,
        demo: true,
        features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true, withholding: false, w4Drafts: false, phoneClock, leaveRequests: leaveRequests ?? phoneClock },
      },
    },
    isFormer,
    isViewOnly,
    readOnly: isFormer || isViewOnly,
    memory: new Map<string, unknown>(),
    retry: vi.fn(),
    chooseLink: vi.fn(),
    reportError: vi.fn(),
  };
}

function renderLeave(api: Partial<EmployeeApi>, options?: { phoneClock?: boolean; leaveRequests?: boolean; isViewOnly?: boolean; isFormer?: boolean }) {
  return render(
    <MemoryRouter>
      <EmployeeSessionContext.Provider value={makeSession(api as EmployeeApi, options)}>
        <LeaveScreen />
      </EmployeeSessionContext.Provider>
    </MemoryRouter>,
  );
}

describe('Time off', () => {
  it('shows a not-enabled screen and never loads requests for a real company whose phone clock is on', () => {
    const leaveRequests = vi.fn();
    renderLeave({ leaveRequests }, { phoneClock: true, leaveRequests: false });
    expect(screen.getByText('Time off not enabled')).toBeTruthy();
    expect(leaveRequests).not.toHaveBeenCalled();
  });

  it('asks for Other leave only with a description and shows the new request waiting', async () => {
    const scrolled: Element[] = [];
    // jsdom has no layout: record what the screen asks to bring into view.
    Element.prototype.scrollIntoView = function scrollIntoView(this: Element) { scrolled.push(this); };
    const user = userEvent.setup();
    const created = makeRequest({ id: '72', leaveType: 'other', leaveTypeLabel: 'Other', otherDescription: 'Jury duty', startDate: '2026-12-28', endDate: '2026-12-28', dayCount: 1 });
    const requestLeave = vi.fn().mockResolvedValue(created);
    renderLeave({ leaveRequests: vi.fn().mockResolvedValue(makeState([])), requestLeave });

    await screen.findByText('No requests yet');
    await user.selectOptions(screen.getByLabelText('Type of leave'), 'other');
    await user.type(screen.getByLabelText('First day'), '2026-12-28');
    await user.click(screen.getByRole('button', { name: 'Send request' }));
    expect(await screen.findByText('Describe the leave in a few words.')).toBeTruthy();
    expect(requestLeave).not.toHaveBeenCalled();

    await user.type(screen.getByLabelText('Describe the leave'), 'Jury duty');
    await user.click(screen.getByRole('button', { name: 'Send request' }));

    await waitFor(() => expect(requestLeave).toHaveBeenCalledWith('1', expect.objectContaining({
      leaveType: 'other', otherDescription: 'Jury duty', startDate: '2026-12-28', endDate: '2026-12-28', partialDay: false,
    })));
    expect(await screen.findByText('Other: Jury duty')).toBeTruthy();
    expect(screen.getByText('Waiting for review')).toBeTruthy();
    // Says what was sent, with its dates, where the person is looking.
    const sent = screen.getByText(/^Sent: .*Dec 28.* will answer/);
    // Brought into view above the bottom bar and a phone's home-bar inset (round 1, N2).
    const holder = sent.closest('.emp-clear-tabbar');
    expect(holder).toBeTruthy();
    expect(scrolled).toContain(holder);
  });

  it('sends a part-day window in minutes', async () => {
    const user = userEvent.setup();
    const requestLeave = vi.fn().mockResolvedValue(makeRequest({ partialDay: true }));
    renderLeave({ leaveRequests: vi.fn().mockResolvedValue(makeState([])), requestLeave });

    await screen.findByText('No requests yet');
    await user.selectOptions(screen.getByLabelText('Type of leave'), 'sick');
    await user.click(screen.getByLabelText('Part of one day'));
    await user.type(screen.getByLabelText('Day'), '2026-12-31');
    await user.clear(screen.getByLabelText('From'));
    await user.type(screen.getByLabelText('From'), '13:00');
    await user.clear(screen.getByLabelText('Until'));
    await user.type(screen.getByLabelText('Until'), '15:30');
    await user.click(screen.getByRole('button', { name: 'Send request' }));

    await waitFor(() => expect(requestLeave).toHaveBeenCalledWith('1', expect.objectContaining({
      leaveType: 'sick', startDate: '2026-12-31', endDate: '2026-12-31', partialDay: true, startTimeMinutes: 780, endTimeMinutes: 930,
    })));
  });

  it('shows decisions with the decline reason, cancels a waiting request and undoes the cancellation in the same place', async () => {
    const user = userEvent.setup();
    const pending = makeRequest();
    const declined = makeRequest({
      id: '73', leaveTypeLabel: 'Personal', status: 'declined', statusLabel: 'Declined', canCancel: false,
      decisionReason: 'Inventory count that day', decidedByName: 'Rosa Admin',
    });
    const cancelled = { ...pending, version: 1, status: 'cancelled' as const, statusLabel: 'Cancelled', canCancel: false, canUndoCancel: true, undoCancelUntil: '2026-12-08T09:15:00+10:00' };
    const restored = { ...pending, version: 2 };
    const cancelLeave = vi.fn().mockResolvedValue(cancelled);
    const undoCancelLeave = vi.fn().mockResolvedValue(restored);
    renderLeave({ leaveRequests: vi.fn().mockResolvedValue(makeState([pending, declined])), cancelLeave, undoCancelLeave });

    const list = await screen.findByRole('region', { name: 'My requests' });
    expect(within(list).getByText(/Inventory count that day/)).toBeTruthy();
    expect(within(list).getByText('Reason for decline')).toBeTruthy();
    expect(within(list).getAllByRole('button', { name: 'Cancel request' })).toHaveLength(1);

    const cancelButton = within(list).getByRole('button', { name: 'Cancel request' });
    const actionRow = cancelButton.parentElement;
    await user.click(cancelButton);
    await waitFor(() => expect(cancelLeave).toHaveBeenCalledWith('1', '71', 0));
    const undo = await within(list).findByRole('button', { name: 'Undo cancel' });
    // Undo takes the Cancel button's place in the same action row (UI-07).
    expect(undo.parentElement?.className).toBe(actionRow?.className);
    expect(within(list).getByText('Request cancelled. You can undo this for a few minutes.')).toBeTruthy();

    await user.click(undo);
    await waitFor(() => expect(undoCancelLeave).toHaveBeenCalledWith('1', '71', 1));
    expect(await within(list).findByRole('button', { name: 'Cancel request' })).toBeTruthy();
  });

  it('explains an overlapping request without losing the form', async () => {
    const user = userEvent.setup();
    const requestLeave = vi.fn().mockRejectedValue(new EmployeeApiError('leave_overlap', 409));
    renderLeave({ leaveRequests: vi.fn().mockResolvedValue(makeState([])), requestLeave });

    await screen.findByText('No requests yet');
    await user.selectOptions(screen.getByLabelText('Type of leave'), 'vacation');
    await user.type(screen.getByLabelText('First day'), '2026-12-21');
    await user.click(screen.getByRole('button', { name: 'Send request' }));

    expect(await screen.findByText('You already have time off waiting or approved during those days.')).toBeTruthy();
    expect((screen.getByLabelText('First day') as HTMLInputElement).value).toBe('2026-12-21');
  });

  it('hides every write control in a view-only session', async () => {
    renderLeave({ leaveRequests: vi.fn().mockResolvedValue(makeState([makeRequest()])) }, { isViewOnly: true });
    await screen.findByRole('region', { name: 'My requests' });
    expect(screen.queryByRole('button', { name: 'Send request' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Cancel request' })).toBeNull();
  });

  it('keeps history but hides every write control for a former worker', async () => {
    renderLeave({ leaveRequests: vi.fn().mockResolvedValue(makeState([makeRequest()])) }, { isFormer: true });
    await screen.findByRole('region', { name: 'My requests' });
    expect(screen.queryByRole('button', { name: 'Send request' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Cancel request' })).toBeNull();
  });

  it('parses the API shape and drops malformed rows', () => {
    const parsed = parseWorkerLeaveState({
      today: '2026-12-08',
      limits: { max_span_days: 31, cancellation_undo_minutes: 15 },
      leave_types: [{ key: 'vacation', label: 'Vacation', requires_description: false }, { key: 'other', label: 'Other', requires_description: true }],
      requests: [
        {
          id: 5, version: 1, leave_type: 'sick', leave_type_label: 'Sick', start_date: '2026-12-10', end_date: '2026-12-10',
          partial_day: false, starts_at: '2026-12-10T00:00:00+10:00', ends_at: '2026-12-11T00:00:00+10:00', day_count: 1,
          status: 'approved', status_label: 'Approved', decided_by_name: 'Rosa Admin', can_cancel: false,
          history: [{ version: 0, event_type: 'submitted', label: 'Requested', to_status: 'pending', actor_label: 'You', at: '2026-12-08T09:00:00+10:00' }],
        },
        { id: 'x', status: 'approved' },
      ],
    });
    expect(parsed?.leaveTypes.map((type) => type.requiresDescription)).toEqual([false, true]);
    expect(parsed?.requests).toHaveLength(1);
    expect(parsed?.requests[0]).toMatchObject({ id: '5', status: 'approved', decidedByName: 'Rosa Admin', canCancel: false });
    expect(parsed?.requests[0].history[0].actorLabel).toBe('You');
    expect(parseWorkerLeaveState({ requests: [] })).toBeNull();
  });
});

describe('My Schedule with approved leave', () => {
  it('marks approved leave on its days instead of showing them as off', () => {
    render(
      <MyScheduleCard
        loading={false}
        onWeekChange={vi.fn()}
        week={{
          weekStart: '2026-12-13', weekEnd: '2026-12-19', previousWeekStart: '2026-12-06', nextWeekStart: '2026-12-20', today: '2026-12-08',
          days: [
            { date: '2026-12-13', shifts: [], approvedLeave: [] },
            { date: '2026-12-14', shifts: [], approvedLeave: [{ id: '9', leaveTypeLabel: 'Vacation', partialDay: false, startsAt: '2026-12-14T00:00:00+10:00', endsAt: '2026-12-15T00:00:00+10:00' }] },
          ],
        }}
      />,
    );
    expect(screen.getByText('Approved leave · Vacation')).toBeTruthy();
    expect(screen.getAllByText('Off')).toHaveLength(1);
  });
});
