// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import {
  createTimekeepingLeaveApi,
  timekeepingLeaveApi,
  type LeaveReviewWorkspace,
  type ReviewLeaveRequest,
} from '@/services/timekeeping-leave';
import TimekeepingLeave from './TimekeepingLeave';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

function request(overrides: Partial<ReviewLeaveRequest> = {}): ReviewLeaveRequest {
  return {
    id: 41,
    version: 0,
    leave_type: 'vacation',
    leave_type_label: 'Vacation',
    other_description: null,
    note: 'Family trip',
    start_date: '2026-12-21',
    end_date: '2026-12-22',
    partial_day: false,
    starts_at: '2026-12-21T00:00:00+10:00',
    ends_at: '2026-12-23T00:00:00+10:00',
    day_count: 2,
    status: 'pending',
    status_label: 'Waiting for review',
    decision_reason: null,
    decided_at: null,
    decided_by_name: null,
    submitted_at: '2026-12-08T09:00:00+10:00',
    employee: { id: 55, full_name: 'Ana Cruz' },
    self_review_blocked: false,
    can_decide: true,
    can_change_decision: false,
    can_undo_decision: false,
    undo_decision_until: null,
    schedule_conflicts: [],
    history: [{ version: 0, event_type: 'submitted', label: 'Requested', from_status: null, to_status: 'pending', actor_role: 'worker', actor_label: 'Ana Cruz', reason: null, cleared_shift_count: 0, at: '2026-12-08T09:00:00+10:00' }],
    ...overrides,
  };
}

function workspace(requests: ReviewLeaveRequest[], overrides: Partial<LeaveReviewWorkspace> = {}): LeaveReviewWorkspace {
  return {
    company_id: 7,
    status_filter: 'open',
    supervisor_view: false,
    can_resolve_schedule_conflicts: true,
    undo_minutes: 15,
    leave_types: [],
    server_time: '2026-12-08T10:00:00+10:00',
    requests,
    ...overrides,
  };
}

const conflict = { id: 901, work_date: '2026-12-21', starts_at: '2026-12-21T09:00:00+10:00', ends_at: '2026-12-21T17:00:00+10:00', worked: false };

