// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import TimekeepingShiftReview from '@/pages/TimekeepingShiftReview';
import { timekeepingPeriodLocksApi } from '@/services/timekeeping-period-locks';
import {
  timekeepingReviewsApi,
  type TimekeepingReviewWorkspace,
  type TimekeepingShiftExceptionItem,
  type TimekeepingShiftReviewItem,
} from '@/services/timekeeping-reviews';

vi.mock('@/services/timekeeping-reviews', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-reviews')>(
    '@/services/timekeeping-reviews',
  );
  return {
    ...actual,
    timekeepingReviewsApi: {
      getWorkspace: vi.fn(),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
      bulkDecide: vi.fn(),
      listBatches: vi.fn(),
      undoBatch: vi.fn(),
    },
  };
});

vi.mock('@/services/timekeeping-period-locks', () => ({
  timekeepingPeriodLocksApi: { list: vi.fn(), lock: vi.fn(), unlock: vi.fn() },
}));

function buildShift(overrides: Partial<TimekeepingShiftReviewItem> = {}): TimekeepingShiftReviewItem {
  return {
    id: '101',
    clock_subject_id: '55',
    employee: { id: 10, full_name: 'Ana Cruz', status: 'active' },
    review_group: { id: 3, name: 'North Operations', code: 'NORTH', status: 'active' },
    status: 'completed',
    entry_source: 'phone',
    self_review_blocked: false,
    current_review_status: 'pending',
    has_exceptions: true,
    original: {
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: '2026-12-05T18:30:00+10:00',
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: '2026-12-05',
      workweek_started_on: '2026-11-29',
      timezone: 'Pacific/Guam',
      worked_seconds: 36000,
      paid_break_seconds: 600,
      unpaid_break_seconds: 1800,
    },
    effective: {
      corrected: false,
      clocked_in_at: '2026-12-05T08:00:00+10:00',
      clocked_out_at: '2026-12-05T18:30:00+10:00',
      clock_in_work_date: '2026-12-05',
      clock_out_work_date: '2026-12-05',
      workweek_started_on: '2026-11-29',
      timezone: 'Pacific/Guam',
      worked_seconds: 36000,
      paid_break_seconds: 600,
      unpaid_break_seconds: 1800,
    },
    compensable_time: {
      known_compensable_worked_seconds: 36000,
      original_worked_seconds: 36000,
      corrected_worked_seconds: null,
      weekly_worked_seconds: 151200,
      weekly_overtime_threshold_seconds: 144000,
      weekly_overtime_seconds: 7200,
      daily_over_8h: true,
      overtime_flagged: true,
      overtime_authorization_status: 'pending',
      compensable_regardless_of_ot_authorization: true,
      notice: 'Known compensable worked time remains distinct from overtime authorization review.',
    },
    pay_policy: {
      workweek: {
        starts_on_weekday: 0,
        timezone: 'Pacific/Guam',
        confirmation_status: 'confirmed',
        workweek_started_on: '2026-11-29',
      },
      work_profile: {
        pay_basis: 'hourly',
        overtime_status: 'nonexempt',
        confirmation_status: 'confirmed',
        standard_weekly_hours: 40,
      },
    },
    policy_summary: {
      meal_waiver_pending_employer_attestation: true,
      split_shift_emergency_pending_approval: false,
    },
    work_choice: null,
    punches: [
      {
        id: '1',
        punch_type: 'clock_in',
        capture_channel: 'phone',
        occurred_at: '2026-12-05T08:00:00+10:00',
        work_date: '2026-12-05',
        timezone: 'Pacific/Guam',
        notes: null,
      },
    ],
    breaks: [],
    exceptions: [
      {
        id: '9',
        exception_type: 'meal_waiver',
        authority_kind: 'worker_report',
        capture_channel: 'phone',
        work_date: '2026-12-05',
        related_shift_id: null,
        worker_consented: true,
        employer_consented: false,
        extraordinary_emergency: false,
        reason: 'Short shift waiver requested',
        evidence_summary: 'Worker signed waiver form',
        recorded_at: '2026-12-05T13:00:00+10:00',
        actor_user_id: 22,
        actor_name: 'Ana Cruz',
      },
    ],
    recovery_events: [],
    corrections: [],
    decisions: [],
    current_decision: null,
    source_revision: {
      shift_id: '101',
      clock_subject_id: '55',
      correction_revision: 0,
      latest_correction_id: null,
      decision_number: 0,
      latest_decision_id: null,
      target_source_revision: null,
      decision_covers_latest_correction: false,
      effective_work_date: '2026-12-05',
      effective_workweek_started_on: '2026-11-29',
      timezone: 'Pacific/Guam',
      revision_token: 's101:c0:d0',
    },
    ...overrides,
  };
}

function buildWorkspace(shifts: TimekeepingShiftReviewItem[]): TimekeepingReviewWorkspace {
  return {
    company_id: 1,
    timezone: 'Pacific/Guam',
    workweek_starts_on_weekday: 0,
    assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
    summary: {
      total_shifts: shifts.length,
      pending_count: shifts.filter((s) => s.current_review_status === 'pending').length,
      approved_count: shifts.filter((s) => s.current_review_status === 'approved').length,
      denied_count: shifts.filter((s) => s.current_review_status === 'denied').length,
      needs_correction_count: shifts.filter((s) => s.current_review_status === 'needs_correction').length,
      exceptions_count: shifts.filter((s) => s.has_exceptions).length,
      overtime_flagged_count: shifts.filter((s) => s.compensable_time.overtime_flagged).length,
    },
    shifts,
  };
}

