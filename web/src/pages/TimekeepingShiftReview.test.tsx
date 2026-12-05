// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import TimekeepingShiftReview from '@/pages/TimekeepingShiftReview';
import {
  timekeepingReviewsApi,
  type TimekeepingReviewWorkspace,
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
    },
  };
});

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
    vi.clearAllMocks();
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

  it('surfaces stale concurrent revision conflict and refreshes without overwriting newer decision', async () => {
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

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([stale]));
    vi.mocked(timekeepingReviewsApi.createDecision).mockRejectedValueOnce(
      new ApiError('This shift was updated by another reviewer.', 409),
    );
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: newer });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/Ana Cruz — Shift #101/)).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Decision reason'), {
      target: { value: 'Stale attempt' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Save decision' }));

    expect(await screen.findByText(/updated by another reviewer/i)).toBeTruthy();
    expect(await screen.findByText(/Approved by Nadia first/)).toBeTruthy();
    expect((screen.getByLabelText('Decision reason') as HTMLTextAreaElement).value).toBe('Stale attempt');
  });

  it('blocks mutations and displays a warning when self-review is blocked', async () => {
    const ownShift = buildShift({ self_review_blocked: true });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([ownShift]));

    render(<TimekeepingShiftReview />);

    expect(await screen.findByText(/Self-review is prohibited/i)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save decision' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Record correction' }) as HTMLButtonElement).disabled).toBe(true);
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
});