describe('TimekeepingLeave review', () => {
  it.each(['staff', 'supervisor'] as const)('marks passed days using the Guam date for %s', async (audience) => {
    const past = request({ start_date: '2026-12-07', end_date: '2026-12-07', day_count: 1 });
    const today = request({ id: 42, start_date: '2026-12-08', end_date: '2026-12-08', day_count: 1 });
    vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockResolvedValue(workspace([past, today], {
      server_time: '2026-12-07T14:00:00Z',
    }));
    render(<TimekeepingLeave audience={audience} leaveApi={timekeepingLeaveApi} />);

    expect(await screen.findByText('This day has passed')).toBeTruthy();
    expect(screen.getAllByRole('button', { name: 'Approve' })).toHaveLength(2);
  });
  it('approves a request with no schedule conflict in one tap and shows the result as a toast', async () => {
    const user = userEvent.setup();
    const getWorkspace = vi.spyOn(timekeepingLeaveApi, 'getWorkspace')
      .mockResolvedValueOnce(workspace([request()]))
      .mockResolvedValue(workspace([request({ status: 'approved', status_label: 'Approved', version: 1, can_decide: false, can_change_decision: true, can_undo_decision: true, undo_decision_until: '2026-12-08T10:15:00+10:00' })]));
    const approve = vi.spyOn(timekeepingLeaveApi, 'approve').mockResolvedValue({ leave_request: request() });

    render(<TimekeepingLeave />);
    const card = (await screen.findByText('Ana Cruz')).closest('li') as HTMLElement;
    expect(within(card).getByText('Worker note: Family trip')).toBeTruthy();
    await user.click(within(card).getByRole('button', { name: 'Approve' }));

    await waitFor(() => expect(approve).toHaveBeenCalledWith(41, { expected_version: 0 }));
    expect(await screen.findByText("Approved Ana Cruz's vacation request.")).toBeTruthy();
    expect(getWorkspace).toHaveBeenCalledTimes(2);
    expect(await screen.findByRole('button', { name: /Undo \(until/ })).toBeTruthy();
  });

  it('asks before clearing conflicting shifts and sends exactly those shift IDs', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockResolvedValue(workspace([request({ schedule_conflicts: [conflict] })]));
    const approve = vi.spyOn(timekeepingLeaveApi, 'approve').mockResolvedValue({ leave_request: request() });

    render(<TimekeepingLeave />);
    await screen.findByText('Scheduled during this leave:');
    await user.click(screen.getByRole('button', { name: 'Approve' }));

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/Approving clears this scheduled shift/)).toBeTruthy();
    await user.click(within(dialog).getByRole('button', { name: 'Clear 1 shift and approve' }));
    await waitFor(() => expect(approve).toHaveBeenCalledWith(41, { expected_version: 0, resolve_conflicting_shift_ids: [901] }));
  });

  it('blocks approval in the dialog when a conflicting shift has recorded work or the reviewer cannot change the schedule', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockResolvedValue(
      workspace([request({ schedule_conflicts: [conflict] })], { can_resolve_schedule_conflicts: false, supervisor_view: true }),
    );
    const approve = vi.spyOn(timekeepingLeaveApi, 'approve');

    render(<TimekeepingLeave audience="supervisor" />);
    expect(await screen.findByText(/Another reviewer decides your own requests/)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Approve' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/Ask someone who manages the weekly schedule/)).toBeTruthy();
    expect((within(dialog).getByRole('button', { name: 'Clear 1 shift and approve' }) as HTMLButtonElement).disabled).toBe(true);
    expect(approve).not.toHaveBeenCalled();
  });

  it('closes a stale dialog when the request changed and reloads the filter that is selected now', async () => {
    const user = userEvent.setup();
    const getWorkspace = vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockResolvedValue(workspace([request()]));
    vi.spyOn(timekeepingLeaveApi, 'decline').mockRejectedValue(new ApiError(
      'This request changed since you opened it. Refresh to see its current status.', 409, undefined, { code: 'leave_request_changed' },
    ));

    render(<TimekeepingLeave />);
    await screen.findByText('Ana Cruz');
    await user.click(screen.getByRole('button', { name: 'Waiting' }));
    await waitFor(() => expect(getWorkspace).toHaveBeenLastCalledWith('pending'));
    await user.click(await screen.findByRole('button', { name: 'Decline' }));
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Reason'), 'Inventory count');
    await user.click(within(dialog).getByRole('button', { name: 'Decline request' }));

    expect(await screen.findByText(/This request changed since you opened it/)).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    await waitFor(() => expect(getWorkspace).toHaveBeenLastCalledWith('pending'));
    expect(getWorkspace.mock.calls.filter(([status]) => status === 'open')).toHaveLength(1);
  });

  it('requires a reason to decline and to change a decision', async () => {
    const user = userEvent.setup();
    const approved = request({ id: 42, status: 'approved', status_label: 'Approved', version: 3, can_decide: false, can_change_decision: true });
    vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockResolvedValue(workspace([request(), approved]));
    const decline = vi.spyOn(timekeepingLeaveApi, 'decline').mockResolvedValue({ leave_request: request() });
    const changeDecision = vi.spyOn(timekeepingLeaveApi, 'changeDecision').mockResolvedValue({ leave_request: approved });

    render(<TimekeepingLeave />);
    await screen.findAllByText('Ana Cruz');
    await user.click(screen.getByRole('button', { name: 'Decline' }));
    let dialog = await screen.findByRole('dialog');
    const confirm = within(dialog).getByRole('button', { name: 'Decline request' }) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);
    await user.type(within(dialog).getByLabelText('Reason'), 'Inventory count');
    await user.click(confirm);
    await waitFor(() => expect(decline).toHaveBeenCalledWith(41, { expected_version: 0, reason: 'Inventory count' }));

    await user.click(await screen.findByRole('button', { name: 'Change decision' }));
    dialog = await screen.findByRole('dialog');
    expect(within(dialog).queryByLabelText('Approve')).toBeNull();
    await user.click(within(dialog).getByLabelText('Back to waiting for review'));
    await user.type(within(dialog).getByLabelText('Reason'), 'Reconsider after rush');
    await user.click(within(dialog).getByRole('button', { name: 'Change decision' }));
    await waitFor(() => expect(changeDecision).toHaveBeenCalledWith(42, { expected_version: 3, to_status: 'pending', reason: 'Reconsider after rush' }));
  });

  it('keeps the reviewer from deciding their own request', async () => {
    vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockResolvedValue(workspace([request({ self_review_blocked: true, can_decide: false })]));
    render(<TimekeepingLeave />);
    expect(await screen.findByText('This is your own request. Another reviewer must decide it.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Approve' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Decline' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('shows the server explanation when the schedule changed under the reviewer', async () => {
    const user = userEvent.setup();
    vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockResolvedValue(workspace([request({ schedule_conflicts: [conflict] })]));
    vi.spyOn(timekeepingLeaveApi, 'approve').mockRejectedValue(
      new ApiError('The schedule changed since you reviewed it. Check the conflicting shifts again.', 409, undefined, {
        code: 'leave_schedule_conflict_changed',
        conflicts: [conflict, { ...conflict, id: 902, work_date: '2026-12-22', starts_at: '2026-12-22T09:00:00+10:00', ends_at: '2026-12-22T17:00:00+10:00' }],
      }),
    );

    render(<TimekeepingLeave />);
    await screen.findByText('Scheduled during this leave:');
    await user.click(screen.getByRole('button', { name: 'Approve' }));
    const dialog = await screen.findByRole('dialog');
    await user.click(within(dialog).getByRole('button', { name: 'Clear 1 shift and approve' }));
    expect(await within(dialog).findByText(/The schedule changed since you reviewed it/)).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Clear 2 shifts and approve' })).toBeTruthy();
  });

  it('filters with a scrolling chip row and uses the supervisor API it is given', async () => {
    const user = userEvent.setup();
    const supervisorApi = createTimekeepingLeaveApi('/supervisor');
    const getWorkspace = vi.spyOn(supervisorApi, 'getWorkspace').mockResolvedValue(workspace([], { supervisor_view: true }));

    render(<TimekeepingLeave audience="supervisor" leaveApi={supervisorApi} />);
    expect(await screen.findByText('No requests need attention right now.')).toBeTruthy();
    const nav = screen.getByRole('navigation', { name: 'Leave request filters' });
    expect(nav.hasAttribute('data-scroll-row')).toBe(true);
    await user.click(within(nav).getByRole('button', { name: 'All' }));
    await waitFor(() => expect(getWorkspace).toHaveBeenLastCalledWith('all'));
  });

  it('explains a switched-off Phone clock', async () => {
    vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockRejectedValue(new ApiError('Not found', 404, undefined, { code: 'module_switched_off' }));
    render(<TimekeepingLeave />);
    expect(await screen.findByText(/Leave requests are off for this company/)).toBeTruthy();
  });

  it('shows "Clear N shifts and approve" CTA in the change-decision dialog when switching to approved with conflicts', async () => {
    const user = userEvent.setup();
    const declined = request({
      id: 42, status: 'declined', status_label: 'Declined', version: 2,
      can_decide: false, can_change_decision: true,
      schedule_conflicts: [conflict],
    });
    vi.spyOn(timekeepingLeaveApi, 'getWorkspace').mockResolvedValue(workspace([declined]));
    vi.spyOn(timekeepingLeaveApi, 'changeDecision').mockResolvedValue({ leave_request: declined });

    render(<TimekeepingLeave />);
    await user.click(await screen.findByRole('button', { name: 'Change decision' }));
    const dialog = await screen.findByRole('dialog');
    // Default when changing a declined request is 'approved'; label reflects the conflicts.
    expect(within(dialog).getByRole('button', { name: 'Clear 1 shift and approve' })).toBeTruthy();
    // Switch to 'pending' (no approval, no shift clearing label).
    await user.click(within(dialog).getByLabelText('Back to waiting for review'));
    await user.type(within(dialog).getByLabelText('Reason'), 'Reconsider');
    expect(within(dialog).getByRole('button', { name: 'Change decision' })).toBeTruthy();
  });
});