describe('TimekeepingShiftReview', () => {
  afterEach(() => {
    cleanup();
  });

  beforeEach(() => {
    vi.resetAllMocks();
    vi.mocked(timekeepingReviewsApi.listBatches).mockResolvedValue({ batches: [] });
    // The detail endpoint answers with the shift as the latest queue page lists it, plus its history.
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockImplementation(async (shiftId) => {
      const pages = vi.mocked(timekeepingReviewsApi.getWorkspace).mock.results;
      for (let index = pages.length - 1; index >= 0; index -= 1) {
        const page = await (pages[index].value as Promise<TimekeepingReviewWorkspace> | undefined);
        const found = page?.shifts.find((row) => row.id === String(shiftId));
        if (found) return { shift: { ...found, history: found.history ?? [] }, can_correct_locked_time: page?.can_correct_locked_time === true };
      }
      throw new Error(`Shift ${shiftId} is not in any mocked queue page`);
    });
  });

  it('keeps the latest filtered queue and reaches older shifts through an empty page', async () => {
    const recent = buildShift();
    const older = buildShift({ id: '70', employee: { id: 26, full_name: 'Jo Reyes', status: 'active' } });
    let resolveOldFilter!: (workspace: TimekeepingReviewWorkspace) => void;
    const delayedFilter = new Promise<TimekeepingReviewWorkspace>((resolve) => { resolveOldFilter = resolve; });
    const emptyPage = { ...buildWorkspace([]), pagination: { next_cursor: 'older-cursor' } };
    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([recent]))
      .mockReturnValueOnce(delayedFilter)
      .mockResolvedValueOnce(emptyPage)
      .mockResolvedValueOnce({ ...buildWorkspace([older]), pagination: { next_cursor: null } })
      .mockResolvedValueOnce(emptyPage);

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
    const filter = screen.getByLabelText('Filter by review status');
    fireEvent.change(filter, { target: { value: 'pending' } });
    fireEvent.change(filter, { target: { value: 'approved' } });
    expect(await screen.findByText(/check older shifts/i)).toBeTruthy();
    await act(async () => resolveOldFilter(buildWorkspace([recent])));
    expect(screen.queryByText(/Ana Cruz — Shift #101/)).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Older shifts' }));
    expect(await screen.findByText(/Jo Reyes — Shift #70/)).toBeTruthy();
    expect(timekeepingReviewsApi.getWorkspace).toHaveBeenLastCalledWith(
      expect.objectContaining({ status: 'approved', cursor: 'older-cursor' }),
    );
    fireEvent.click(screen.getByRole('button', { name: 'Newer shifts' }));
    expect(await screen.findByText(/check older shifts/i)).toBeTruthy();
    expect(timekeepingReviewsApi.getWorkspace).toHaveBeenLastCalledWith(
      expect.not.objectContaining({ cursor: expect.any(String) }),
    );
  });

  it('shows original capture evidence and identifies a review-group workweek subtotal', async () => {
    const shift = buildShift();
    shift.compensable_time.weekly_totals_scope = 'review_group_scoped';
    shift.punches[0].notes = 'Worker used a kiosk';
    shift.breaks = [{
      id: '13', break_type: 'meal', status: 'completed', paid: false, qualifying_unpaid_meal: true,
      started_at: '2026-12-05T12:00:00+10:00', ended_at: '2026-12-05T12:30:00+10:00',
      duration_seconds: 1800, notes: 'Fully relieved',
    }];
    shift.recovery_events = [{
      id: '14', recovery_kind: 'missed_clock_out', recovery_source: 'manual_recovery',
      occurred_at: '2026-12-05T18:30:00+10:00', work_date: '2026-12-05',
      reason: 'Confirmed with on-site crew lead', actor_user_id: 45,
    }];
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Review-group workweek subtotal: 42.00 h/)).toBeTruthy();
    expect(screen.getByText(/excludes shifts outside your assigned groups/)).toBeTruthy();
    const reveal = screen.getByText('Original punches, breaks and recovery');
    fireEvent.click(reveal);
    expect(reveal.closest('details')?.open).toBe(true);
    expect(within(screen.getByRole('region', { name: 'Original punches' })).getByText('Worker used a kiosk')).toBeTruthy();
    expect(within(screen.getByRole('region', { name: 'Original breaks' })).getByText(/Qualifying unpaid meal/)).toBeTruthy();
    expect(within(screen.getByRole('region', { name: 'Original recovery events' })).getByText('Confirmed with on-site crew lead')).toBeTruthy();
  });

  it('flags unscheduled work for review in the queue and detail, and marks a Flexible hours worker exempt', async () => {
    const unscheduled = {
      status: 'unscheduled' as const, capture_channel: 'phone' as const, scheduled_shift_id: null, scheduled_starts_at: null,
      scheduled_ends_at: null, early_clock_in_minutes: null, minutes_from_scheduled_start: null,
    };
    const ana = buildShift({ attendance: { ...unscheduled, flexible_hours: false, unscheduled_review_required: true } });
    const jo = buildShift({
      id: '70',
      employee: { id: 26, full_name: 'Jo Reyes', status: 'active' },
      attendance: { ...unscheduled, flexible_hours: true, unscheduled_review_required: false },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([ana, jo]));

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
    const anaRow = screen.getByRole('button', { name: /Ana Cruz/ });
    const joRow = screen.getByRole('button', { name: /Jo Reyes/ });
    expect(within(anaRow).getByText('Unscheduled – needs review')).toBeTruthy();
    expect(within(joRow).getByText('Unscheduled – flexible hours')).toBeTruthy();
    expect(within(joRow).queryByText('Unscheduled – needs review')).toBeNull();

    const detail = screen.getByTestId('shift-attendance');
    expect(within(detail).getByText('Unscheduled – needs review')).toBeTruthy();
    expect(within(detail).getByText(/Confirm this time was approved before approving the shift/)).toBeTruthy();

    fireEvent.click(joRow);
    expect(await screen.findByText(/Jo Reyes — Shift #70/)).toBeTruthy();
    const joDetail = screen.getByTestId('shift-attendance');
    expect(within(joDetail).getByText('Unscheduled – flexible hours')).toBeTruthy();
    expect(within(joDetail).getByText(/Flexible hours, so no schedule review is needed/)).toBeTruthy();
    expect(within(joDetail).queryByText('Unscheduled – needs review')).toBeNull();
  });

  it('shows scheduled attendance as text in the detail', async () => {
    const late = buildShift({
      attendance: {
        status: 'late', capture_channel: 'phone', flexible_hours: false, unscheduled_review_required: false, scheduled_shift_id: '9',
        scheduled_starts_at: '2026-12-05T08:00:00+10:00', scheduled_ends_at: '2026-12-05T16:00:00+10:00', early_clock_in_minutes: 5,
        minutes_from_scheduled_start: 12,
      },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([late]));
    render(<TimekeepingShiftReview />);
    const detail = await screen.findByTestId('shift-attendance');
    expect(within(detail).getByText('Late')).toBeTruthy();
    expect(within(detail).getByText('12 min after the scheduled start')).toBeTruthy();
  });

  it('keeps the newest selection when an older detail request fails late', async () => {
    const first = buildShift();
    const second = buildShift({ id: '102', employee: { id: 12, full_name: 'Ben Santos', status: 'active' } });
    const third = buildShift({ id: '103', employee: { id: 13, full_name: 'Kim Reyes', status: 'active' } });
    let rejectOlderDetail!: (error: Error) => void;
    const olderDetail = new Promise<{ shift: TimekeepingShiftReviewItem }>((_, reject) => {
      rejectOlderDetail = reject;
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([first, second, third]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockReturnValueOnce(olderDetail)
      .mockResolvedValueOnce({ shift: third });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /Ben Santos/ }));
    expect(screen.getByText(/Loading shift evidence/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /Kim Reyes/ }));
    expect(await screen.findByText(/Kim Reyes — Shift #103/)).toBeTruthy();
    await act(async () => rejectOlderDetail(new ApiError('Scope denied for older selection', 403)));
    expect(screen.getByText(/Kim Reyes — Shift #103/)).toBeTruthy();
    expect(screen.queryByText('Scope denied for older selection')).toBeNull();
  });

  it('binds attestation to the reviewed revision and clears the stale submission on conflict', async () => {
    const initial = buildShift();
    const revised = buildShift({
      source_revision: { ...initial.source_revision, revision_token: 's101:c1:d0' },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([initial]))
      .mockResolvedValue(buildWorkspace([revised]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: initial })
      .mockResolvedValue({ shift: revised });
    const attest = vi.mocked(timekeepingReviewsApi.attestException)
      .mockRejectedValueOnce(new ApiError('The shift evidence changed.', 409, undefined, { code: 'stale_review_revision' }))
      .mockResolvedValue({ saved: true });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
    const reason = screen.getByLabelText<HTMLInputElement>('Attestation reason');
    const evidence = screen.getByLabelText('Attestation evidence summary');
    const submit = screen.getByRole<HTMLButtonElement>('button', { name: 'Record employer attestation' });
    fireEvent.change(reason, { target: { value: 'Reviewed earlier workday' } });
    fireEvent.change(evidence, { target: { value: 'Earlier evidence' } });
    fireEvent.click(submit);

    await waitFor(() => expect(submit.disabled).toBe(true));
    expect(await screen.findByText(/Revision token: s101:c1:d0/)).toBeTruthy();
    expect(reason.value).toBe('');
    expect(attest).toHaveBeenNthCalledWith(1, '101', expect.objectContaining({
      expected_revision_token: initial.source_revision.revision_token,
    }));
    fireEvent.click(submit);
    expect(attest).toHaveBeenCalledTimes(1);

    fireEvent.change(reason, { target: { value: 'Reviewed updated workday' } });
    fireEvent.change(evidence, { target: { value: 'Updated evidence' } });
    fireEvent.click(submit);
    expect(await screen.findByText('Recorded employer exception attestation.')).toBeTruthy();
    expect(attest).toHaveBeenNthCalledWith(2, '101', expect.objectContaining({
      expected_revision_token: revised.source_revision.revision_token,
      reason: 'Reviewed updated workday',
    }));
  });

  it('renders assigned shifts, pay-policy facts, and records a decision keeping compensable time distinct from unauthorized OT', async () => {
    const initial = buildShift();
    const decided = buildShift({
      current_review_status: 'approved',
      compensable_time: {
        ...initial.compensable_time,
        overtime_authorization_status: 'denied_unauthorized',
      },
      decisions: [
        {
          id: '501',
          shift_id: '101',
          decision_number: 1,
          supersedes_decision_id: null,
          shift_correction_id: null,
          target_source_revision: 0,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          review_status: 'approved',
          overtime_authorization_status: 'denied_unauthorized',
          compensable_worked_seconds: 36000,
          reason: 'Hours were worked; OT was not pre-approved.',
          decided_at: '2026-12-05T19:00:00+10:00',
          metadata: {},
        },
      ],
      source_revision: {
        ...initial.source_revision,
        decision_number: 1,
        latest_decision_id: '501',
        target_source_revision: 0,
        decision_covers_latest_correction: true,
        revision_token: 's101:c0:d1',
      },
    });
    decided.current_decision = decided.decisions[0];

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([initial]))
      .mockResolvedValueOnce(buildWorkspace([decided]));
    vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
      action: 'decide_shift',
      decision: decided.decisions[0],
      shift: decided,
    });

    render(<TimekeepingShiftReview />);

    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
    expect(screen.getByText(/Known compensable worked: 10\.00 h/)).toBeTruthy();
    expect(screen.getByText(/Known compensable worked time remains distinct from overtime authorization review/)).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Overtime authorization status'), {
      target: { value: 'denied_unauthorized' },
    });
    fireEvent.change(screen.getByLabelText('Decision reason'), {
      target: { value: 'Hours were worked; OT was not pre-approved.' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Save decision' }));

    await waitFor(() => {
      expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledWith(
        '101',
        expect.objectContaining({
          review_status: 'approved',
          overtime_authorization_status: 'denied_unauthorized',
          reason: 'Hours were worked; OT was not pre-approved.',
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: 's101:c0:d0',
        }),
      );
    });

    expect(await screen.findByText(/Decision #1/)).toBeTruthy();
    expect(screen.getByText(/OT unauthorized \(still compensable\)/)).toBeTruthy();
  });

  it('surfaces stale concurrent revision conflict, rehydrates live form, blocks unreviewed resubmit, and requires explicit draft reapply', async () => {
    const stale = buildShift();
    const newer = buildShift({
      current_review_status: 'approved',
      decisions: [
        {
          id: '502',
          shift_id: '101',
          decision_number: 1,
          supersedes_decision_id: null,
          shift_correction_id: null,
          target_source_revision: 0,
          review_group_id: 3,
          actor_user_id: 8,
          actor_name: 'Nadia Lead',
          review_status: 'approved',
          overtime_authorization_status: 'approved',
          compensable_worked_seconds: 36000,
          reason: 'Approved by Nadia first',
          decided_at: '2026-12-05T19:01:00+10:00',
          metadata: {},
        },
      ],
      source_revision: {
        ...stale.source_revision,
        decision_number: 1,
        latest_decision_id: '502',
        target_source_revision: 0,
        decision_covers_latest_correction: true,
        revision_token: 's101:c0:d1',
      },
    });
    newer.current_decision = newer.decisions[0];
    const reapplied = buildShift({
      ...newer,
      current_review_status: 'denied',
      source_revision: {
        ...newer.source_revision,
        decision_number: 2,
        latest_decision_id: '503',
        revision_token: 's101:c0:d2',
      },
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([stale]))
      .mockResolvedValueOnce(buildWorkspace([reapplied]));
    vi.mocked(timekeepingReviewsApi.createDecision)
      .mockRejectedValueOnce(new ApiError('This shift was updated by another reviewer.', 409))
      .mockResolvedValueOnce({
        action: 'decide_shift',
        decision: {
          id: '503',
          shift_id: '101',
          decision_number: 2,
          supersedes_decision_id: '502',
          shift_correction_id: null,
          target_source_revision: 0,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          review_status: 'denied',
          overtime_authorization_status: 'pending',
          compensable_worked_seconds: 36000,
          reason: 'Stale attempt',
          decided_at: '2026-12-05T19:05:00+10:00',
          metadata: {},
        },
        shift: reapplied,
      });
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: stale }).mockResolvedValueOnce({ shift: newer });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Review decision status'), {
      target: { value: 'denied' },
    });
    fireEvent.change(screen.getByLabelText('Decision reason'), {
      target: { value: 'Stale attempt' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Save decision' }));

    expect(await screen.findByText(/updated by another reviewer/i)).toBeTruthy();
    expect(await screen.findByText(/Approved by Nadia first/)).toBeTruthy();

    // Live form is rehydrated from the newer revision; stale text is NOT bound to the new token.
    expect((screen.getByLabelText('Decision reason') as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText('Review decision status') as HTMLSelectElement).value).toBe('approved');
    const saveBtn = screen.getByRole('button', { name: 'Save decision' }) as HTMLButtonElement;
    expect(saveBtn.disabled).toBe(true);

    // Attempting to submit without explicitly reviewing/rebasing must not fire a second POST.
    fireEvent.click(saveBtn);
    expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1);

    // Stale draft is preserved separately and only reapplied after explicit operator action.
    expect(screen.getByText(/Preserved stale decision draft/i)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Reapply decision draft to latest revision' }));
    expect((screen.getByLabelText('Decision reason') as HTMLInputElement).value).toBe('Stale attempt');
    expect((screen.getByLabelText('Review decision status') as HTMLSelectElement).value).toBe('denied');

    fireEvent.click(screen.getByRole('button', { name: 'Save decision' }));
    await waitFor(() => {
      expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(2);
      expect(timekeepingReviewsApi.createDecision).toHaveBeenLastCalledWith(
        '101',
        expect.objectContaining({
          review_status: 'denied',
          reason: 'Stale attempt',
          expected_decision_number: 1,
          expected_revision_token: 's101:c0:d1',
        }),
      );
    });
  });

  it('rehydrates correction form after 409, blocks unreviewed resubmit, and preserves untouched precision on explicit draft reapply', async () => {
    const stale = buildShift();
    const newer = buildShift({
      effective: {
        corrected: true,
        clocked_in_at: '2026-12-05T08:00:37.125000+10:00',
        clocked_out_at: '2026-12-05T18:30:49.500000+10:00',
        clock_in_work_date: '2026-12-05',
        clock_out_work_date: '2026-12-05',
        workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam',
        worked_seconds: 36012,
        paid_break_seconds: 930,
        unpaid_break_seconds: 1845,
      },
      source_revision: {
        ...stale.source_revision,
        correction_revision: 1,
        latest_correction_id: '701',
        revision_token: 's101:c1:d0',
      },
    });
    const saved = buildShift({
      ...newer,
      source_revision: {
        ...newer.source_revision,
        correction_revision: 2,
        latest_correction_id: '702',
        revision_token: 's101:c2:d0',
      },
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([stale]))
      .mockResolvedValueOnce(buildWorkspace([saved]));
    vi.mocked(timekeepingReviewsApi.createCorrection)
      .mockRejectedValueOnce(new ApiError('Shift revision conflict detected.', 409))
      .mockResolvedValueOnce({
        action: 'correct_shift',
        correction: {
          id: '702',
          shift_id: '101',
          revision_number: 2,
          supersedes_correction_id: '701',
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          corrected_clocked_in_at: '2026-12-05T08:00:37.125000+10:00',
          corrected_clocked_out_at: '2026-12-05T18:30:49.500000+10:00',
          corrected_clock_in_work_date: '2026-12-05',
          corrected_clock_out_work_date: '2026-12-05',
          corrected_workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
          corrected_paid_break_seconds: 930,
          corrected_unpaid_break_seconds: 1845,
          corrected_worked_seconds: 36012,
          reason: 'Rebased correction note',
          recorded_at: '2026-12-05T19:10:00+10:00',
          metadata: {},
        },
        shift: saved,
      });
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: stale }).mockResolvedValueOnce({ shift: newer });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Correction reason'), {
      target: { value: 'Rebased correction note' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Record correction' }));

    expect(await screen.findByText(/Preserved stale correction draft/i)).toBeTruthy();
    expect((screen.getByLabelText('Correction reason') as HTMLInputElement).value).toBe('');
    const corrBtn = screen.getByRole('button', { name: 'Record correction' }) as HTMLButtonElement;
    expect(corrBtn.disabled).toBe(true);
    fireEvent.click(corrBtn);
    expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: 'Reapply correction draft to latest revision' }));
    fireEvent.click(screen.getByRole('button', { name: 'Record correction' }));

    await waitFor(() => {
      expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(2);
      expect(timekeepingReviewsApi.createCorrection).toHaveBeenLastCalledWith(
        '101',
        expect.objectContaining({
          corrected_clocked_in_at: '2026-12-05T08:00:37.125000+10:00',
          corrected_clocked_out_at: '2026-12-05T18:30:49.500000+10:00',
          corrected_paid_break_seconds: 930,
          corrected_unpaid_break_seconds: 1845,
          expected_correction_revision: 1,
          expected_revision_token: 's101:c1:d0',
        }),
      );
    });
  });

  it('keeps submission safely blocked when conflict refresh fails and ignores late refresh for a previously selected shift', async () => {
    const shiftA = buildShift({ id: '101', employee: { id: 10, full_name: 'Ana Cruz', status: 'active' } });
    const shiftB = buildShift({
      id: '102',
      employee: { id: 11, full_name: 'Ben Santos', status: 'active' },
      source_revision: {
        ...shiftA.source_revision,
        shift_id: '102',
        revision_token: 's102:c0:d0',
      },
    });

    let resolveLateRefreshA!: (value: { shift: TimekeepingShiftReviewItem }) => void;
    const lateRefreshAPromise = new Promise<{ shift: TimekeepingShiftReviewItem }>((resolve) => {
      resolveLateRefreshA = resolve;
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([shiftA, shiftB]));
    vi.mocked(timekeepingReviewsApi.createDecision)
      .mockRejectedValueOnce(new ApiError('Stale revision on shift 101', 409))
      .mockRejectedValueOnce(new ApiError('Stale revision on shift 102', 409));
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: shiftA })
      .mockReturnValueOnce(lateRefreshAPromise)
      .mockResolvedValueOnce({ shift: shiftB })
      .mockRejectedValueOnce(new ApiError('You are no longer assigned to this review group.', 403));

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();

    // Trigger 409 on Shift 101 while its refresh stays in-flight
    fireEvent.change(screen.getByLabelText('Decision reason'), { target: { value: 'Draft on A' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save decision' }));
    await waitFor(() => expect(timekeepingReviewsApi.getShiftDetail).toHaveBeenCalledTimes(2));

    // Switch to Shift 102 before Shift 101's refresh resolves
    fireEvent.click(screen.getByRole('button', { name: /Ben Santos/ }));
    expect(await screen.findByText(/Ben Santos — Shift #102/)).toBeTruthy();

    // Resolve Shift 101's late refresh — Shift 102's editor must remain active and untouched
    await act(async () => resolveLateRefreshA({ shift: shiftA }));
    expect(screen.getByText(/Ben Santos — Shift #102/)).toBeTruthy();
    expect(screen.queryByText(/Preserved stale decision draft/i)).toBeNull();

    // Now trigger 409 on Shift 102 whose refresh fails with 403 -> submission stays blocked
    fireEvent.change(screen.getByLabelText('Decision reason'), { target: { value: 'Draft on B' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save decision' }));

    expect(await screen.findByText(/no longer assigned to this review group/i)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save decision' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Record correction' })).toBeNull();
  });

  it('derives the other paired shift symmetrically in both split-shift attestation orientations and never offers self', async () => {
    const splitReportAnchoredOnA = {
      id: '901',
      shift_id: '101',
      exception_type: 'split_shift_emergency' as const,
      authority_kind: 'worker_report' as const,
      capture_channel: 'phone' as const,
      work_date: '2026-12-05',
      related_shift_id: '102',
      worker_consented: false,
      employer_consented: false,
      extraordinary_emergency: true,
      reason: 'Typhoon emergency coverage',
      evidence_summary: 'Incident #A-B',
      recorded_at: '2026-12-05T22:00:00+10:00',
      actor_user_id: 22,
      actor_name: 'Ana Cruz',
    };
    const splitReportAnchoredOnB = {
      ...splitReportAnchoredOnA,
      id: '902',
      shift_id: '102',
      related_shift_id: '101',
    };

    const shiftA = buildShift({
      id: '101',
      policy_summary: {
        meal_waiver_pending_employer_attestation: false,
        split_shift_emergency_pending_approval: true,
      },
      exceptions: [splitReportAnchoredOnB],
    });
    const shiftB = buildShift({
      id: '102',
      employee: { id: 10, full_name: 'Ana Cruz (Evening)', status: 'active' },
      policy_summary: {
        meal_waiver_pending_employer_attestation: false,
        split_shift_emergency_pending_approval: true,
      },
      exceptions: [splitReportAnchoredOnA],
      source_revision: {
        ...shiftA.source_revision,
        shift_id: '102',
        revision_token: 's102:c0:d0',
      },
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([shiftA, shiftB]))
      .mockResolvedValueOnce(buildWorkspace([shiftA, shiftB]))
      .mockResolvedValueOnce(buildWorkspace([shiftA, shiftB]));
    vi.mocked(timekeepingReviewsApi.attestException).mockResolvedValue({ saved: true });
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: shiftA })
      .mockResolvedValueOnce({ shift: shiftB })
      .mockResolvedValueOnce({ shift: shiftB });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();

    // Orientation 1: report anchored on 102 (related_shift_id: 101), viewing 101 -> offers 102, never 101!
    expect((screen.getByLabelText('Attestation paired shift ID') as HTMLInputElement).value).toBe('102');
    fireEvent.change(screen.getByLabelText('Attestation reason'), { target: { value: 'Confirmed emergency A->B' } });
    fireEvent.change(screen.getByLabelText('Attestation evidence summary'), { target: { value: 'Log #1' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record employer attestation' }));

    await waitFor(() => {
      expect(timekeepingReviewsApi.attestException).toHaveBeenCalledWith(
        '101',
        expect.objectContaining({
          exception_type: 'split_shift_emergency',
          related_shift_id: '102',
        }),
      );
    });

    // Orientation 2: report anchored on 101 (related_shift_id: 102), viewing 102 -> offers 101, never 102!
    expect(await screen.findByText('Recorded employer exception attestation.')).toBeTruthy();
    fireEvent.click(await screen.findByRole('button', { name: /Ana Cruz \(Evening\)/ }));
    expect(await screen.findByText(/Ana Cruz \(Evening\) — Shift #102/)).toBeTruthy();
    expect((screen.getByLabelText('Attestation paired shift ID') as HTMLInputElement).value).toBe('101');

    fireEvent.change(screen.getByLabelText('Attestation reason'), { target: { value: 'Confirmed emergency B->A' } });
    fireEvent.change(screen.getByLabelText('Attestation evidence summary'), { target: { value: 'Log #2' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record employer attestation' }));

    await waitFor(() => {
      expect(timekeepingReviewsApi.attestException).toHaveBeenLastCalledWith(
        '102',
        expect.objectContaining({
          exception_type: 'split_shift_emergency',
          related_shift_id: '101',
        }),
      );
    });
  });

  it('reads kiosk review exceptions as words and "By: Kiosk (Counter Tablet)", never "User #null"', async () => {
    const kioskReview: TimekeepingShiftExceptionItem = {
      id: '950',
      shift_id: '101',
      exception_type: 'long_break_review',
      authority_kind: 'worker_report',
      capture_channel: 'kiosk',
      work_date: '2026-12-05',
      related_shift_id: null,
      worker_consented: false,
      employer_consented: false,
      extraordinary_emergency: false,
      reason: 'The break was longer than its limit, so it stays paid until a manager checks it.',
      evidence_summary: 'Unpaid meal open 4 h 35 min; limit 1 h 30 min. Worker answer: still on break.',
      recorded_at: '2026-12-05T15:35:00+10:00',
      actor_user_id: null,
      actor_name: null,
      actor_label: 'Kiosk (Counter Tablet)',
    };
    const staleReview: TimekeepingShiftExceptionItem = {
      ...kioskReview,
      id: '951',
      exception_type: 'stale_shift_review',
      reason: 'The worker said they forgot to clock out.',
    };
    const shift = buildShift({ exceptions: [kioskReview, staleReview] });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([shift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });

    render(<TimekeepingShiftReview />);

    expect(await screen.findByText('Long break')).toBeTruthy();
    expect(screen.getByText('Forgotten clock-out')).toBeTruthy();
    expect(screen.getAllByText(/By: Kiosk \(Counter Tablet\)/)).toHaveLength(2);
    expect(screen.queryByText(/User #null/)).toBeNull();
    expect(screen.queryByText(/long_break_review/)).toBeNull();
  });

  it('blocks mutations and displays a warning when self-review is blocked', async () => {
    const ownShift = buildShift({ self_review_blocked: true });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([ownShift]));

    render(<TimekeepingShiftReview />);

    expect(await screen.findByText(/Self-review is prohibited/i)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save decision' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Record correction' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('reviews through the supervisor API, allows bulk approval and batch undo, and never offers period locks or employer attestation to a time supervisor', async () => {
    const shift = buildShift();
    const supervisorApi = {
      getWorkspace: vi.fn().mockResolvedValue(buildWorkspace([shift])),
      getShiftDetail: vi.fn().mockResolvedValue({ shift }),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
      bulkDecide: vi.fn().mockResolvedValue({
        action: 'bulk_decide',
        action_key: 'sup-bulk-1',
        review_status: 'approved',
        summary: { requested: 1, saved: 1, replayed: 0, refused: 0 },
        results: [{ shift_id: '101', outcome: 'saved', decision_number: 1, review_status: 'approved' }],
      }),
      listBatches: vi.fn().mockResolvedValue({
        batches: [
          {
            id: '42',
            action_key: 'sup-bulk-1',
            review_status: 'approved',
            status: 'active',
            reversible: true,
            reason: 'Verified front team shifts',
            actor_user_id: 7,
            actor_name: 'Sam Supervisor',
            actor_role: 'time_supervisor',
            requested_count: 2,
            saved_count: 2,
            refused_count: 0,
            review_group_ids: [3],
            created_at: '2026-12-07T09:00:00+10:00',
            finalized_at: '2026-12-07T09:00:01+10:00',
            undone_at: null,
            undone_by_user_id: null,
            undone_by_name: null,
            undo_reason: null,
            reverted_count: 0,
            preserved_count: 0,
          },
        ],
      }),
      undoBatch: vi.fn().mockResolvedValue({
        action: 'undo_batch',
        already_undone: false,
        batch: {
          id: '42',
          action_key: 'sup-bulk-1',
          review_status: 'approved',
          status: 'undone',
          reversible: false,
          reason: 'Verified front team shifts',
          actor_user_id: 7,
          actor_name: 'Sam Supervisor',
          actor_role: 'time_supervisor',
          requested_count: 2,
          saved_count: 2,
          refused_count: 0,
          review_group_ids: [3],
          created_at: '2026-12-07T09:00:00+10:00',
          finalized_at: '2026-12-07T09:00:01+10:00',
          undone_at: '2026-12-07T09:10:00+10:00',
          undone_by_user_id: 7,
          undone_by_name: 'Sam Supervisor',
          undo_reason: 'Need to recheck meal breaks',
          reverted_count: 1,
          preserved_count: 1,
        },
        summary: { total: 2, reverted: 1, preserved: 1 },
        results: [
          { shift_id: '101', outcome: 'reverted', decision_number: 2, review_status: 'pending' },
          {
            shift_id: '102',
            outcome: 'preserved',
            code: 'newer_decision_exists',
            message: 'Preserved newer decision (#2: denied) by Rita Reviewer.',
          },
        ],
      }),
    };

    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={supervisorApi} />);

    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
    expect(supervisorApi.getWorkspace).toHaveBeenCalled();
    expect(supervisorApi.listBatches).toHaveBeenCalled();
    // Bulk review and reversible batches are enabled for supervisors (p3.09); period locks and attestations stay staff-only.
    expect(screen.getByRole('button', { name: 'Approve selected' })).toBeTruthy();
    expect(await screen.findByText(/Batch #42/)).toBeTruthy();
    expect(screen.queryByText('Locked periods')).toBeNull();
    expect(timekeepingReviewsApi.getWorkspace).not.toHaveBeenCalled();
    expect(screen.queryByText('Employer exception attestation')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Record employer attestation' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Save decision' })).toBeTruthy();

    // Supervisor can undo the batch and see reverted vs preserved results.
    fireEvent.click(screen.getByRole('button', { name: 'Undo batch' }));
    const undoDialog = await screen.findByRole('dialog');
    fireEvent.change(within(undoDialog).getByLabelText('Undo batch reason'), { target: { value: 'Need to recheck meal breaks' } });
    fireEvent.click(within(undoDialog).getByRole('button', { name: 'Confirm undo' }));
    expect(await within(undoDialog).findByText('1 returned to pending, 1 preserved.')).toBeTruthy();
    expect(within(undoDialog).getByText(/Preserved newer decision \(#2: denied\) by Rita Reviewer/)).toBeTruthy();
    expect(supervisorApi.undoBatch).toHaveBeenCalledWith('42', expect.objectContaining({ reason: 'Need to recheck meal breaks' }));
  });

  it('tells a supervisor plainly when team review is switched off', async () => {
    const supervisorApi = {
      getWorkspace: vi.fn().mockRejectedValue(new ApiError('Phone clock is switched off for this company.', 404, undefined, { code: 'module_switched_off' })),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
      bulkDecide: vi.fn(),
      listBatches: vi.fn().mockResolvedValue({ batches: [] }),
      undoBatch: vi.fn(),
    };

    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={supervisorApi} />);

    expect(await screen.findByText('Team time review is not switched on for this company yet.')).toBeTruthy();
  });

  it('shows unauthorized scope message when reviewer is not assigned to any review group', async () => {
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockRejectedValueOnce(
      new ApiError('You are not assigned to any timekeeping review group for this company.', 403),
    );

    render(<TimekeepingShiftReview />);

    expect(await screen.findByText(/not assigned to any timekeeping review group/i)).toBeTruthy();
  });

  it('preserves full sub-minute timestamp and break-second precision when only changing the correction reason or one field', async () => {
    const preciseShift = buildShift({
      effective: {
        corrected: false,
        clocked_in_at: '2026-12-05T08:00:37.125000+10:00',
        clocked_out_at: '2026-12-05T13:30:49.500000+10:00',
        clock_in_work_date: '2026-12-05',
        clock_out_work_date: '2026-12-05',
        workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam',
        worked_seconds: 17967,
        paid_break_seconds: 930,
        unpaid_break_seconds: 1845,
      },
    });
    const correctedShift = buildShift({
      effective: {
        ...preciseShift.effective,
        corrected: true,
      },
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([preciseShift]))
      .mockResolvedValueOnce(buildWorkspace([correctedShift]));
    vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce({
      action: 'correct_shift',
      correction: {
        id: '701',
        shift_id: '101',
        revision_number: 1,
        supersedes_correction_id: null,
        review_group_id: 3,
        actor_user_id: 7,
        actor_name: 'Marco Manager',
        corrected_clocked_in_at: '2026-12-05T08:00:37.125000+10:00',
        corrected_clocked_out_at: '2026-12-05T13:30:49.500000+10:00',
        corrected_clock_in_work_date: '2026-12-05',
        corrected_clock_out_work_date: '2026-12-05',
        corrected_workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam',
        corrected_paid_break_seconds: 930,
        corrected_unpaid_break_seconds: 1845,
        corrected_worked_seconds: 17967,
        reason: 'Documented precision check without altering times',
        recorded_at: '2026-12-05T14:00:00+10:00',
        metadata: {},
      },
      shift: correctedShift,
    });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Correction reason'), {
      target: { value: 'Documented precision check without altering times' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Record correction' }));

    await waitFor(() => {
      expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledWith(
        '101',
        expect.objectContaining({
          corrected_clocked_in_at: '2026-12-05T08:00:37.125000+10:00',
          corrected_clocked_out_at: '2026-12-05T13:30:49.500000+10:00',
          corrected_paid_break_seconds: 930,
          corrected_unpaid_break_seconds: 1845,
          reason: 'Documented precision check without altering times',
        }),
      );
    });
  });
  describe('Real break time correction (long break, spec 8.13)', () => {
    function longBreakShift(
      workerSaidRelieved = false,
      times: { clockIn?: string; clockOut?: string; mealStart?: string; mealEnd?: string } = {},
    ): TimekeepingShiftReviewItem {
      const mealStart = times.mealStart ?? '2026-12-07T23:30:00+10:00';
      const mealEnd = times.mealEnd ?? '2026-12-08T04:05:00+10:00';
      const totals = {
        clocked_in_at: times.clockIn ?? '2026-12-07T21:30:00+10:00',
        clocked_out_at: times.clockOut ?? '2026-12-08T06:00:00+10:00',
        clock_in_work_date: '2026-12-07',
        clock_out_work_date: '2026-12-08',
        workweek_started_on: '2026-12-06',
        timezone: 'Pacific/Guam',
        worked_seconds: 30600,
        paid_break_seconds: 17400,
        unpaid_break_seconds: 0,
      };
      return buildShift({
        original: totals,
        effective: { ...totals, corrected: false, unpaid_meal_intervals: [] },
        policy_summary: {},
        breaks: [
          {
            id: '1', break_type: 'paid_rest', status: 'completed', paid: true, qualifying_unpaid_meal: false,
            started_at: '2026-12-07T22:30:00+10:00', ended_at: '2026-12-07T22:45:00+10:00', duration_seconds: 900, notes: null,
          },
          {
            id: '2', break_type: 'unpaid_meal', status: 'completed', paid: true, qualifying_unpaid_meal: false,
            started_at: mealStart, ended_at: mealEnd, duration_seconds: 16500, notes: null,
          },
        ],
        long_break_corrections: [{
          source_break_id: '2', exception_ids: ['9'], break_type: 'unpaid_meal',
          started_at: mealStart, ended_at: mealEnd,
          duration_seconds: 16500, worker_said_relieved: workerSaidRelieved,
        }],
      });
    }

    function preview() {
      const dl = screen.getByTestId('correction-preview');
      return Object.fromEntries(
        Array.from(dl.querySelectorAll('div')).map((row) => [row.querySelector('dt')?.textContent, row.querySelector('dd')?.textContent]),
      );
    }

    it('prefills the recorded break, previews paid and unpaid time, and sends the interval without totals', async () => {
      const shift = longBreakShift();
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce({
        action: 'correct_shift',
        correction: {
          id: '801', shift_id: '101', revision_number: 1, supersedes_correction_id: null, review_group_id: 3,
          actor_user_id: 7, actor_name: 'Marco Manager',
          corrected_clocked_in_at: shift.effective.clocked_in_at, corrected_clocked_out_at: shift.effective.clocked_out_at as string,
          corrected_clock_in_work_date: '2026-12-07', corrected_clock_out_work_date: '2026-12-08',
          corrected_workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
          corrected_paid_break_seconds: 900, corrected_unpaid_break_seconds: 2700, corrected_worked_seconds: 27900,
          reason: 'Confirmed the real meal', recorded_at: '2026-12-19T18:00:00+10:00', metadata: {},
        },
        shift,
      });

      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();

      const start = screen.getByLabelText(/Real break start/) as HTMLInputElement;
      const end = screen.getByLabelText(/Real break end/) as HTMLInputElement;
      expect(screen.getByRole('group', { name: 'Real break time' })).toBeTruthy();
      // Inputs may drop ':00' seconds when they normalize a datetime-local value.
      expect(start.value).toMatch(/^2026-12-07T23:30(:00)?$/);
      expect(end.value).toMatch(/^2026-12-08T04:05(:00)?$/);
      expect(start.disabled).toBe(true);
      expect(preview()).toEqual({ 'Paid breaks': '4 h 50 min', 'Unpaid meals': '0 min', Worked: '8 h 30 min' });
      const kioskOption = screen.getByRole('option', { name: /said so at the time clock/ }) as HTMLOptionElement;
      expect(kioskOption.disabled).toBe(true);

      fireEvent.click(screen.getByRole('checkbox', { name: /Take the real meal off this meal break/ }));
      expect(start.disabled).toBe(false);
      fireEvent.change(end, { target: { value: '2026-12-08T00:15:00' } });
      expect(preview()).toEqual({ 'Paid breaks': '15 min', 'Unpaid meals': '45 min', Worked: '7 h 45 min' });
      expect((screen.getByLabelText('Unpaid break minutes') as HTMLInputElement).value).toBe('45');
      expect((screen.getByLabelText('Paid break minutes') as HTMLInputElement).value).toBe('15');
      expect((screen.getByLabelText('Paid break minutes') as HTMLInputElement).readOnly).toBe(true);
      expect((screen.getByLabelText('Unpaid break minutes') as HTMLInputElement).readOnly).toBe(true);

      fireEvent.change(screen.getByLabelText('Correction reason'), { target: { value: 'Confirmed the real meal' } });
      fireEvent.click(screen.getByRole('button', { name: 'Record correction' }));

      await waitFor(() => expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1));
      const payload = vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[0][1];
      expect(payload.unpaid_meal_intervals).toEqual([{
        started_at: '2026-12-07T23:30:00+10:00', ended_at: '2026-12-08T00:15:00+10:00', source_break_id: 2, relief_basis: 'confirmed_with_worker',
      }]);
      expect(payload).not.toHaveProperty('corrected_paid_break_seconds');
      expect(payload).not.toHaveProperty('corrected_unpaid_break_seconds');
    });

    async function renderAndEnable(shift: TimekeepingShiftReviewItem) {
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(new ApiError('Stop here.', 422));
      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
      fireEvent.change(screen.getByLabelText('Correction reason'), { target: { value: 'Confirmed the real meal' } });
    }

    async function submittedPayload() {
      fireEvent.click(screen.getByRole('button', { name: 'Record correction' }));
      await waitFor(() => expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1));
      return vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[0][1];
    }

    it('sends the exact microsecond start when only the end is edited, and shows whole seconds', async () => {
      const mealStart = '2026-12-07T23:30:00.412839+10:00';
      await renderAndEnable(longBreakShift(false, { mealStart, mealEnd: '2026-12-08T04:05:00.118204+10:00' }));
      const start = screen.getByLabelText(/Real break start/) as HTMLInputElement;
      expect(start.value).not.toContain('.');

      fireEvent.click(screen.getByRole('checkbox', { name: /Take the real meal off this meal break/ }));
      fireEvent.change(screen.getByLabelText(/Real break end/), { target: { value: '2026-12-08T00:15:00' } });
      expect(screen.getByTestId('real-break-problem-2').textContent).toBe('');

      const payload = await submittedPayload();
      expect(payload.unpaid_meal_intervals).toEqual([{
        started_at: mealStart, ended_at: '2026-12-08T00:15:00+10:00', source_break_id: 2, relief_basis: 'confirmed_with_worker',
      }]);
    });

    it('accepts a Go home break that ends at the microsecond clock-out', async () => {
      const clockOut = '2026-12-08T06:00:00.731455+10:00';
      await renderAndEnable(longBreakShift(false, {
        clockOut, mealStart: '2026-12-07T23:30:00.412839+10:00', mealEnd: clockOut,
      }));
      fireEvent.click(screen.getByRole('checkbox', { name: /Take the real meal off this meal break/ }));
      expect(screen.getByTestId('real-break-problem-2').textContent).toBe('');
      expect((screen.getByRole('button', { name: 'Record correction' }) as HTMLButtonElement).disabled).toBe(false);

      const payload = await submittedPayload();
      expect(payload.corrected_clocked_out_at).toBe(clockOut);
      expect(payload.unpaid_meal_intervals?.[0]).toMatchObject({ started_at: '2026-12-07T23:30:00.412839+10:00', ended_at: clockOut });
    });

    it('leaves saved real breaks out on a revision that only moves the clock-out, so the server carries them forward', async () => {
      const saved = {
        started_at: '2026-12-07T13:30:00.412839Z', ended_at: '2026-12-07T14:15:00Z', duration_seconds: 2699,
        source_break_id: 2, relief_basis: 'confirmed_with_worker' as const,
      };
      const base = longBreakShift(false, { mealStart: '2026-12-07T23:30:00.412839+10:00' });
      const corrected = {
        ...base,
        effective: { ...base.effective, corrected: true, paid_break_seconds: 900, unpaid_break_seconds: 2699, unpaid_meal_intervals: [saved] },
      };
      await renderAndEnable(corrected);
      expect((screen.getByRole('checkbox', { name: /Take the real meal off this meal break/ }) as HTMLInputElement).checked).toBe(true);
      fireEvent.change(screen.getByLabelText('Corrected clock-out'), { target: { value: '2026-12-08T05:30:00' } });

      const payload = await submittedPayload();
      expect(payload.corrected_clocked_out_at).toBe('2026-12-08T05:30:00+10:00');
      expect(payload).not.toHaveProperty('unpaid_meal_intervals');
      expect(payload).not.toHaveProperty('corrected_paid_break_seconds');
      expect(payload).not.toHaveProperty('corrected_unpaid_break_seconds');
    });

    it('offers the kiosk answer only when the worker said they did no work', async () => {
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([longBreakShift(true)]));
      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
      const kioskOption = screen.getByRole('option', { name: 'The worker said so at the time clock' }) as HTMLOptionElement;
      expect(kioskOption.disabled).toBe(false);
      // Named by its visible label, so voice control users can say what they see.
      expect(screen.getByRole('combobox', { name: 'How you know they did no work' })).toBeTruthy();
    });

    it('UI-07: problems and the save result fill reserved space, so the button never moves', async () => {
      const shift = longBreakShift();
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(
        new ApiError('The real meal must fall inside the corrected shift.', 422),
      );

      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
      const button = screen.getByRole('button', { name: 'Record correction' }) as HTMLButtonElement;
      const problemLine = screen.getByTestId('real-break-problem-2');
      const statusLine = screen.getByTestId('correction-status');
      expect(problemLine.textContent).toBe('');
      expect(problemLine.className).toContain('min-h-9');
      expect(statusLine.textContent).toBe('');
      expect(statusLine.className).toContain('min-h-10');
      // The status line sits after the button, so its text can't push the button.
      expect(button.compareDocumentPosition(statusLine) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

      fireEvent.change(screen.getByLabelText('Correction reason'), { target: { value: 'Confirmed the real meal' } });
      fireEvent.click(screen.getByRole('checkbox', { name: /Take the real meal off this meal break/ }));
      fireEvent.change(screen.getByLabelText(/Real break end/), { target: { value: '2026-12-07T23:59:59' } });
      expect(screen.getByTestId('real-break-problem-2')).toBe(problemLine);
      expect(problemLine.textContent).toMatch(/under 30 minutes/);
      expect(button.disabled).toBe(true);

      fireEvent.change(screen.getByLabelText(/Real break end/), { target: { value: '2026-12-08T00:15:00' } });
      expect(problemLine.textContent).toBe('');
      expect(button.disabled).toBe(false);
      fireEvent.click(button);

      await waitFor(() => expect(statusLine.textContent).toBe('The real meal must fall inside the corrected shift.'));
      expect(screen.getByRole('button', { name: 'Record correction' })).toBe(button);
      expect(screen.getAllByText('The real meal must fall inside the corrected shift.')).toHaveLength(1);
      expect(screen.queryByRole('alert')).toBeNull();
    });
  });

  it('renders overtime review applicability without pay basis when mounted for a supervisor', async () => {
    const supervisorShift = buildShift({
      pay_policy: {
        workweek: {
          starts_on_weekday: 0,
          timezone: 'Pacific/Guam',
          confirmation_status: 'confirmed',
          workweek_started_on: '2026-11-29',
        },
        work_profile: {
          overtime_review_applies: true,
          confirmation_status: 'confirmed',
        },
      },
    });
    const exemptSupervisorShift = buildShift({
      id: '102',
      employee: { id: 12, full_name: 'Ben Santos', status: 'active' },
      pay_policy: {
        workweek: {
          starts_on_weekday: 0,
          timezone: 'Pacific/Guam',
          confirmation_status: 'confirmed',
          workweek_started_on: '2026-11-29',
        },
        work_profile: {
          overtime_review_applies: false,
          confirmation_status: 'confirmed',
        },
      },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(
      buildWorkspace([supervisorShift, exemptSupervisorShift]),
    );
    // The selected shift's detail loads on selection (p2.09), so answer by ID.
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockImplementation(async (shiftId) => ({
      shift: String(shiftId) === exemptSupervisorShift.id ? exemptSupervisorShift : supervisorShift,
    }));

    render(<TimekeepingShiftReview audience="supervisor" />);
    expect(await screen.findByText('Overtime review: Applies (confirmed)')).toBeTruthy();
    expect(screen.queryByText(/Work profile:/)).toBeNull();
    expect(screen.queryByText(/OT status:/)).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: /Ben Santos/ }));
    expect(await screen.findByText('Overtime review: Not required (confirmed)')).toBeTruthy();
  });

  describe('stuck time, bulk review and period locks (p2.09)', () => {
    beforeEach(() => {
      vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue({
        timezone: 'Pacific/Guam', can_lock: true, can_unlock: false, can_correct_locked_time: false, locks: [],
      });
    });

    it('filters by flag and sorts oldest first through the queue API', async () => {
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([buildShift()]));
      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();

      fireEvent.change(screen.getByLabelText('Filter by flag'), { target: { value: 'auto_closed' } });
      await waitFor(() => expect(timekeepingReviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ flag: 'auto_closed' })));
      fireEvent.change(screen.getByLabelText('Sort order'), { target: { value: 'oldest' } });
      await waitFor(() => expect(timekeepingReviewsApi.getWorkspace).toHaveBeenLastCalledWith(
        expect.objectContaining({ flag: 'auto_closed', sort: 'oldest' }),
      ));
    });

    it('bulk approves the selected shifts with one reason and lists what happened to each', async () => {
      const first = buildShift({ id: '101' });
      const second = buildShift({
        id: '102',
        employee: { id: 11, full_name: 'Ben Santos', status: 'active' },
        source_revision: { ...buildShift().source_revision, shift_id: '102', revision_token: 's102:c0:d0' },
      });
      const own = buildShift({ id: '103', self_review_blocked: true, employee: { id: 12, full_name: 'Rae Reviewer', status: 'active' } });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([first, second, own]));
      vi.mocked(timekeepingReviewsApi.bulkDecide).mockResolvedValue({
        action: 'bulk_decide', action_key: 'bulk-1', review_status: 'approved',
        summary: { requested: 2, saved: 1, replayed: 0, refused: 1 },
        results: [
          { shift_id: '101', outcome: 'saved', decision_number: 1, review_status: 'approved' },
          { shift_id: '102', outcome: 'refused', code: 'stale_review_revision', message: 'This shift or its review evidence was updated.' },
        ],
      });

      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
      const approve = screen.getByRole('button', { name: 'Approve selected' });
      expect((approve as HTMLButtonElement).disabled).toBe(true);
      expect((screen.getByLabelText('Select Rae Reviewer on 2026-12-05') as HTMLInputElement).disabled).toBe(true);

      fireEvent.click(screen.getByLabelText('Select every eligible shift on this page'));
      expect(screen.getByText('2 selected')).toBeTruthy();
      fireEvent.click(approve);

      const dialog = await screen.findByRole('dialog');
      const submit = within(dialog).getByRole('button', { name: 'Approve 2' });
      expect((submit as HTMLButtonElement).disabled).toBe(true);
      fireEvent.change(within(dialog).getByLabelText('Bulk review reason'), { target: { value: 'Matches the posted schedule' } });
      fireEvent.click(submit);

      expect(await within(dialog).findByText('1 saved, 0 already saved, 1 not saved.')).toBeTruthy();
      expect(within(dialog).getByText('This shift or its review evidence was updated.')).toBeTruthy();
      expect(timekeepingReviewsApi.bulkDecide).toHaveBeenCalledWith(expect.objectContaining({
        review_status: 'approved',
        reason: 'Matches the posted schedule',
        items: [
          { shift_id: '101', expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: 's101:c0:d0' },
          { shift_id: '102', expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: 's102:c0:d0' },
        ],
      }));
    });

    it('shows auto-approved badge and provenance in the queue and shift detail', async () => {
      const autoShift = buildShift({
        id: '109',
        current_review_status: 'approved',
        auto_approved: true,
        has_exceptions: false,
        current_decision: {
          id: '501',
          shift_id: '109',
          decision_number: 1,
          supersedes_decision_id: null,
          shift_correction_id: null,
          target_source_revision: 0,
          review_group_id: 3,
          decision_source: 'auto_approval',
          review_batch_id: null,
          actor_user_id: null,
          actor_name: 'System (auto-approval)',
          review_status: 'approved',
          overtime_authorization_status: 'not_applicable',
          compensable_worked_seconds: 14400,
          reason: 'Automatically approved as an ordinary shift within the 8h limit.',
          decided_at: '2026-12-05T12:00:00+10:00',
          metadata: { decision_source: 'auto_approval', auto_approve_max_minutes: 480 },
        },
        decisions: [
          {
            id: '501',
            shift_id: '109',
            decision_number: 1,
            supersedes_decision_id: null,
            shift_correction_id: null,
            target_source_revision: 0,
            review_group_id: 3,
            decision_source: 'auto_approval',
            review_batch_id: null,
            actor_user_id: null,
            actor_name: 'System (auto-approval)',
            review_status: 'approved',
            overtime_authorization_status: 'not_applicable',
            compensable_worked_seconds: 14400,
            reason: 'Automatically approved as an ordinary shift within the 8h limit.',
            decided_at: '2026-12-05T12:00:00+10:00',
            metadata: { decision_source: 'auto_approval', auto_approve_max_minutes: 480 },
          },
        ],
        history: [
          {
            kind: 'decision',
            occurred_at: '2026-12-05T12:00:00+10:00',
            actor: 'System',
            channel: 'auto_approval',
            reason: 'Automatically approved as an ordinary shift within the 8h limit.',
            summary: 'Decision 1: approved automatically',
          },
        ],
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([autoShift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: autoShift, can_correct_locked_time: false });

      render(<TimekeepingShiftReview />);
      expect(await screen.findAllByText('Auto-approved')).toHaveLength(2);
      expect(screen.getByText(/Approved automatically as an ordinary shift/)).toBeTruthy();
      expect(screen.getByText(/\(auto-approved\)/)).toBeTruthy();
      expect(screen.getByText(/By: System \(auto-approval\)/)).toBeTruthy();
    });

    it('shows a closed-automatically shift with its system history', async () => {
      const shift = buildShift({
        auto_closure: {
          id: '5', author: 'system', prior_status: 'working', threshold_hours: 12, original_clocked_in_at: '2026-12-05T06:00:00+10:00',
          closed_at: '2026-12-05T18:00:00+10:00', detected_at: '2026-12-05T18:05:00+10:00', required_details_missing: true,
          missing_details: ['client', 'category'], period_locked: false, reason: 'Open 12 hours without a clock-out.',
        },
        history: [
          { kind: 'clock_in', occurred_at: '2026-12-05T06:00:00+10:00', actor: 'Ana Cruz', channel: 'phone', reason: null, summary: 'Clock-in' },
          { kind: 'auto_close', occurred_at: '2026-12-05T18:00:00+10:00', actor: 'System', channel: 'system',
            reason: 'Open 12 hours without a clock-out.', summary: 'Closed automatically after 12 hours open' },
        ],
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([{ ...shift, history: undefined }]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift, can_correct_locked_time: false });

      render(<TimekeepingShiftReview />);
      expect(await screen.findByText('Closed automatically by the system')).toBeTruthy();
      expect(screen.getByText(/missing its client and category/)).toBeTruthy();
      expect(screen.getByText(/closed at Dec 5, 6:00\sPM \(Guam time\)/)).toBeTruthy();
      expect(screen.queryByText(/2026-12-05T18:00:00/)).toBeNull();
      const history = await screen.findByRole('list', { name: 'Shift history' });
      expect(within(history).getByText('Closed automatically after 12 hours open')).toBeTruthy();
      expect(within(history).getByText('System', { selector: 'span' })).toBeTruthy();
    });

    it('shows hours alerts, work category segments and the reviewed outcome of an automatic close (p3.02)', async () => {
      const shift = buildShift({
        auto_closure: {
          id: '5', author: 'system', prior_status: 'working', threshold_hours: 12, original_clocked_in_at: '2026-12-05T06:00:00+10:00',
          closed_at: '2026-12-05T18:00:00+10:00', detected_at: '2026-12-05T18:05:00+10:00', required_details_missing: false,
          missing_details: [], period_locked: false, reason: 'Open 12 hours without a clock-out.',
          review_outcome: {
            corrected: true, corrected_clocked_in_at: '2026-12-05T06:00:00+10:00', corrected_clocked_out_at: '2026-12-05T14:00:00+10:00',
            corrected_worked_seconds: 28_800, corrected_by: 'Sam Supervisor', corrected_at: '2026-12-05T19:00:00+10:00', review_status: 'pending',
          },
        },
        hours_alert: {
          work_date: '2026-12-05', workweek_started_on: '2026-11-29', workweek_ends_on: '2026-12-05', triggered: true,
          daily: { threshold_minutes: 480, worked_seconds: 30_600, exceeded: true, scope: 'review_group_scoped' },
          weekly: { threshold_minutes: 2400, worked_seconds: 100_000, exceeded: false, scope: 'complete' },
        },
        work_category: {
          current_work_category: { id: '2', name: 'Prep' },
          switches: [{
            id: '1', sequence_number: 1, from_work_category_name: 'Kitchen', to_work_category_name: 'Prep', switched_at: '2026-12-05T10:00:00+10:00',
            capture_channel: 'manual_recovery', actor_name: 'Rita Reviewer', reason: 'Moved to prep',
          }],
          segments: [
            { work_category_id: '1', work_category_name: 'Kitchen', started_at: '2026-12-05T06:00:00+10:00', ended_at: '2026-12-05T10:00:00+10:00', worked_seconds: 14_400 },
            { work_category_id: '2', work_category_name: 'Prep', started_at: '2026-12-05T10:00:00+10:00', ended_at: '2026-12-05T14:00:00+10:00', worked_seconds: 14_400 },
          ],
          by_category: [],
        },
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift, can_correct_locked_time: false });

      render(<TimekeepingShiftReview />);
      expect(await screen.findByText('Hours alert', { selector: 'p' })).toBeTruthy();
      expect(screen.getAllByText('Hours alert').length).toBeGreaterThan(1);
      expect(screen.getByText('Switched work')).toBeTruthy();
      expect(screen.getByText(/Day \(2026-12-05\): 8\.50 h of 8\.00 h alert — passed/)).toBeTruthy();
      expect(screen.getByText(/doesn't change pay, overtime or the decision/)).toBeTruthy();
      expect(screen.getByText(/Hours shown count only the review groups you are assigned to/)).toBeTruthy();
      expect(screen.getByText('Work categories')).toBeTruthy();
      expect(screen.getAllByText('4.00 h')).toHaveLength(2);
      expect(screen.getByText(/Rita Reviewer recorded the switch to Prep: Moved to prep/)).toBeTruthy();
      expect(screen.getByText('Original clock-in')).toBeTruthy();
      expect(screen.getByText(/Corrected to .*2:00\sPM by Sam Supervisor/)).toBeTruthy();

      fireEvent.change(screen.getByLabelText('Filter by flag'), { target: { value: 'hours_alert' } });
      await waitFor(() => expect(timekeepingReviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ flag: 'hours_alert' })));
    });

    it('shows readable Guam times in correction history instead of raw timestamps', async () => {
      const shift = buildShift({
        history: [{
          kind: 'correction', occurred_at: '2026-12-05T19:00:00+10:00', actor: 'Rita Reviewer', channel: 'review', reason: 'Timesheet',
          summary: 'Correction 1: 2026-12-05T09:00:00.000000+10:00 to 2026-12-05T15:00:00.000000+10:00',
        }],
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));

      render(<TimekeepingShiftReview />);
      const history = await screen.findByRole('list', { name: 'Shift history' });
      expect(within(history).getByText(/Correction 1: Dec 5, 9:00\sAM to Dec 5, 3:00\sPM/)).toBeTruthy();
      expect(within(history).queryByText(/T09:00:00/)).toBeNull();
    });

    it('keeps an automatically closed shift out of bulk selection until it is corrected', async () => {
      const closure: TimekeepingShiftReviewItem['auto_closure'] = {
        id: '5', author: 'system', prior_status: 'working', threshold_hours: 12, original_clocked_in_at: '2026-12-05T06:00:00+10:00',
        closed_at: '2026-12-05T18:00:00+10:00', detected_at: '2026-12-05T18:05:00+10:00', required_details_missing: false,
        missing_details: [], period_locked: false, reason: 'Open 12 hours without a clock-out.',
      };
      const guessed = buildShift({ id: '101', auto_closure: closure });
      const corrected = buildShift({
        id: '102', employee: { id: 11, full_name: 'Ben Santos', status: 'active' }, auto_closure: closure,
        effective: { ...buildShift().effective, corrected: true },
        source_revision: { ...buildShift().source_revision, shift_id: '102', correction_revision: 1, revision_token: 's102:c1:d0' },
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([guessed, corrected]));

      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
      expect((screen.getByLabelText('Select Ana Cruz on 2026-12-05') as HTMLInputElement).disabled).toBe(true);
      expect((screen.getByLabelText('Select Ben Santos on 2026-12-05') as HTMLInputElement).disabled).toBe(false);
      fireEvent.click(screen.getByLabelText('Select every eligible shift on this page'));
      expect(screen.getByText('1 selected')).toBeTruthy();
    });

    it('labels the queue pages by the sort order so Older and Newer never invert', async () => {
      vi.mocked(timekeepingReviewsApi.getWorkspace)
        .mockResolvedValueOnce(buildWorkspace([buildShift()]))
        .mockResolvedValue({ ...buildWorkspace([buildShift()]), pagination: { next_cursor: 'next-page' } });
      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
      fireEvent.change(screen.getByLabelText('Sort order'), { target: { value: 'oldest' } });
      expect(await screen.findByRole('button', { name: 'Newer shifts' })).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Older shifts' })).toBeTruthy();
      expect((screen.getByRole('button', { name: 'Older shifts' }) as HTMLButtonElement).disabled).toBe(true);
      expect((screen.getByRole('button', { name: 'Newer shifts' }) as HTMLButtonElement).disabled).toBe(false);
    });

    it('shows the shift history and the locked-period override on first load without another click', async () => {
      const listed = buildShift({ period_lock: { id: '9', starts_on: '2026-12-01', ends_on: '2026-12-05' } });
      const detailed: TimekeepingShiftReviewItem = {
        ...listed,
        history: [{ kind: 'clock_in', occurred_at: '2026-12-05T08:00:00+10:00', actor: 'Ana Cruz', channel: 'phone', reason: null, summary: 'Clock-in' }],
      };
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue({
        ...buildWorkspace([{ ...listed, history: undefined }]), can_correct_locked_time: true,
      });
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: detailed, can_correct_locked_time: true });

      render(<TimekeepingShiftReview />);
      expect(await screen.findByRole('list', { name: 'Shift history' })).toBeTruthy();
      expect(screen.getByLabelText(/authorized change to locked time/)).toBeTruthy();
      expect(timekeepingReviewsApi.getShiftDetail).toHaveBeenCalledWith('101');
    });

    it('offers the override from the workspace flag even before the detail loads', async () => {
      const listed = buildShift({ period_lock: { id: '9', starts_on: '2026-12-01', ends_on: '2026-12-05' } });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue({ ...buildWorkspace([listed]), can_correct_locked_time: true });
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockReturnValue(new Promise(() => {}));

      render(<TimekeepingShiftReview />);
      expect(await screen.findByLabelText(/authorized change to locked time/)).toBeTruthy();
    });

    it('blocks routine saves in a locked period and sends the acknowledged override for an authorized admin', async () => {
      const shift = buildShift({ period_lock: { id: '9', starts_on: '2026-12-01', ends_on: '2026-12-05' } });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift, can_correct_locked_time: true });
      vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValue({
        action: 'decide_shift',
        decision: { decision_number: 1, review_status: 'approved' } as never,
        shift,
      });

      render(<TimekeepingShiftReview />);
      fireEvent.click(await screen.findByRole('button', { name: /Ana Cruz/ }));
      expect(await screen.findByText(/locked period 2026-12-01 to 2026-12-05/)).toBeTruthy();
      fireEvent.change(screen.getByLabelText('Decision reason'), { target: { value: 'Approved after the timesheet fix' } });
      const save = screen.getByRole('button', { name: 'Save decision' });
      expect((save as HTMLButtonElement).disabled).toBe(true);

      fireEvent.click(screen.getByLabelText(/authorized change to locked time/));
      expect((save as HTMLButtonElement).disabled).toBe(false);
      fireEvent.click(save);
      await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledWith('101', expect.objectContaining({
        locked_period_override: true, reason: 'Approved after the timesheet fix',
      })));
    });

    it('shows a period-locked refusal as an error instead of a stale-edit conflict', async () => {
      const shift = buildShift();
      const lockedNow = { ...shift, period_lock: { id: '9', starts_on: '2026-12-01', ends_on: '2026-12-05' } };
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail)
        .mockResolvedValueOnce({ shift, can_correct_locked_time: true })
        .mockResolvedValue({ shift: lockedNow, can_correct_locked_time: true });
      vi.mocked(timekeepingReviewsApi.createDecision).mockRejectedValue(
        new ApiError('This time is in a locked period.', 409, undefined, { code: 'period_locked' }),
      );

      render(<TimekeepingShiftReview />);
      expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();
      expect(screen.queryByLabelText(/authorized change to locked time/)).toBeNull();
      fireEvent.change(screen.getByLabelText('Decision reason'), { target: { value: 'Fine' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save decision' }));
      expect(await screen.findByText('This time is in a locked period.')).toBeTruthy();
      // The lock that appeared after the queue loaded is picked up, so the override shows without a reload.
      expect(await screen.findByLabelText(/authorized change to locked time/)).toBeTruthy();
      expect((screen.getByLabelText('Decision reason') as HTMLInputElement).value).toBe('Fine');
      expect(screen.queryByText(/Preserved stale decision draft/)).toBeNull();
    });
  });
});

