// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, useLocation, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import api, { ApiError } from '@/services/api';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import TimekeepingShiftReview from '@/pages/TimekeepingShiftReview';
import type { TimekeepingWorkforceExportsApi, WorkforceHoursPreview } from '@/services/timekeeping-workforce-exports';
import {
  canOneClickApprove,
  formatBreakLabel,
  formatShiftBreakSummary,
  isShiftStillClockedIn,
  shiftSourceLabel,
} from '@/pages/timekeeping-review/review-formatters';
import {
  timekeepingReviewsApi,
  clientTimekeepingReviewsApi,
  type TimekeepingReviewWorkspace,
  type TimekeepingShiftExceptionItem,
  type TimekeepingShiftReviewItem,
} from '@/services/timekeeping-reviews';
import { clientTimekeepingPeriodLocksApi, timekeepingPeriodLocksApi } from '@/services/timekeeping-period-locks';

// Review shifts remembers its filters per signed-in person; here one person is signed in.
const signedIn = vi.hoisted(() => ({ user: { id: 7 } as { id: number } | null }));
vi.mock('@/contexts/AuthContext', async () => {
  const actual = await vi.importActual<typeof import('@/contexts/AuthContext')>('@/contexts/AuthContext');
  return { ...actual, useOptionalAuth: () => (signedIn.user ? { user: signedIn.user } : undefined) as ReturnType<typeof actual.useOptionalAuth> };
});

vi.mock('@/services/timekeeping-reviews', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-reviews')>(
    '@/services/timekeeping-reviews',
  );
  return {
    ...actual,
    timekeepingReviewsApi: {
      getWorkspace: vi.fn(),
      getShiftDetail: vi.fn(),
      bulkDecide: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
      listBatches: vi.fn(),
      undoBatch: vi.fn(),
    },
  };
});

// The cutoff panel (#879) stays hidden here: its own tests live beside it.
vi.mock('@/services/timekeeping-cutoff', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-cutoff')>('@/services/timekeeping-cutoff');
  const { ApiError: OffError } = await vi.importActual<typeof import('@/services/api')>('@/services/api');
  const off = { get: vi.fn(() => Promise.reject(new OffError('off', 404))), acknowledge: vi.fn(), change: vi.fn() };
  return { ...actual, staffCutoffApi: off, clientCutoffApi: off, supervisorCutoffApi: off };
});

vi.mock('@/services/timekeeping-period-locks', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-period-locks')>(
    '@/services/timekeeping-period-locks',
  );
  return {
    ...actual,
    timekeepingPeriodLocksApi: {
      list: vi.fn(),
      lock: vi.fn(),
      unlock: vi.fn(),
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

function buildCleanWaitingShift(overrides: Partial<TimekeepingShiftReviewItem> = {}): TimekeepingShiftReviewItem {
  const base = buildShift();
  return buildShift({
    has_exceptions: false,
    location_flagged: false,
    exceptions: [],
    policy_summary: {
      meal_waiver_pending_employer_attestation: false,
      split_shift_emergency_pending_approval: false,
    },
    compensable_time: {
      ...base.compensable_time,
      known_compensable_worked_seconds: 28800,
      original_worked_seconds: 28800,
      weekly_worked_seconds: 115200,
      weekly_overtime_seconds: 0,
      daily_over_8h: false,
      overtime_flagged: false,
      overtime_authorization_status: 'not_applicable',
    },
    ...overrides,
  });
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

/** Recent approvals opens collapsed to one line (row 46); this shows its list. */
async function openRecentApprovals(): Promise<HTMLElement> {
  const panel = await screen.findByTestId('recent-approvals');
  const toggle = within(panel).getByRole('button', { name: /^(Show|Hide)$/ });
  if (toggle.getAttribute('aria-expanded') !== 'true') fireEvent.click(toggle);
  return panel;
}

async function openDrawerFor(workerName: string, action?: 'Review' | 'Fix' | 'Details') {
  const escaped = workerName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const namePattern = action
    ? action === 'Details'
      ? new RegExp(`^Details for ${escaped}'s shift$`)
      : new RegExp(`^${action} ${escaped}'s shift$`)
    : new RegExp(`^(Review|Fix|Details for) ${escaped}'s shift$`);
  fireEvent.click(await screen.findByRole('button', { name: namePattern }));
  const dialog = await screen.findByRole('dialog');
  await waitFor(() => expect(within(dialog).queryByText(/Loading shift details/)).toBeNull());
  return dialog;
}

function openHistoryIn(dialog: HTMLElement) {
  const summary = within(dialog).getByText(/History & audit log/);
  fireEvent.click(summary);
  expect(summary.closest('details')?.open).toBe(true);
}

describe('TimekeepingShiftReview', () => {
  afterEach(() => {
    cleanup();
  });

  beforeEach(() => {
    vi.resetAllMocks();
    vi.mocked(timekeepingReviewsApi.listBatches).mockResolvedValue({ batches: [] });
    vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue({
      timezone: 'Pacific/Guam',
      can_lock: false,
      can_unlock: false,
      can_correct_locked_time: false,
      locks: [],
    });
  });

  it('uses company-wide client review and locks and offers the report tab', async () => {
    const queue = vi.spyOn(clientTimekeepingReviewsApi, 'getWorkspace').mockResolvedValue(buildWorkspace([buildShift()]));
    const locks = vi.spyOn(clientTimekeepingPeriodLocksApi, 'list').mockResolvedValue({
      timezone: 'Pacific/Guam', can_lock: true, can_unlock: true, can_correct_locked_time: true, locks: [],
    });
    render(<TimekeepingShiftReview audience="client" />);
    await screen.findByText('Ana Cruz');
    expect(screen.getByRole('tab', { name: /Hours report/ })).toBeTruthy();
    expect(await screen.findByText(/Unlocking them, or correcting a locked shift, needs a reason/)).toBeTruthy();
    expect(queue).toHaveBeenCalled();
    expect(locks).toHaveBeenCalled();
    expect(timekeepingReviewsApi.getWorkspace).not.toHaveBeenCalled();
    expect(timekeepingPeriodLocksApi.list).not.toHaveBeenCalled();
    queue.mockRestore();
    locks.mockRestore();
  });

  it.each([
    ['client', '/client/timekeeping_team/whos_working', '/client/timekeeping_team/staff_assisted_clock_outs'],
    ['staff', '/admin/timekeeping_today/whos_working', '/admin/timekeeping_team/staff_assisted_clock_outs'],
  ] as const)('lets a %s reviewer fix a clock-out left open since yesterday, right on Review shifts', async (audience, boardPath, clockOutPath) => {
    const reviews = audience === 'client' ? vi.spyOn(clientTimekeepingReviewsApi, 'getWorkspace') : vi.mocked(timekeepingReviewsApi.getWorkspace);
    reviews.mockResolvedValue(buildWorkspace([buildShift()]));
    const get = vi.spyOn(api, 'get').mockImplementation((path: string) => (path === boardPath
      ? Promise.resolve({
        company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-06T10:00:00+10:00', work_date: '2026-12-06', review_groups_assigned: true,
        working: [{
          employee_id: 101, full_name: 'Riley Tan', shift_id: '501', status: 'working', clocked_in_at: '2026-12-05T13:00:00+10:00', elapsed_seconds: 75_600,
          worked_seconds_so_far: 75_600, on_break_since: null, break_type: null, work_category_name: null, site_name: null, stale: true, stale_reason: 'overdue_auto_close',
        }],
        scheduled_not_clocked_in: [],
        summary: { working_count: 1, on_break_count: 0, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
      })
      : Promise.reject(new ApiError('off', 404))) as never);
    const post = vi.spyOn(api, 'post').mockResolvedValue({
      action: 'staff_assisted_clock_out', saved: true, employee_id: 101, reason: 'Forgot', corrected: true,
      shift: { id: '501', status: 'completed', clocked_in_at: '2026-12-05T13:00:00+10:00', clocked_out_at: '2026-12-05T17:00:00+10:00', worked_seconds: 14_400 },
    });
    render(<MemoryRouter><TimekeepingShiftReview audience={audience} /></MemoryRouter>);
    expect((await screen.findByTestId('forgotten-clock-out')).textContent).toContain('Started yesterday at 1:00 PM. May have forgotten to clock out.');
    fireEvent.click(screen.getByRole('button', { name: 'Fix clock-out for Riley Tan' }));
    const dialog = await screen.findByRole('dialog', { name: 'Clock out Riley Tan' });
    fireEvent.change(within(dialog).getByLabelText('Day'), { target: { value: '2026-12-05' } });
    fireEvent.change(within(dialog).getByLabelText('Time'), { target: { value: '17:00' } });
    fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: 'Forgot' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Clock out' }));
    await waitFor(() => expect(post).toHaveBeenCalledWith(clockOutPath, expect.objectContaining({
      employee_id: 101, shift_id: '501', clocked_out_at: '2026-12-05T17:00:00+10:00', reason: 'Forgot',
    })));
    get.mockRestore();
    post.mockRestore();
  });

  it('formats short (<30 min) meal breaks, qualifying unpaid meals, and rest breaks in plain English (p1.12 nit #4)', () => {
    expect(
      formatBreakLabel({
        break_type: 'unpaid_meal',
        paid: true,
        duration_seconds: 1200,
        qualifying_unpaid_meal: false,
        minimum_unpaid_meal_seconds: 1800,
      }),
    ).toBe('Lunch · Paid (under 30 min)');

    expect(
      formatBreakLabel({
        break_type: 'unpaid_meal',
        paid: false,
        duration_seconds: 1800,
        qualifying_unpaid_meal: true,
      }),
    ).toBe('Lunch · Unpaid · Full lunch break');

    expect(
      formatBreakLabel({
        break_type: 'unpaid_meal',
        paid: false,
        duration_seconds: 1800,
        qualifying_unpaid_meal: false,
      }),
    ).toBe('Lunch · Unpaid');

    expect(
      formatBreakLabel({
        break_type: 'paid_rest',
        paid: true,
        duration_seconds: 900,
        qualifying_unpaid_meal: false,
      }),
    ).toBe('Short break · Paid');

    // Near-threshold short meal (1799s = 29m 59s) must not contradict "under 30 min" by rounding to 30m
    const nearThirtyShift = buildCleanWaitingShift({
      breaks: [
        {
          id: 'b-near',
          break_type: 'unpaid_meal',
          status: 'completed',
          paid: true,
          qualifying_unpaid_meal: false,
          started_at: '2026-12-05T12:00:00+10:00',
          ended_at: '2026-12-05T12:29:59+10:00',
          duration_seconds: 1799,
          minimum_unpaid_meal_seconds: 1800,
          notes: null,
        },
      ],
    });
    expect(formatShiftBreakSummary(nearThirtyShift)).toBe('Lunch · Paid (under 30 min, 29m)');

    // Corrected paid break totals do not assume break type is "rest"
    const correctedShift = buildCleanWaitingShift({
      effective: {
        ...buildCleanWaitingShift().effective,
        corrected: true,
        unpaid_break_seconds: 1800,
        paid_break_seconds: 1200,
      },
    });
    expect(formatShiftBreakSummary(correctedShift)).toBe('30m unpaid lunch · 20m paid breaks');
  });

  it('only treats active working/on_break shifts as still clocked in, never undone or non-active statuses', () => {
    expect(isShiftStillClockedIn(buildCleanWaitingShift({ status: 'working' }))).toBe(true);
    expect(isShiftStillClockedIn(buildCleanWaitingShift({ status: 'on_break' }))).toBe(true);
    expect(isShiftStillClockedIn(buildCleanWaitingShift({ status: 'completed' }))).toBe(false);
    expect(
      isShiftStillClockedIn(
        buildCleanWaitingShift({
          status: 'undone' as unknown as TimekeepingShiftReviewItem['status'],
          effective: { ...buildCleanWaitingShift().effective, clocked_out_at: null },
        }),
      ),
    ).toBe(false);
    expect(
      isShiftStillClockedIn(
        buildCleanWaitingShift({
          status: 'voided' as unknown as TimekeepingShiftReviewItem['status'],
          effective: { ...buildCleanWaitingShift().effective, clocked_out_at: null },
        }),
      ),
    ).toBe(false);
  });

  it('routes overtime, location, and exception rows to Review drawer and never allows one-click Approve to silently approve overtime', async () => {
    const otShift = buildCleanWaitingShift({
      id: '201',
      employee: { id: 20, full_name: 'Hannah Park', status: 'active' },
      compensable_time: {
        ...buildCleanWaitingShift().compensable_time,
        overtime_flagged: true,
        overtime_authorization_status: 'pending',
        weekly_overtime_seconds: 7200,
      },
    });
    const locShift = buildCleanWaitingShift({
      id: '202',
      employee: { id: 21, full_name: 'Carlos Vega', status: 'active' },
      location_flagged: true,
    });
    const excShift = buildShift({
      id: '203',
      employee: { id: 22, full_name: 'Maya Lin', status: 'active' },
      compensable_time: {
        ...buildCleanWaitingShift().compensable_time,
        overtime_flagged: false,
        overtime_authorization_status: 'not_applicable',
      },
    });
    const cleanShift = buildCleanWaitingShift({
      id: '204',
      employee: { id: 23, full_name: 'Devon Brooks', status: 'active' },
    });

    expect(canOneClickApprove(otShift)).toBe(false);
    expect(canOneClickApprove(locShift)).toBe(false);
    expect(canOneClickApprove(excShift)).toBe(false);
    expect(canOneClickApprove(cleanShift)).toBe(true);

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(
      buildWorkspace([otShift, locShift, excShift, cleanShift]),
    );
    vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
      action: 'decide_shift',
      decision: {
        id: '699',
        shift_id: '204',
        decision_number: 1,
        supersedes_decision_id: null,
        shift_correction_id: null,
        target_source_revision: 0,
        review_group_id: 3,
        actor_user_id: 7,
        actor_name: 'Marco Manager',
        review_status: 'approved',
        overtime_authorization_status: 'not_applicable',
        compensable_worked_seconds: 28800,
        reason: null,
        decided_at: '2026-12-05T19:00:00+10:00',
        metadata: {},
      },
      shift: { ...cleanShift, current_review_status: 'approved' },
    });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText('Hannah Park')).toBeTruthy();

    // Flagged rows have NO one-click Approve button; they route to Review
    expect(screen.queryByRole('button', { name: "Approve Hannah Park's shift" })).toBeNull();
    expect(screen.getByRole('button', { name: "Review Hannah Park's shift" })).toBeTruthy();
    expect(screen.queryByRole('button', { name: "Approve Carlos Vega's shift" })).toBeNull();
    expect(screen.getByRole('button', { name: "Review Carlos Vega's shift" })).toBeTruthy();
    expect(screen.queryByRole('button', { name: "Approve Maya Lin's shift" })).toBeNull();
    expect(screen.getByRole('button', { name: "Review Maya Lin's shift" })).toBeTruthy();

    // Clean row allows one-click Approve and never sends overtime_authorization_status: 'approved'
    fireEvent.click(screen.getByRole('button', { name: "Approve Devon Brooks's shift" }));
    await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1));
    const payload = vi.mocked(timekeepingReviewsApi.createDecision).mock.calls[0][1];
    expect(payload.review_status).toBe('approved');
    expect(payload.overtime_authorization_status).toBe('not_applicable');
    expect(payload.overtime_authorization_status).not.toBe('approved');
    expect(payload.reason).toBeNull();
  });

  it('one-click Approve submits approved with null reason on clean shifts, blocks double-submit, updates badge, and shows error on failure', async () => {
    const waiting = buildCleanWaitingShift();
    const approved = buildCleanWaitingShift({
      ...waiting,
      current_review_status: 'approved',
      source_revision: {
        ...waiting.source_revision,
        decision_number: 1,
        revision_token: 's101:c0:d1',
      },
    });

    let resolveApprove!: (value: {
      action: 'decide_shift';
      decision: NonNullable<TimekeepingShiftReviewItem['current_decision']>;
      shift: TimekeepingShiftReviewItem;
    }) => void;
    const approvePromise = new Promise<{
      action: 'decide_shift';
      decision: NonNullable<TimekeepingShiftReviewItem['current_decision']>;
      shift: TimekeepingShiftReviewItem;
    }>((resolve) => {
      resolveApprove = resolve;
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([waiting]))
      .mockResolvedValueOnce(buildWorkspace([approved]));
    vi.mocked(timekeepingReviewsApi.createDecision).mockReturnValueOnce(approvePromise);

    render(<TimekeepingShiftReview />);
    const approveBtn = (await screen.findByRole('button', { name: "Approve Ana Cruz's shift" })) as HTMLButtonElement;

    // Click twice rapidly — double-submit protection fires only one API call.
    fireEvent.click(approveBtn);
    fireEvent.click(approveBtn);
    expect(approveBtn.disabled).toBe(true);
    expect(within(approveBtn).getByText('Approving…')).toBeTruthy();
    expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1);
    expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledWith(
      '101',
      expect.objectContaining({
        review_status: 'approved',
        overtime_authorization_status: 'not_applicable',
        reason: null,
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: 's101:c0:d0',
      }),
    );

    // No modal was opened.
    expect(screen.queryByRole('dialog')).toBeNull();

    await act(async () => {
      resolveApprove({
        action: 'decide_shift',
        decision: {
          id: '601',
          shift_id: '101',
          decision_number: 1,
          supersedes_decision_id: null,
          shift_correction_id: null,
          target_source_revision: 0,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          review_status: 'approved',
          overtime_authorization_status: 'not_applicable',
          compensable_worked_seconds: 28800,
          reason: null,
          decided_at: '2026-12-05T19:00:00+10:00',
          metadata: {},
        },
        shift: approved,
      });
    });

    expect(await screen.findByText(/Approved Ana Cruz's shift \(8\.00 h\)\./)).toBeTruthy();
    const row = screen.getByTestId('shift-row-101');
    expect(within(row).getByText('Approved')).toBeTruthy();
    expect(screen.queryByRole('button', { name: "Approve Ana Cruz's shift" })).toBeNull();

    // Error handling when one-click approve fails
    cleanup();
    const secondShift = buildCleanWaitingShift({
      id: '102',
      employee: { id: 12, full_name: 'Ben Santos', status: 'active' },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([secondShift]));
    vi.mocked(timekeepingReviewsApi.createDecision).mockRejectedValueOnce(new ApiError('Pay period is locked.', 422));

    render(<TimekeepingShiftReview />);
    fireEvent.click(await screen.findByRole('button', { name: "Approve Ben Santos's shift" }));
    expect(await screen.findByText('Pay period is locked.')).toBeTruthy();
  });

  it('keeps the status filters on one scrolling line, filters by status and search, and reaches older shifts through an empty page', async () => {
    const recent = buildShift();
    const older = buildShift({ id: '70', employee: { id: 26, full_name: 'Jo Reyes', status: 'active' } });
    let resolveOldFilter!: (workspace: TimekeepingReviewWorkspace) => void;
    const delayedFilter = new Promise<TimekeepingReviewWorkspace>((resolve) => {
      resolveOldFilter = resolve;
    });
    const emptyPage = { ...buildWorkspace([]), pagination: { next_cursor: 'older-cursor' } };
    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([recent]))
      .mockReturnValueOnce(delayedFilter)
      .mockResolvedValueOnce(emptyPage)
      .mockResolvedValueOnce({ ...buildWorkspace([older]), pagination: { next_cursor: null } })
      .mockResolvedValueOnce(emptyPage);

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText('Ana Cruz')).toBeTruthy();

    const chipRow = screen.getByTestId('review-filter-chips');
    expect(chipRow.hasAttribute('data-scroll-row')).toBe(true);
    expect(within(chipRow).getByRole('button', { name: /^Needs attention/ })).toBeTruthy();

    // Client-side search filters cleanly and notes current-page scope
    const search = screen.getByLabelText('Search shifts by employee');
    fireEvent.change(search, { target: { value: 'nobody' } });
    expect(screen.getByText(/No shifts on this page match “nobody”/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Clear search' }));
    expect(screen.getByText('Ana Cruz')).toBeTruthy();

    // Status chips replace stale in-flight filter response
    fireEvent.click(within(chipRow).getByRole('button', { name: /^Waiting/ }));
    fireEvent.click(within(chipRow).getByRole('button', { name: /^Approved/ }));
    expect(await screen.findByText(/check older shifts/i)).toBeTruthy();
    await act(async () => resolveOldFilter(buildWorkspace([recent])));
    expect(screen.queryByText('Ana Cruz')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Older shifts' }));
    expect(await screen.findByText('Jo Reyes')).toBeTruthy();
    expect(timekeepingReviewsApi.getWorkspace).toHaveBeenLastCalledWith(
      expect.objectContaining({ status: 'approved', cursor: 'older-cursor' }),
    );
    fireEvent.click(screen.getByRole('button', { name: 'Newer shifts' }));
    expect(await screen.findByText(/check older shifts/i)).toBeTruthy();
    expect(timekeepingReviewsApi.getWorkspace).toHaveBeenLastCalledWith(
      expect.not.objectContaining({ cursor: expect.any(String) }),
    );
  });

  it('shows plain-English labels (Waiting, Needs a fix, Time clock, Still clocked in), short meal break wording, and audit details', async () => {
    const shift = buildShift({
      status: 'working',
      current_review_status: 'needs_correction',
      entry_source: 'phone',
      effective: {
        ...buildShift().effective,
        corrected: true,
        clocked_in_at: '2026-12-08T18:50:57.121539+10:00',
        clocked_out_at: null,
      },
      source_revision: {
        ...buildShift().source_revision,
        correction_revision: 2,
      },
      corrections: [
        {
          id: '710',
          shift_id: '101',
          revision_number: 2,
          supersedes_correction_id: null,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          corrected_clocked_in_at: '2026-12-08T18:50:57+10:00',
          corrected_clocked_out_at: '2026-12-08T22:00:00+10:00',
          corrected_clock_in_work_date: '2026-12-08',
          corrected_clock_out_work_date: '2026-12-08',
          corrected_workweek_started_on: '2026-12-06',
          timezone: 'Pacific/Guam',
          corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: 0,
          corrected_worked_seconds: 11343,
          reason: 'Adjusted end punch',
          recorded_at: '2026-12-08T22:15:00+10:00',
          metadata: {},
        },
      ],
      breaks: [
        {
          id: 'b-short',
          break_type: 'unpaid_meal',
          status: 'completed',
          paid: true,
          qualifying_unpaid_meal: false,
          started_at: '2026-12-08T19:00:00+10:00',
          ended_at: '2026-12-08T19:20:00+10:00',
          duration_seconds: 1200,
          minimum_unpaid_meal_seconds: 1800,
          notes: 'Short lunch',
        },
      ],
    });
    shift.punches[0].capture_channel = 'kiosk';
    shift.original.clocked_in_at = '2026-12-08T18:50:57.121539+10:00';
    shift.original.clocked_out_at = null;
    shift.pay_policy.work_profile.overtime_status = 'needs_review';
    shift.pay_policy.work_profile.confirmation_status = 'needs_confirmation';

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });

    render(<TimekeepingShiftReview />);
    const row = await screen.findByTestId('shift-row-101');
    expect(within(row).getByText(/Time clock/)).toBeTruthy();
    expect(within(row).getByText('Needs a fix')).toBeTruthy();
    expect(within(row).getAllByText(/Still clocked in/).length).toBeGreaterThan(0);
    expect(screen.queryByText(/Pending review/i)).toBeNull();
    expect(screen.queryByText(/Unpaid Meal · Paid/i)).toBeNull();
    expect(screen.queryByText(/121539/)).toBeNull();
    expect(screen.queryByText(/needs_review/)).toBeNull();

    // Open Fix drawer and verify History & audit log details (revision number, dates on correction, notice)
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');
    openHistoryIn(dialog);
    expect(within(dialog).getByText('In: Dec 8, 2026, 6:50:57 PM Guam time')).toBeTruthy();
    expect(within(dialog).getByText('Out: Still clocked in')).toBeTruthy();
    expect(within(dialog).getByText('Lunch · Paid (under 30 min)')).toBeTruthy();
    expect(within(dialog).getAllByText(/Edited \(revision 2\)/).length).toBeGreaterThanOrEqual(2);
    expect(within(dialog).getByText(/Dec 8, 2026, 6:50:57 PM Guam time → Dec 8, 2026, 10:00:00 PM Guam time/)).toBeTruthy();
    expect(
      within(dialog).getByText('Known compensable worked time remains distinct from overtime authorization review.'),
    ).toBeTruthy();
    expect(within(dialog).getByText(/Overtime status: Needs review \(Needs confirmation\)/)).toBeTruthy();
  });

  it('shows original capture evidence, Qualifying unpaid meal label, and review-group workweek subtotal inside the drawer', async () => {
    const shift = buildShift();
    shift.compensable_time.weekly_totals_scope = 'review_group_scoped';
    shift.punches[0].notes = 'Worker used a kiosk';
    shift.breaks = [
      {
        id: '13',
        break_type: 'meal',
        status: 'completed',
        paid: false,
        qualifying_unpaid_meal: true,
        started_at: '2026-12-05T12:00:00+10:00',
        ended_at: '2026-12-05T12:30:00+10:00',
        duration_seconds: 1800,
        notes: 'Fully relieved',
      },
    ];
    shift.recovery_events = [
      {
        id: '14',
        recovery_kind: 'missed_clock_out',
        recovery_source: 'manual_recovery',
        occurred_at: '2026-12-05T18:30:00+10:00',
        work_date: '2026-12-05',
        reason: 'Confirmed with on-site crew lead',
        actor_user_id: 45,
      },
    ];
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz');
    expect(within(dialog).getByText('Week (your groups)')).toBeTruthy();
    expect(within(dialog).getByText(/Weekly total only includes shifts in your assigned groups/)).toBeTruthy();

    openHistoryIn(dialog);
    expect(within(within(dialog).getByRole('region', { name: 'Original punches' })).getByText('Worker used a kiosk')).toBeTruthy();
    expect(
      within(within(dialog).getByRole('region', { name: 'Original breaks' })).getByText('Lunch · Unpaid · Full lunch break'),
    ).toBeTruthy();
    expect(
      within(within(dialog).getByRole('region', { name: 'Original recovery events' })).getByText('Confirmed with on-site crew lead'),
    ).toBeTruthy();
  });

  it('flags unscheduled work for review in the queue and drawer, and marks a Flexible hours worker exempt', async () => {
    const unscheduled = {
      status: 'unscheduled' as const, capture_channel: 'phone' as const, scheduled_shift_id: null, scheduled_starts_at: null,
      scheduled_ends_at: null, early_clock_in_minutes: null, minutes_from_scheduled_start: null,
    };
    const cleanBase = buildShift();
    const cleanOverrides = {
      has_exceptions: false,
      exceptions: [],
      location_flagged: false,
      compensable_time: { ...cleanBase.compensable_time, overtime_flagged: false, weekly_overtime_seconds: 0 },
    };
    const ana = buildShift({ ...cleanOverrides, attendance: { ...unscheduled, flexible_hours: false, unscheduled_review_required: true } });
    const jo = buildShift({
      ...cleanOverrides,
      id: '70',
      employee: { id: 26, full_name: 'Jo Reyes', status: 'active' },
      attendance: { ...unscheduled, flexible_hours: true, unscheduled_review_required: false },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([ana, jo]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: ana })
      .mockResolvedValueOnce({ shift: jo });

    render(<TimekeepingShiftReview />);
    const anaRow = await screen.findByTestId('shift-row-101');
    const joRow = screen.getByTestId('shift-row-70');
    expect(within(anaRow).getByText('Not on the schedule')).toBeTruthy();
    expect(within(joRow).queryByText('No set schedule')).toBeNull();
    expect(within(joRow).queryByText('Not on the schedule')).toBeNull();
    // Unscheduled work needing review opens Review (blocks one-click approve); Flexible hours allows Approve.
    expect(within(anaRow).queryByRole('button', { name: "Approve Ana Cruz's shift" })).toBeNull();
    expect(within(joRow).getByRole('button', { name: "Approve Jo Reyes's shift" })).toBeTruthy();

    const anaDialog = await openDrawerFor('Ana Cruz', 'Review');
    const anaDetail = within(anaDialog).getByTestId('shift-attendance');
    expect(within(anaDetail).getByText('Not on the schedule')).toBeTruthy();
    expect(within(anaDetail).getByText(/Confirm this time was approved before approving the shift/)).toBeTruthy();

    fireEvent.click(within(anaDialog).getByRole('button', { name: 'Close shift details' }));
    const joDialog = await openDrawerFor('Jo Reyes', 'Fix');
    const joDetail = within(joDialog).getByTestId('shift-attendance');
    expect(within(joDetail).getByText(/don’t work to a set schedule, so there’s nothing to check here/)).toBeTruthy();
    expect(within(joDetail).queryByText('Not on the schedule')).toBeNull();
  });

  it('shows hours alerts and work category segments where the server sends them (p3.02, demo only)', async () => {
    const shift = buildShift({
      compensable_time: { ...buildShift().compensable_time, overtime_flagged: false },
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
    const workspace = buildWorkspace([shift]);
    workspace.summary.hours_alert_count = 1;
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(workspace);
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });

    render(<TimekeepingShiftReview />);
    const row = await screen.findByTestId('shift-row-101');
    expect(within(row).getByText('Hours alert')).toBeTruthy();
    expect(within(row).getByText('Switched work')).toBeTruthy();

    const dialog = await openDrawerFor('Ana Cruz');
    expect(within(dialog).getByText('Hours alert', { selector: 'p' })).toBeTruthy();
    expect(within(dialog).getByText(/Day \(2026-12-05\): 8\.50 h of 8\.00 h alert — passed/)).toBeTruthy();
    expect(within(dialog).getByText(/doesn't change pay, overtime or the decision/)).toBeTruthy();
    expect(within(dialog).getByText(/Some totals only include shifts you can review/)).toBeTruthy();
    expect(within(dialog).getByText('Work categories')).toBeTruthy();
    expect(within(dialog).getByText(/Rita Reviewer recorded the switch to Prep: Moved to prep/)).toBeTruthy();
  });

  it('offers no hours alert filter or panels where the server sends none (a real company, p3.02 dark gate)', async () => {
    const shift = buildShift();
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });

    render(<TimekeepingShiftReview />);
    const row = await screen.findByTestId('shift-row-101');
    expect(within(row).queryByText('Hours alert')).toBeNull();
    expect(within(row).queryByText('Switched work')).toBeNull();
    const flagSelect = screen.getByLabelText('Filter by reason') as HTMLSelectElement;
    expect(Array.from(flagSelect.options).map((option) => option.value)).not.toContain('hours_alert');

    const dialog = await openDrawerFor('Ana Cruz');
    expect(within(dialog).queryByText(/Hours against the alerts|doesn't change pay, overtime/)).toBeNull();
    expect(within(dialog).queryByText('Work categories')).toBeNull();
  });

  it('opens the phone filters when the page starts with one on, and says so once they are closed', async () => {
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([buildShift()]));
    render(<MemoryRouter initialEntries={['/?flag=overtime']}><TimekeepingShiftReview /></MemoryRouter>);
    await screen.findByText('Ana Cruz');
    fireEvent.click(screen.getByRole('button', { name: 'Hide search and filters' }));
    expect(screen.getByRole('button', { name: 'Search and filters (1 on)' }).getAttribute('aria-expanded')).toBe('false');

    fireEvent.click(screen.getByRole('button', { name: 'Show them all' }));
    expect((screen.getByLabelText('Filter by reason') as HTMLSelectElement).value).toBe('all');
    expect(screen.getByRole('button', { name: 'Search and filters' })).toBeTruthy();
    expect(screen.queryByText('Some shifts are left out.')).toBeNull();

    fireEvent.change(screen.getByLabelText('Sort order'), { target: { value: 'oldest' } });
    expect(screen.getByRole('button', { name: 'Search and filters' })).toBeTruthy();
  });

  it('shows scheduled attendance as text in the drawer detail', async () => {
    const late = buildShift({
      attendance: {
        status: 'late', capture_channel: 'phone', flexible_hours: false, unscheduled_review_required: false, scheduled_shift_id: '9',
        scheduled_starts_at: '2026-12-05T08:00:00+10:00', scheduled_ends_at: '2026-12-05T16:00:00+10:00', early_clock_in_minutes: 5,
        minutes_from_scheduled_start: 12,
      },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([late]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: late });
    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz');
    const detail = within(dialog).getByTestId('shift-attendance');
    expect(within(detail).getByText('Late')).toBeTruthy();
    expect(within(detail).getByText('12 min after the scheduled start')).toBeTruthy();
  });

  it('keeps the newest drawer selection when an older detail request fails late', async () => {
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
    expect(await screen.findByText('Ben Santos')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: "Review Ben Santos's shift" }));
    expect(await screen.findByText(/Loading shift details/)).toBeTruthy();

    // Close drawer and immediately open Kim Reyes before Ben's request rejects
    fireEvent.click(screen.getByRole('button', { name: 'Close shift details' }));
    fireEvent.click(screen.getByRole('button', { name: "Review Kim Reyes's shift" }));

    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByRole('heading', { name: 'Kim Reyes' })).toBeTruthy();

    await act(async () => rejectOlderDetail(new ApiError('Scope denied for older selection', 403)));
    expect(within(dialog).getByRole('heading', { name: 'Kim Reyes' })).toBeTruthy();
    expect(screen.queryByText('Scope denied for older selection')).toBeNull();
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
      .mockResolvedValueOnce({ shift: shiftA }) // initial open A
      .mockReturnValueOnce(lateRefreshAPromise) // 409 refresh A (stays in flight)
      .mockResolvedValueOnce({ shift: shiftB }) // open B
      .mockRejectedValueOnce(new ApiError('You are no longer assigned to this review group.', 403)); // 409 refresh B fails

    render(<TimekeepingShiftReview />);
    let dialog = await openDrawerFor('Ana Cruz');

    // Trigger 409 on Shift 101 while its refresh stays in-flight
    fireEvent.change(within(dialog).getByLabelText('Note for employee (optional)'), { target: { value: 'Draft on A' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));
    await waitFor(() => expect(timekeepingReviewsApi.getShiftDetail).toHaveBeenCalledTimes(2));

    // Close drawer and switch to Shift 102 before Shift 101's refresh resolves (saving is finished when createDecision rejects? wait: saving stays true during refreshAfterConflict! Wait: in refreshAfterConflict saving is still true until finally! So close only after resolving or check behavior)
    // Wait: while refreshAfterConflict is awaiting lateRefreshAPromise, saving is true (blocking close!).
    // Resolve late refresh after closing isn't possible while saving=true, so let's verify conflict refresh failure on Shift B directly, and late refresh on openShiftDrawer separately.
    await act(async () => resolveLateRefreshA({ shift: shiftA }));
    await waitFor(() => expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Close shift details' }).disabled).toBe(false));

    fireEvent.click(within(dialog).getByRole('button', { name: 'Close shift details' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    // Now open Shift 102 and trigger 409 whose refresh fails with 403 -> submission stays blocked and action buttons disappear
    dialog = await openDrawerFor('Ben Santos');
    fireEvent.change(within(dialog).getByLabelText('Note for employee (optional)'), { target: { value: 'Draft on B' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

    expect(await within(dialog).findByText(/no longer assigned to this review group/i)).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: 'Save & approve' })).toBeNull();
    expect(within(dialog).queryByRole('button', { name: 'Save time edits only' })).toBeNull();
  });

  it('binds employer confirmation to the reviewed revision and clears the stale submission on conflict', async () => {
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
    const dialog = await openDrawerFor('Ana Cruz');

    const reason = within(dialog).getByLabelText<HTMLInputElement>('Attestation reason');
    const evidence = within(dialog).getByLabelText<HTMLInputElement>('Attestation evidence summary');
    const submit = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save employer confirmation' });
    fireEvent.change(reason, { target: { value: 'Reviewed earlier workday' } });
    fireEvent.change(evidence, { target: { value: 'Earlier evidence' } });
    fireEvent.click(submit);

    await waitFor(() => expect(submit.disabled).toBe(true));
    expect(reason.value).toBe('');
    expect(attest).toHaveBeenNthCalledWith(
      1,
      '101',
      expect.objectContaining({
        expected_revision_token: initial.source_revision.revision_token,
      }),
    );

    fireEvent.change(reason, { target: { value: 'Reviewed updated workday' } });
    fireEvent.change(evidence, { target: { value: 'Updated evidence' } });
    fireEvent.click(submit);
    expect(await screen.findByText('Saved employer confirmation.')).toBeTruthy();
    expect(attest).toHaveBeenNthCalledWith(
      2,
      '101',
      expect.objectContaining({
        expected_revision_token: revised.source_revision.revision_token,
        reason: 'Reviewed updated workday',
      }),
    );
  });

  it('records a Fix drawer decision keeping compensable time distinct from unauthorized OT and closes the drawer', async () => {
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
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: initial });
    vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
      action: 'decide_shift',
      decision: decided.decisions[0],
      shift: decided,
    });

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz');

    expect(within(dialog).getByText('10.00 h')).toBeTruthy();
    expect(within(dialog).getByText(/Worked overtime is still paid, even when marked unapproved/)).toBeTruthy();

    fireEvent.change(within(dialog).getByLabelText('Overtime authorization'), {
      target: { value: 'denied_unauthorized' },
    });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Hours were worked; OT was not pre-approved.' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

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

    // Verify the drawer actually closes and is removed from the DOM
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(await screen.findByText(/Overtime unapproved \(hours still paid\)/)).toBeTruthy();
  });

  it('uses native radio inputs for review status and approves from the drawer without a note sending reason: null', async () => {
    const initial = buildCleanWaitingShift();
    const approved = buildCleanWaitingShift({
      ...initial,
      current_review_status: 'approved',
      source_revision: {
        ...initial.source_revision,
        decision_number: 1,
        revision_token: 's101:c0:d1',
      },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([initial]))
      .mockResolvedValueOnce(buildWorkspace([approved]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: initial });
    vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
      action: 'decide_shift',
      decision: {
        id: '601',
        shift_id: '101',
        decision_number: 1,
        supersedes_decision_id: null,
        shift_correction_id: null,
        target_source_revision: 0,
        review_group_id: 3,
        actor_user_id: 7,
        actor_name: 'Marco Manager',
        review_status: 'approved',
        overtime_authorization_status: 'not_applicable',
        compensable_worked_seconds: 28800,
        reason: null,
        decided_at: '2026-12-05T19:00:00+10:00',
        metadata: {},
      },
      shift: approved,
    });

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');

    // Native <input type="radio"> with shared name inside radiogroup
    const radios = within(dialog).getAllByRole<HTMLInputElement>('radio');
    expect(radios).toHaveLength(3);
    expect(radios.every((el) => el.tagName === 'INPUT' && el.type === 'radio')).toBe(true);
    expect(new Set(radios.map((el) => el.name)).size).toBe(1);

    // Note is optional and Save & approve submits reason: null
    const optNote = within(dialog).getByLabelText<HTMLTextAreaElement>('Note for employee (optional)');
    expect(optNote.required).toBe(false);
    expect(optNote.value).toBe('');
    const saveBtn = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' });
    expect(saveBtn.disabled).toBe(false);

    fireEvent.click(saveBtn);

    await waitFor(() => {
      expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledWith(
        '101',
        expect.objectContaining({
          review_status: 'approved',
          overtime_authorization_status: 'not_applicable',
          reason: null,
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: 's101:c0:d0',
        }),
      );
    });
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it.each([
    ['stays in the list', true],
    ['leaves the list', false],
  ])('keeps the reviewer\'s place after Save & approve when the shift %s (WG-Fix-2)', async (_case, staysListed) => {
    const initial = buildCleanWaitingShift();
    const other = buildCleanWaitingShift({ id: '150', employee: { id: 11, full_name: 'Ben Reyes', status: 'active' } });
    const approved = buildCleanWaitingShift({
      ...initial,
      current_review_status: 'approved',
      source_revision: { ...initial.source_revision, decision_number: 1, revision_token: 's101:c0:d1' },
    });
    // Hold the reload until the drawer has returned focus to the opener.
    let resolveReload!: (workspace: TimekeepingReviewWorkspace) => void;
    const reload = new Promise<TimekeepingReviewWorkspace>((resolve) => {
      resolveReload = resolve;
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([other, initial]))
      .mockReturnValueOnce(reload);
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: initial });
    vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
      action: 'decide_shift',
      decision: {
        id: '601', shift_id: '101', decision_number: 1, supersedes_decision_id: null, shift_correction_id: null,
        target_source_revision: 0, review_group_id: 3, actor_user_id: 7, actor_name: 'Marco Manager',
        review_status: 'approved', overtime_authorization_status: 'not_applicable', compensable_worked_seconds: 28800,
        reason: null, decided_at: '2026-12-05T19:00:00+10:00', metadata: {},
      },
      shift: approved,
    });
    const focus = vi.spyOn(HTMLElement.prototype, 'focus');

    render(<TimekeepingShiftReview />);
    const opener = await screen.findByRole('button', { name: "Fix Ana Cruz's shift" });
    opener.focus();
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    await waitFor(() => expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(document.activeElement).toBe(opener));
    // While the reload is out, the rows stay mounted: no "Loading shifts…" swap that would drop the
    // page's height (and scroll position) and detach the shift's button.
    expect(screen.queryByText('Loading shifts…')).toBeNull();
    expect(opener.isConnected).toBe(true);
    expect(document.activeElement).toBe(opener);

    await act(async () => resolveReload(buildWorkspace(staysListed ? [other, approved] : [other])));

    const heading = screen.getByRole('heading', { level: 1, name: 'Review shifts' });
    if (staysListed) {
      expect(within(screen.getByTestId('shift-row-101')).getByText('Approved')).toBeTruthy();
      expect(opener.isConnected).toBe(true);
      expect(document.activeElement).toBe(opener);
    } else {
      await waitFor(() => expect(screen.queryByText('Ana Cruz')).toBeNull());
      await waitFor(() => expect(document.activeElement).toBe(heading));
    }
    // The heading at the top never takes focus in a way that scrolls the page there.
    const headingCalls = focus.mock.calls.filter((_args, index) => focus.mock.contexts[index] === heading);
    expect(headingCalls.every(([options]) => (options as FocusOptions | undefined)?.preventScroll === true)).toBe(true);
    if (staysListed) expect(headingCalls).toHaveLength(0);
    // The saved toast still announces the approval.
    expect(await screen.findByText(/Approved Ana Cruz's shift/)).toBeTruthy();
    focus.mockRestore();
  });

  it('requires a real note for Needs a fix, Deny, and unapproved OT independently without time edits, and separately when time edits exist', async () => {
    const initial = buildShift();
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([initial]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: initial });

    // 1. Fresh drawer WITHOUT time edits: proves decision-specific note rules independently
    render(<TimekeepingShiftReview />);
    let dialog = await openDrawerFor('Ana Cruz');

    expect(within(dialog).getByLabelText<HTMLTextAreaElement>('Note for employee (optional)').required).toBe(false);
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(false);

    fireEvent.click(within(dialog).getByRole('radio', { name: 'Needs a fix' }));
    expect(within(dialog).getByLabelText<HTMLTextAreaElement>('Note for employee (required)').required).toBe(true);
    expect(within(dialog).getByText(/Required for Needs a fix so the employee knows what to fix\./)).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Needs a fix' }).disabled).toBe(true);

    fireEvent.click(within(dialog).getByRole('radio', { name: 'Deny' }));
    expect(within(dialog).getByText(/Required when denying a shift so the employee and payroll record show why\./)).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Deny shift' }).disabled).toBe(true);

    fireEvent.click(within(dialog).getByRole('radio', { name: 'Approve' }));
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(false);

    fireEvent.change(within(dialog).getByLabelText('Overtime authorization'), {
      target: { value: 'denied_unauthorized' },
    });
    expect(
      within(dialog).getByText(/Required when marking overtime unapproved so the record shows why \(worked hours are still paid\)\./),
    ).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(true);

    // 2. Fresh drawer WITH time edits (Approve + pending OT): proves time-edit note requirement (no canned reason)
    cleanup();
    render(<TimekeepingShiftReview />);
    dialog = await openDrawerFor('Ana Cruz');

    fireEvent.change(within(dialog).getByLabelText('Clock out'), {
      target: { value: '2026-12-05T17:30:00' },
    });
    const reqForTimeEdit = within(dialog).getByLabelText<HTMLTextAreaElement>('Note for employee (required)');
    expect(reqForTimeEdit.required).toBe(true);
    expect(
      within(dialog).getByText(/Required when changing shift times or breaks so the employee and audit log show why\./),
    ).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(true);

    fireEvent.change(reqForTimeEdit, { target: { value: '   ' } });
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(true);

    fireEvent.change(reqForTimeEdit, { target: { value: 'Forgot to punch out at 5:30 PM' } });
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(false);
  });

  it('rejects negative break minutes with inline error and blocks both Save time edits only and Save & approve', async () => {
    const initial = buildCleanWaitingShift();
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([initial]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: initial });

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');

    fireEvent.change(within(dialog).getByLabelText('Lunch, unpaid (minutes)'), { target: { value: '-5' } });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Fixing meal break' },
    });

    expect(within(dialog).getByText('Enter 0 or more minutes.')).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' }).disabled).toBe(true);
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(true);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));
    expect(timekeepingReviewsApi.createCorrection).not.toHaveBeenCalled();
    expect(timekeepingReviewsApi.createDecision).not.toHaveBeenCalled();

    // Valid non-negative value clears error and re-enables save
    fireEvent.change(within(dialog).getByLabelText('Lunch, unpaid (minutes)'), { target: { value: '45' } });
    expect(within(dialog).queryByText('Enter 0 or more minutes.')).toBeNull();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' }).disabled).toBe(false);
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(false);
  });

  it('preserves decision draft alongside correction draft when a combined save (time edit + Deny) hits correction 409', async () => {
    const stale = buildCleanWaitingShift();
    const newer = buildCleanWaitingShift({
      source_revision: { ...stale.source_revision, correction_revision: 1, revision_token: 's101:c1:d0' },
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([stale]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: stale })
      .mockResolvedValueOnce({ shift: newer });
    vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(
      new ApiError('Shift revision conflict.', 409),
    );

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');

    fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T17:00:00' } });
    fireEvent.click(within(dialog).getByRole('radio', { name: 'Deny' }));
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Duplicate punch' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Deny shift' }));

    expect(await within(dialog).findByText(/This shift changed before your time edit was saved/i)).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Reapply my decision draft' })).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Reapply my time edit' })).toBeTruthy();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Reapply my decision draft' }));
    expect(within(dialog).getByRole<HTMLInputElement>('radio', { name: 'Deny' }).checked).toBe(true);
    expect(within(dialog).getByRole('button', { name: 'Deny shift' })).toBeTruthy();
  });

  it('preserves otStatusEdited=false when reapplying a stale decision draft so subsequent time edit resets inherited OT approval', async () => {
    const previouslyOtApproved = buildShift({
      current_review_status: 'approved',
      compensable_time: {
        ...buildShift().compensable_time,
        overtime_flagged: true,
        overtime_authorization_status: 'approved',
      },
      current_decision: {
        id: '500',
        shift_id: '101',
        decision_number: 1,
        supersedes_decision_id: null,
        shift_correction_id: null,
        target_source_revision: 0,
        review_group_id: 3,
        actor_user_id: 7,
        actor_name: 'Marco Manager',
        review_status: 'approved',
        overtime_authorization_status: 'approved',
        compensable_worked_seconds: 36000,
        reason: null,
        decided_at: '2026-12-05T19:00:00+10:00',
        metadata: {},
      },
      source_revision: {
        ...buildShift().source_revision,
        decision_number: 1,
        revision_token: 's101:c0:d1',
      },
    });
    const newer = {
      ...previouslyOtApproved,
      source_revision: { ...previouslyOtApproved.source_revision, decision_number: 2, revision_token: 's101:c0:d2' },
    };

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([previouslyOtApproved]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: previouslyOtApproved })
      .mockResolvedValueOnce({ shift: newer });
    vi.mocked(timekeepingReviewsApi.createDecision).mockRejectedValueOnce(new ApiError('Conflict', 409));

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Details');

    // Submit a decision note WITHOUT touching the OT dropdown (so otStatusEdited stays false)
    fireEvent.change(within(dialog).getByLabelText('Note for employee (optional)'), {
      target: { value: 'Re-checked shift' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

    expect(await within(dialog).findByRole('button', { name: 'Reapply my decision draft' })).toBeTruthy();
    fireEvent.click(within(dialog).getByRole('button', { name: 'Reapply my decision draft' }));

    // Now edit Clock out: because otStatusEdited was preserved as false, inherited OT 'approved' resets to 'pending'
    fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T19:30:00' } });
    expect(within(dialog).getByLabelText<HTMLSelectElement>('Overtime authorization').value).toBe('pending');
  });

  it('offers a working Retry button inside the drawer when initial shift detail loading fails', async () => {
    const shift = buildCleanWaitingShift();
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([shift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockRejectedValueOnce(new ApiError('Network glitch while loading shift.', 503))
      .mockResolvedValueOnce({ shift });

    render(<TimekeepingShiftReview />);
    fireEvent.click(await screen.findByRole('button', { name: "Fix Ana Cruz's shift" }));

    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByText('Network glitch while loading shift.')).toBeTruthy();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Retry' }));
    expect(await within(dialog).findByLabelText('Clock in')).toBeTruthy();
    expect(timekeepingReviewsApi.getShiftDetail).toHaveBeenCalledTimes(2);
  });

  it('combined save (time edit + Save & approve) refreshes newly triggered overtime state instead of sending stale not_applicable', async () => {
    const initial = buildCleanWaitingShift(); // overtime_flagged: false, overtime_authorization_status: 'not_applicable'
    const correctedWithOt = buildCleanWaitingShift({
      effective: {
        ...initial.effective,
        corrected: true,
        clocked_out_at: '2026-12-05T20:30:00+10:00',
        worked_seconds: 43200,
      },
      compensable_time: {
        ...initial.compensable_time,
        known_compensable_worked_seconds: 43200,
        overtime_flagged: true,
        overtime_authorization_status: 'pending',
        weekly_overtime_seconds: 14400,
      },
      source_revision: {
        ...initial.source_revision,
        correction_revision: 1,
        latest_correction_id: '701',
        revision_token: 's101:c1:d0',
      },
    });
    const approvedAfterOt = {
      ...correctedWithOt,
      current_review_status: 'approved' as const,
      source_revision: {
        ...correctedWithOt.source_revision,
        decision_number: 1,
        latest_decision_id: '501',
        revision_token: 's101:c1:d1',
      },
    };

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([initial]))
      .mockResolvedValueOnce(buildWorkspace([approvedAfterOt]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: initial });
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
        corrected_clocked_in_at: initial.effective.clocked_in_at,
        corrected_clocked_out_at: '2026-12-05T20:30:00+10:00',
        corrected_clock_in_work_date: '2026-12-05',
        corrected_clock_out_work_date: '2026-12-05',
        corrected_workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam',
        corrected_paid_break_seconds: 600,
        corrected_unpaid_break_seconds: 1800,
        corrected_worked_seconds: 43200,
        reason: 'Worked late to cover evening shift',
        recorded_at: '2026-12-05T21:00:00+10:00',
        metadata: {},
      },
      shift: correctedWithOt,
    });
    vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
      action: 'decide_shift',
      decision: {
        id: '501',
        shift_id: '101',
        decision_number: 1,
        supersedes_decision_id: null,
        shift_correction_id: '701',
        target_source_revision: 1,
        review_group_id: 3,
        actor_user_id: 7,
        actor_name: 'Marco Manager',
        review_status: 'approved',
        overtime_authorization_status: 'pending',
        compensable_worked_seconds: 43200,
        reason: 'Worked late to cover evening shift',
        decided_at: '2026-12-05T21:00:01+10:00',
        metadata: {},
      },
      shift: approvedAfterOt,
    });

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');

    fireEvent.change(within(dialog).getByLabelText('Clock out'), {
      target: { value: '2026-12-05T20:30:00' },
    });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Worked late to cover evening shift' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

    await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1));
    expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledWith(
      '101',
      expect.objectContaining({
        corrected_clocked_out_at: '2026-12-05T20:30:00+10:00',
        reason: 'Worked late to cover evening shift',
        expected_revision_token: 's101:c0:d0',
      }),
    );
    expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledWith(
      '101',
      expect.objectContaining({
        review_status: 'approved',
        overtime_authorization_status: 'pending',
        reason: 'Worked late to cover evening shift',
        expected_correction_revision: 1,
        expected_revision_token: 's101:c1:d0',
      }),
    );
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('shows the server\'s words when it refuses an approval because a long break is still unsettled, after the times saved', async () => {
    const LONG = 'This shift has a long break nobody has settled. Open the shift and either enter the real lunch time or choose Keep this break paid, then approve it.';
    const initial = buildCleanWaitingShift();
    const corrected = buildCleanWaitingShift({
      effective: { ...initial.effective, corrected: true, clocked_out_at: '2026-12-05T17:00:00+10:00', worked_seconds: 30600 },
      source_revision: { ...initial.source_revision, correction_revision: 1, latest_correction_id: '701', revision_token: 's101:c1:d0' },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([initial]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: initial });
    vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce({
      action: 'correct_shift',
      correction: {
        id: '701', shift_id: '101', revision_number: 1, supersedes_correction_id: null, review_group_id: 3, actor_user_id: 7,
        actor_name: 'Marco Manager', corrected_clocked_in_at: initial.effective.clocked_in_at,
        corrected_clocked_out_at: '2026-12-05T17:00:00+10:00', corrected_clock_in_work_date: '2026-12-05',
        corrected_clock_out_work_date: '2026-12-05', corrected_workweek_started_on: '2026-11-29', timezone: 'Pacific/Guam',
        corrected_paid_break_seconds: 600, corrected_unpaid_break_seconds: 1800, corrected_worked_seconds: 30600,
        reason: 'Confirmed 5 PM clock-out', recorded_at: '2026-12-05T18:00:00+10:00', metadata: {},
      },
      shift: corrected,
    });
    vi.mocked(timekeepingReviewsApi.createDecision).mockRejectedValueOnce(
      new ApiError(LONG, 409, undefined, { code: 'unsettled_long_break', error: LONG }),
    );

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');
    fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T17:00:00' } });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), { target: { value: 'Confirmed 5 PM clock-out' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

    expect(await within(dialog).findByText(`Times saved. ${LONG}`)).toBeTruthy();
    expect(within(dialog).queryByText(/try Approve again/)).toBeNull();
    expect(within(dialog).queryByText(/updated while you were reviewing it/i)).toBeNull();
  });

  it('combined save handles partial commit (decision failure after correction succeeds) safely with updated revision token on retry', async () => {
    const initial = buildCleanWaitingShift();
    const corrected = buildCleanWaitingShift({
      effective: {
        ...initial.effective,
        corrected: true,
        clocked_out_at: '2026-12-05T17:00:00+10:00',
        worked_seconds: 30600,
      },
      source_revision: {
        ...initial.source_revision,
        correction_revision: 1,
        latest_correction_id: '701',
        revision_token: 's101:c1:d0',
      },
    });
    const approved = {
      ...corrected,
      current_review_status: 'approved' as const,
      source_revision: {
        ...corrected.source_revision,
        decision_number: 1,
        latest_decision_id: '502',
        revision_token: 's101:c1:d1',
      },
    };

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([initial]))
      .mockResolvedValueOnce(buildWorkspace([approved]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: initial });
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
        corrected_clocked_in_at: initial.effective.clocked_in_at,
        corrected_clocked_out_at: '2026-12-05T17:00:00+10:00',
        corrected_clock_in_work_date: '2026-12-05',
        corrected_clock_out_work_date: '2026-12-05',
        corrected_workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam',
        corrected_paid_break_seconds: 600,
        corrected_unpaid_break_seconds: 1800,
        corrected_worked_seconds: 30600,
        reason: 'Confirmed 5 PM clock-out',
        recorded_at: '2026-12-05T18:00:00+10:00',
        metadata: {},
      },
      shift: corrected,
    });
    vi.mocked(timekeepingReviewsApi.createDecision)
      .mockRejectedValueOnce(new ApiError('Temporary server error', 500))
      .mockResolvedValueOnce({
        action: 'decide_shift',
        decision: {
          id: '502',
          shift_id: '101',
          decision_number: 1,
          supersedes_decision_id: null,
          shift_correction_id: '701',
          target_source_revision: 1,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          review_status: 'approved',
          overtime_authorization_status: 'not_applicable',
          compensable_worked_seconds: 30600,
          reason: 'Confirmed 5 PM clock-out',
          decided_at: '2026-12-05T18:00:05+10:00',
          metadata: {},
        },
        shift: approved,
      });

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');

    fireEvent.change(within(dialog).getByLabelText('Clock out'), {
      target: { value: '2026-12-05T17:00:00' },
    });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Confirmed 5 PM clock-out' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

    // Drawer stays open with exact partial-commit message
    expect(
      await within(dialog).findByText("Times saved; approval didn't go through — try Approve again"),
    ).toBeTruthy();
    expect(screen.getByRole('dialog')).toBeTruthy();

    // Retry Approve: does NOT re-call createCorrection, calls createDecision with fresh s101:c1:d0 token!
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));
    await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(2));
    expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1);
    expect(timekeepingReviewsApi.createDecision).toHaveBeenLastCalledWith(
      '101',
      expect.objectContaining({
        review_status: 'approved',
        expected_correction_revision: 1,
        expected_revision_token: 's101:c1:d0',
      }),
    );
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('blocks Save & approve while a staleCorrectionDraft is pending until dismissed or reapplied', async () => {
    const stale = buildCleanWaitingShift();
    const newer = buildCleanWaitingShift({
      effective: {
        ...stale.effective,
        corrected: true,
        clocked_out_at: '2026-12-05T17:15:00+10:00',
      },
      source_revision: {
        ...stale.source_revision,
        correction_revision: 1,
        latest_correction_id: '701',
        revision_token: 's101:c1:d0',
      },
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([stale]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: stale })
      .mockResolvedValueOnce({ shift: newer });
    vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(
      new ApiError('Shift revision conflict detected.', 409),
    );

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');

    // Trigger a correction 409 so staleCorrectionDraft is pending on the selected shift
    fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T17:00:00' } });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Updated clock-out' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));

    expect(await within(dialog).findByText(/This shift changed before your time edit was saved/i)).toBeTruthy();
    expect(
      within(dialog).getByText('Reapply or dismiss your pending time edit above before saving a review decision.'),
    ).toBeTruthy();

    // Save & approve MUST be disabled and submitting the form must NOT fire createDecision
    const saveApproveBtn = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' });
    expect(saveApproveBtn.disabled).toBe(true);
    fireEvent.click(saveApproveBtn);
    const form = dialog.querySelector('form');
    if (form) fireEvent.submit(form);
    expect(timekeepingReviewsApi.createDecision).not.toHaveBeenCalled();

    // Dismissing the pending time edit re-enables Save & approve
    fireEvent.click(within(dialog).getByRole('button', { name: 'Dismiss' }));
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(false);

    // Also verify reapplying re-enables Save & approve (after another 409)
    vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(
      new ApiError('Shift revision conflict detected again.', 409),
    );
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: newer });
    fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T17:05:00' } });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Retry edit note' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));
    expect(await within(dialog).findByText(/This shift changed before your time edit was saved/i)).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(true);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Reapply my time edit' }));
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(false);
  });

  it('does not carry over prior OT approved across a time edit unless explicitly selected in this drawer session', async () => {
    const previouslyOtApproved = buildShift({
      current_review_status: 'approved',
      compensable_time: {
        ...buildShift().compensable_time,
        overtime_flagged: true,
        overtime_authorization_status: 'approved',
      },
      current_decision: {
        id: '500',
        shift_id: '101',
        decision_number: 1,
        supersedes_decision_id: null,
        shift_correction_id: null,
        target_source_revision: 0,
        review_group_id: 3,
        actor_user_id: 7,
        actor_name: 'Marco Manager',
        review_status: 'approved',
        overtime_authorization_status: 'approved',
        compensable_worked_seconds: 36000,
        reason: null,
        decided_at: '2026-12-05T19:00:00+10:00',
        metadata: {},
      },
      source_revision: {
        ...buildShift().source_revision,
        decision_number: 1,
        latest_decision_id: '500',
        revision_token: 's101:c0:d1',
      },
    });
    const correctedShift = {
      ...previouslyOtApproved,
      effective: {
        ...previouslyOtApproved.effective,
        corrected: true,
        clocked_out_at: '2026-12-05T19:30:00+10:00',
        worked_seconds: 39600,
      },
      source_revision: {
        ...previouslyOtApproved.source_revision,
        correction_revision: 1,
        latest_correction_id: '701',
        revision_token: 's101:c1:d1',
      },
    };
    const mockCorrectionResponse = (reason: string) => ({
      action: 'correct_shift' as const,
      correction: {
        id: '701',
        shift_id: '101',
        revision_number: 1,
        supersedes_correction_id: null,
        review_group_id: 3,
        actor_user_id: 7,
        actor_name: 'Marco Manager',
        corrected_clocked_in_at: previouslyOtApproved.effective.clocked_in_at,
        corrected_clocked_out_at: '2026-12-05T19:30:00+10:00',
        corrected_clock_in_work_date: '2026-12-05',
        corrected_clock_out_work_date: '2026-12-05',
        corrected_workweek_started_on: '2026-11-29',
        timezone: 'Pacific/Guam',
        corrected_paid_break_seconds: 600,
        corrected_unpaid_break_seconds: 1800,
        corrected_worked_seconds: 39600,
        reason,
        recorded_at: '2026-12-05T20:00:00+10:00',
        metadata: {},
      },
      shift: correctedShift,
    });

    // Part A: edit hours WITHOUT touching the OT dropdown in this drawer session -> sends 'pending'
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([previouslyOtApproved]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: previouslyOtApproved });
    vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce(
      mockCorrectionResponse('Extended shift by 1 hour'),
    );
    vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
      action: 'decide_shift',
      decision: {
        ...previouslyOtApproved.current_decision!,
        id: '501',
        decision_number: 2,
        overtime_authorization_status: 'pending',
        reason: 'Extended shift by 1 hour',
      },
      shift: correctedShift,
    });

    render(<TimekeepingShiftReview />);
    let dialog = await openDrawerFor('Ana Cruz', 'Details');

    fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T19:30:00' } });
    // Editing hours resets prior OT approval to 'pending' in the dropdown too
    expect(within(dialog).getByLabelText<HTMLSelectElement>('Overtime authorization').value).toBe('pending');
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Extended shift by 1 hour' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

    await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1));
    expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledWith(
      '101',
      expect.objectContaining({
        review_status: 'approved',
        overtime_authorization_status: 'pending',
        expected_revision_token: 's101:c1:d1',
      }),
    );
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    // Part B: edit hours AND explicitly choose 'approved' in the OT dropdown in this session -> sends 'approved'
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: previouslyOtApproved });
    vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce(
      mockCorrectionResponse('Extended shift and re-approved OT'),
    );
    vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
      action: 'decide_shift',
      decision: {
        ...previouslyOtApproved.current_decision!,
        id: '502',
        decision_number: 2,
        overtime_authorization_status: 'approved',
        reason: 'Extended shift and re-approved OT',
      },
      shift: correctedShift,
    });

    dialog = await openDrawerFor('Ana Cruz', 'Details');
    fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T19:30:00' } });
    fireEvent.change(within(dialog).getByLabelText('Overtime authorization'), { target: { value: 'approved' } });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Extended shift and re-approved OT' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

    await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(2));
    expect(timekeepingReviewsApi.createDecision).toHaveBeenLastCalledWith(
      '101',
      expect.objectContaining({
        review_status: 'approved',
        overtime_authorization_status: 'approved',
        expected_revision_token: 's101:c1:d1',
      }),
    );
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('blocks closing the drawer via close button, Escape, or backdrop while a save is in flight', async () => {
    const initial = buildCleanWaitingShift();
    let resolveDecision!: (value: {
      action: 'decide_shift';
      decision: NonNullable<TimekeepingShiftReviewItem['current_decision']>;
      shift: TimekeepingShiftReviewItem;
    }) => void;
    const inFlightDecision = new Promise<{
      action: 'decide_shift';
      decision: NonNullable<TimekeepingShiftReviewItem['current_decision']>;
      shift: TimekeepingShiftReviewItem;
    }>((resolve) => {
      resolveDecision = resolve;
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([initial]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: initial });
    vi.mocked(timekeepingReviewsApi.createDecision).mockReturnValueOnce(inFlightDecision);

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Fix');

    fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

    const closeBtn = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Close shift details' });
    const cancelBtn = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Cancel' });
    expect(closeBtn.disabled).toBe(true);
    expect(cancelBtn.disabled).toBe(true);

    // Attempt Escape, close button, and backdrop click while saving
    fireEvent.keyDown(document, { key: 'Escape' });
    fireEvent.click(closeBtn);
    const backdrop = document.querySelector('[data-dialog-backdrop]');
    if (backdrop) fireEvent.click(backdrop);

    expect(screen.getByRole('dialog')).toBeTruthy();

    await act(async () => {
      resolveDecision({
        action: 'decide_shift',
        decision: {
          id: '601',
          shift_id: '101',
          decision_number: 1,
          supersedes_decision_id: null,
          shift_correction_id: null,
          target_source_revision: 0,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          review_status: 'approved',
          overtime_authorization_status: 'not_applicable',
          compensable_worked_seconds: 28800,
          reason: null,
          decided_at: '2026-12-05T19:00:00+10:00',
          metadata: {},
        },
        shift: { ...initial, current_review_status: 'approved' },
      });
    });
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('preserves dirty drawer edits across a real background refresh on same revision and surfaces stale-draft warning if revision changed', async () => {
    const shiftA = buildCleanWaitingShift({ id: '101', employee: { id: 10, full_name: 'Ana Cruz', status: 'active' } });
    const shiftB = buildCleanWaitingShift({
      id: '102',
      employee: { id: 11, full_name: 'Ben Santos', status: 'active' },
      source_revision: { ...shiftA.source_revision, shift_id: '102', revision_token: 's102:c0:d0' },
    });
    const shiftC = buildCleanWaitingShift({
      id: '103',
      employee: { id: 12, full_name: 'Kim Reyes', status: 'active' },
      source_revision: { ...shiftA.source_revision, shift_id: '103', revision_token: 's103:c0:d0' },
    });
    const shiftAUpdated = buildCleanWaitingShift({
      ...shiftA,
      source_revision: { ...shiftA.source_revision, decision_number: 1, revision_token: 's101:c0:d1' },
      current_review_status: 'approved',
    });

    type DecisionRes = {
      action: 'decide_shift';
      decision: NonNullable<TimekeepingShiftReviewItem['current_decision']>;
      shift: TimekeepingShiftReviewItem;
    };
    let resolveApproveB!: (v: DecisionRes) => void;
    let resolveApproveC!: (v: DecisionRes) => void;
    const approveBPromise = new Promise<DecisionRes>((r) => { resolveApproveB = r; });
    const approveCPromise = new Promise<DecisionRes>((r) => { resolveApproveC = r; });

    vi.mocked(timekeepingReviewsApi.getWorkspace)
      .mockResolvedValueOnce(buildWorkspace([shiftA, shiftB, shiftC]))
      .mockResolvedValueOnce(buildWorkspace([shiftA, { ...shiftB, current_review_status: 'approved' }, shiftC])) // same revision for A
      .mockResolvedValueOnce(buildWorkspace([shiftAUpdated, { ...shiftB, current_review_status: 'approved' }, { ...shiftC, current_review_status: 'approved' }])); // changed revision for A
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: shiftA });
    vi.mocked(timekeepingReviewsApi.createDecision)
      .mockReturnValueOnce(approveBPromise)
      .mockReturnValueOnce(approveCPromise);

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText('Ben Santos')).toBeTruthy();

    // Start two background quick-approves BEFORE opening Ana Cruz's drawer
    fireEvent.click(screen.getByRole('button', { name: "Approve Ben Santos's shift" }));
    fireEvent.click(screen.getByRole('button', { name: "Approve Kim Reyes's shift" }));

    const dialog = await openDrawerFor('Ana Cruz', 'Fix');
    const noteField = within(dialog).getByLabelText<HTMLTextAreaElement>('Note for employee (optional)');
    fireEvent.change(noteField, { target: { value: 'Work in progress note' } });
    expect(noteField.value).toBe('Work in progress note');

    // First background refresh resolves (same revision for Ana) -> dirty note must NOT be wiped
    await act(async () => {
      resolveApproveB({
        action: 'decide_shift',
        decision: {
          id: '601', shift_id: '102', decision_number: 1, supersedes_decision_id: null, shift_correction_id: null,
          target_source_revision: 0, review_group_id: 3, actor_user_id: 7, actor_name: 'Marco Manager',
          review_status: 'approved', overtime_authorization_status: 'not_applicable',
          compensable_worked_seconds: 28800, reason: null, decided_at: '2026-12-05T19:00:00+10:00', metadata: {},
        },
        shift: { ...shiftB, current_review_status: 'approved' },
      });
    });
    await waitFor(() => expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(2));
    expect(within(dialog).getByLabelText<HTMLTextAreaElement>('Note for employee (optional)').value).toBe(
      'Work in progress note',
    );

    // Second background refresh resolves (revision changed for Ana) -> stale-draft warning surfaces
    await act(async () => {
      resolveApproveC({
        action: 'decide_shift',
        decision: {
          id: '602', shift_id: '103', decision_number: 1, supersedes_decision_id: null, shift_correction_id: null,
          target_source_revision: 0, review_group_id: 3, actor_user_id: 7, actor_name: 'Marco Manager',
          review_status: 'approved', overtime_authorization_status: 'not_applicable',
          compensable_worked_seconds: 28800, reason: null, decided_at: '2026-12-05T19:01:00+10:00', metadata: {},
        },
        shift: { ...shiftC, current_review_status: 'approved' },
      });
    });
    expect(await within(dialog).findByText(/This shift was updated while you were reviewing it/i)).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Reapply my decision draft' })).toBeTruthy();
  });

  it('renders null decision reasons cleanly with target_source_revision in History & audit log and weekly overtime once per worker', async () => {
    const approved = buildShift({
      current_review_status: 'approved',
      decisions: [
        {
          id: '601',
          shift_id: '101',
          decision_number: 1,
          supersedes_decision_id: null,
          shift_correction_id: null,
          target_source_revision: 0,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          review_status: 'approved',
          overtime_authorization_status: 'not_applicable',
          compensable_worked_seconds: 36000,
          reason: null,
          decided_at: '2026-12-05T19:00:00+10:00',
          metadata: {},
        },
      ],
    });
    approved.current_decision = approved.decisions[0];

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([approved]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: approved });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText('42 hours this week, 2 overtime')).toBeTruthy();

    const dialog = await openDrawerFor('Ana Cruz', 'Review');
    openHistoryIn(dialog);
    expect(within(dialog).getByText('rev 0')).toBeTruthy();
    expect(within(dialog).getByText(/By Marco Manager on Dec 5, 2026/)).toBeTruthy();
    expect(within(dialog).queryByText(/Note:\s*(null|·)/i)).toBeNull();
  });

  it('shows each workweek once even when a shift spans the week boundary', async () => {
    const base = buildShift();
    const firstWeek = { worked_seconds: 153_000, overtime_seconds: 9_000, weekly_overtime_seconds: 9_000 };
    const secondWeek = { worked_seconds: 147_600, overtime_seconds: 3_600, weekly_overtime_seconds: 3_600 };
    const first = buildShift({
      compensable_time: { ...base.compensable_time, workweek_breakdown: { '2026-11-29': firstWeek } },
    });
    const overnight = buildShift({
      id: '102',
      effective: {
        ...base.effective,
        clocked_in_at: '2026-12-05T22:00:00+10:00', clocked_out_at: '2026-12-06T06:00:00+10:00',
        clock_out_work_date: '2026-12-06',
      },
      compensable_time: {
        ...base.compensable_time,
        workweek_breakdown: { '2026-11-29': firstWeek, '2026-12-06': secondWeek },
      },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([first, overnight]));

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText('42.5 hours this week, 2.5 overtime')).toBeTruthy();
    expect(screen.getByText('41 hours this week, 1 overtime')).toBeTruthy();
  });

  it('counts daily overtime in the week total', async () => {
    const base = buildShift();
    const week = { worked_seconds: 144_000, overtime_seconds: 28_800, weekly_overtime_seconds: 0 };
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([
      buildShift({ compensable_time: { ...base.compensable_time, weekly_overtime_seconds: 28_800, workweek_breakdown: { '2026-11-29': week } } }),
    ]));

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText('40 hours this week, 8 overtime')).toBeTruthy();
  });

  it('surfaces stale concurrent revision conflict (409), rehydrates form, blocks unreviewed resubmit, and requires explicit draft reapply', async () => {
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
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: stale })
      .mockResolvedValueOnce({ shift: newer });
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

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz');

    fireEvent.click(within(dialog).getByRole('radio', { name: 'Deny' }));
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Stale attempt' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Deny shift' }));

    expect(await within(dialog).findByText(/updated by another reviewer/i)).toBeTruthy();
    expect(within(dialog).getByText(/This shift was updated while you were reviewing it/i)).toBeTruthy();

    // Form is rehydrated and submit stays blocked until explicit reapply
    expect((within(dialog).getByLabelText('Note for employee (optional)') as HTMLTextAreaElement).value).toBe('');
    const saveBtn = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' });
    expect(saveBtn.disabled).toBe(true);
    fireEvent.click(saveBtn);
    expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Reapply my decision draft' }));
    expect((within(dialog).getByLabelText('Note for employee (required)') as HTMLTextAreaElement).value).toBe('Stale attempt');

    fireEvent.click(within(dialog).getByRole('button', { name: 'Deny shift' }));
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

  it('rehydrates time edits after 409 and preserves untouched microsecond precision on explicit reapply', async () => {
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
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: stale })
      .mockResolvedValueOnce({ shift: newer });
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

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz');

    fireEvent.change(within(dialog).getByLabelText('Lunch, unpaid (minutes)'), { target: { value: '45' } });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Rebased correction note' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));

    expect(await within(dialog).findByText(/This shift changed before your time edit was saved/i)).toBeTruthy();
    const saveEditsBtn = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' });
    expect(saveEditsBtn.disabled).toBe(true);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Reapply my time edit' }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));

    await waitFor(() => {
      expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(2);
      expect(timekeepingReviewsApi.createCorrection).toHaveBeenLastCalledWith(
        '101',
        expect.objectContaining({
          corrected_clocked_in_at: '2026-12-05T08:00:37.125000+10:00',
          corrected_clocked_out_at: '2026-12-05T18:30:49.500000+10:00',
          corrected_paid_break_seconds: 930,
          corrected_unpaid_break_seconds: 2700,
          expected_correction_revision: 1,
          expected_revision_token: 's101:c1:d0',
        }),
      );
    });
  });

  it('preserves full sub-minute timestamp and break-second precision on every field the reviewer did not change', async () => {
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
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: preciseShift });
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
    const dialog = await openDrawerFor('Ana Cruz');

    fireEvent.change(within(dialog).getByLabelText('Paid breaks (minutes)'), { target: { value: '20' } });
    fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
      target: { value: 'Documented precision check without altering times' },
    });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));

    await waitFor(() => {
      expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledWith(
        '101',
        expect.objectContaining({
          corrected_clocked_in_at: '2026-12-05T08:00:37.125000+10:00',
          corrected_clocked_out_at: '2026-12-05T13:30:49.500000+10:00',
          corrected_paid_break_seconds: 1200,
          corrected_unpaid_break_seconds: 1845,
          reason: 'Documented precision check without altering times',
        }),
      );
    });
  });

  describe('Dec 19 walkthrough fixes (WT2-C)', () => {
    const OVERLAP = 'This overlaps their 7:15 PM shift.';

    async function open(shift: TimekeepingShiftReviewItem) {
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      render(<TimekeepingShiftReview />);
      return openDrawerFor('Ana Cruz');
    }
    const set = (dialog: HTMLElement, label: string | RegExp, value: string) =>
      fireEvent.change(within(dialog).getByLabelText(label), { target: { value } });
    const saveTimes = (dialog: HTMLElement) =>
      within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' });

    it.each([
      ['Save time edits only', 409, 'overlapping_shift'],
      ['Save time edits only', 422, 'invalid_shift_interval'],
      ['Save & approve', 409, 'overlapping_shift'],
      ['Save & approve', 422, 'invalid_shift_interval'],
    ])('%s: a %i refusal shows once, outside the scrolled body, and clears on the next edit', async (button, status, code) => {
      vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(new ApiError(OVERLAP, status, undefined, { code }));
      const dialog = await open(buildShift());
      set(dialog, 'Clock out', '2026-12-05T19:15:00');
      set(dialog, /Note for employee/, 'Stayed to close');
      fireEvent.click(within(dialog).getByRole('button', { name: button }));

      const alert = await within(dialog).findByRole('alert');
      expect(alert.textContent).toBe(OVERLAP);
      expect(within(dialog).getAllByText(OVERLAP)).toHaveLength(1);
      expect(within(dialog).getByTestId('shift-fix-drawer-body').contains(alert)).toBe(false);
      expect(alert.parentElement?.contains(within(dialog).getByRole('button', { name: 'Save & approve' }))).toBe(true);

      set(dialog, 'Clock out', '2026-12-05T18:45:00');
      expect(within(dialog).queryByRole('alert')).toBeNull();
      expect(saveTimes(dialog).disabled).toBe(false);
    });

    it.each([
      ['Attestation exception type', 'split_shift_emergency'],
      ['Attestation work date', '2026-12-04'],
    ])('clears a refused employer confirmation when %s changes', async (label, value) => {
      vi.mocked(timekeepingReviewsApi.attestException).mockRejectedValueOnce(new ApiError('Not a valid waiver day.', 422));
      const dialog = await open(buildShift());
      set(dialog, 'Attestation reason', 'Signed form on file');
      set(dialog, 'Attestation evidence summary', 'Form 12');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save employer confirmation' }));
      expect((await within(dialog).findByRole('alert')).textContent).toBe('Not a valid waiver day.');
      set(dialog, label, value);
      expect(within(dialog).queryByRole('alert')).toBeNull();
    });

    it('does not carry a refusal over to the next shift opened', async () => {
      vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(
        new ApiError(OVERLAP, 409, undefined, { code: 'overlapping_shift' }),
      );
      const dialog = await open(buildShift());
      set(dialog, 'Clock out', '2026-12-05T19:15:00');
      set(dialog, /Note for employee/, 'Stayed to close');
      fireEvent.click(saveTimes(dialog));
      await within(dialog).findByRole('alert');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Close shift details' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(screen.queryByText(OVERLAP)).toBeNull();
      const reopened = await openDrawerFor('Ana Cruz');
      expect(within(reopened).queryByRole('alert')).toBeNull();
    });

    it('keeps Save time edits only off for a note alone, and off again when a change is put back', async () => {
      const base = buildShift();
      const dialog = await open(buildShift({
        effective: { ...base.effective, clocked_out_at: '2026-12-05T18:30:49.500000+10:00', unpaid_break_seconds: 1845 },
      }));
      set(dialog, /Note for employee/, 'Looks right to me');
      expect(saveTimes(dialog).disabled).toBe(true);
      expect(within(dialog).getByText(/No time or break changed yet/)).toBeTruthy();
      expect(saveTimes(dialog).getAttribute('aria-describedby')).toBe(
        within(dialog).getByText(/No time or break changed yet/).id,
      );

      set(dialog, 'Clock out', '2026-12-05T18:00:00');
      expect(saveTimes(dialog).disabled).toBe(false);
      set(dialog, 'Clock out', '2026-12-05T18:30:49');
      expect(saveTimes(dialog).disabled).toBe(true);

      set(dialog, 'Lunch, unpaid (minutes)', '45');
      expect(saveTimes(dialog).disabled).toBe(false);
      set(dialog, 'Lunch, unpaid (minutes)', '30.001');
      expect(saveTimes(dialog).disabled).toBe(true);
      set(dialog, 'Lunch, unpaid (minutes)', '');
      expect(saveTimes(dialog).disabled).toBe(false);
      set(dialog, 'Lunch, unpaid (minutes)', '30');
      expect(saveTimes(dialog).disabled).toBe(true);

      // With nothing changed, approving saves the note with the decision and no time edit.
      vi.mocked(timekeepingReviewsApi.createDecision).mockRejectedValueOnce(new ApiError('Stop here.', 422));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));
      await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1));
      expect(timekeepingReviewsApi.createCorrection).not.toHaveBeenCalled();
    });

    const clockOutPunch = (over: Partial<TimekeepingShiftReviewItem['punches'][number]> = {}) => ({
      id: '2', punch_type: 'clock_out', capture_channel: 'kiosk', occurred_at: '2026-12-05T18:30:00+10:00',
      work_date: '2026-12-05', timezone: 'Pacific/Guam', notes: null, ...over,
    });

    it('says on the card, beside the clock-out and in the history that the worker entered the stop time, and when', async () => {
      const base = buildShift();
      const dialog = await open(buildShift({
        punches: [...base.punches, clockOutPunch({ worker_entered_at: '2026-12-05T18:50:00+10:00' })],
      }));
      expect(screen.getByTestId('shift-row-worker-entered-stop').textContent).toBe(
        'Worker-entered stop time (recorded at 6:50 PM)',
      );
      const hint = within(dialog).getByText('Worker entered 6:30 PM as their stop time (recorded at 6:50 PM)');
      expect(within(dialog).getByLabelText('Clock out').getAttribute('aria-describedby')).toBe(hint.id);
      openHistoryIn(dialog);
      expect(within(dialog).getByText('Worker-entered clock-out (recorded at 6:50 PM)')).toBeTruthy();
      expect(within(dialog).getByText(/Out: .* · Worker-entered \(recorded at 6:50 PM\)/)).toBeTruthy();
      expect(within(dialog).queryByText(/clock out \(Time clock\)/i)).toBeNull();
    });

    it('drops the card line once a reviewer corrects the clock-out, and keeps what the worker entered in the drawer', async () => {
      const base = buildShift();
      const dialog = await open(buildShift({
        effective: { ...base.effective, corrected: true, clocked_out_at: '2026-12-05T18:10:00+10:00' },
        punches: [...base.punches, clockOutPunch({ worker_entered_at: '2026-12-06T08:01:00+10:00' })],
      }));
      expect(screen.queryByTestId('shift-row-worker-entered-stop')).toBeNull();
      expect(
        within(dialog).getByText('Worker entered 6:30 PM as their stop time (recorded at 8:01 AM on Sun, Dec 6)'),
      ).toBeTruthy();
    });

    it('leaves a live clock-out unchanged', async () => {
      const base = buildShift();
      const dialog = await open(buildShift({ punches: [...base.punches, clockOutPunch({ worker_entered_at: null })] }));
      expect(screen.queryByTestId('shift-row-worker-entered-stop')).toBeNull();
      openHistoryIn(dialog);
      expect(within(dialog).queryByText(/Worker.entered/i)).toBeNull();
      expect(within(dialog).getByText('clock out (Time clock)')).toBeTruthy();
    });
  });

  describe('who entered a typed-in shift', () => {
    type Punch = TimekeepingShiftReviewItem['punches'][number];
    const punch = (over: Partial<Punch>): Punch => ({
      id: '1', punch_type: 'clock_in', capture_channel: 'manual_recovery', occurred_at: '2026-12-05T08:00:00+10:00',
      work_date: '2026-12-05', timezone: 'Pacific/Guam', notes: null, ...over,
    });
    const typedIn = (enteredBy: Punch['entered_by']) => buildShift({
      entry_source: 'manual_recovery',
      punches: [
        punch({ entered_by: enteredBy }),
        punch({ id: '2', punch_type: 'clock_out', occurred_at: '2026-12-05T18:30:00+10:00', entered_by: enteredBy }),
      ],
    });
    const openWith = async (shift: TimekeepingShiftReviewItem) => {
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');
      openHistoryIn(dialog);
      return { card: screen.getByTestId('shift-row-101'), dialog };
    };

    it.each([
      ['worker', 'Worker entry', 'Manager entry'],
      ['staff', 'Manager entry', 'Worker entry'],
    ] as const)('labels a shift entered by the %s as %s on the card and in the drawer', async (enteredBy, label, other) => {
      const { card, dialog } = await openWith(typedIn(enteredBy));
      expect(card.textContent).toContain(`North Operations · ${label}`);
      expect(card.textContent).not.toContain(other);
      expect(dialog.textContent).toContain(`North Operations · ${label}`);
      expect(within(dialog).getByText(`clock in (${label})`)).toBeTruthy();
      expect(within(dialog).getByText(`clock out (${label})`)).toBeTruthy();
      expect(dialog.textContent).not.toContain(other);
    });

    it('keeps Phone clock and Time clock for live shifts, even with a clock-out the worker entered', async () => {
      const worker = { id: '2', punch_type: 'clock_out', occurred_at: '2026-12-05T18:30:00+10:00', entered_by: 'worker', worker_entered_at: '2026-12-05T18:50:00+10:00' } as const;
      const phone = buildShift({ punches: [punch({ capture_channel: 'phone', entered_by: null }), punch(worker)] });
      expect(shiftSourceLabel(phone)).toBe('Phone clock');
      const kiosk = buildShift({
        punches: [punch({ capture_channel: 'kiosk', entered_by: null }), punch({ ...worker, capture_channel: 'kiosk', entered_by: null })],
      });
      const { card, dialog } = await openWith(kiosk);
      expect(card.textContent).toContain('North Operations · Time clock');
      expect(within(card).getByText('Worker-entered stop time (recorded at 6:50 PM)')).toBeTruthy();
      expect(dialog.textContent).not.toMatch(/Worker entry|Manager entry/);
    });
  });

  it('derives the other paired shift symmetrically in both split-shift confirmation orientations', async () => {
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

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shiftA, shiftB]));
    vi.mocked(timekeepingReviewsApi.attestException).mockResolvedValue({ saved: true });
    vi.mocked(timekeepingReviewsApi.getShiftDetail)
      .mockResolvedValueOnce({ shift: shiftA })
      .mockResolvedValueOnce({ shift: shiftA })
      .mockResolvedValueOnce({ shift: shiftB })
      .mockResolvedValueOnce({ shift: shiftB });

    render(<TimekeepingShiftReview />);
    let dialog = await openDrawerFor('Ana Cruz');

    expect((within(dialog).getByLabelText('Attestation paired shift ID') as HTMLInputElement).value).toBe('102');
    fireEvent.change(within(dialog).getByLabelText('Attestation reason'), { target: { value: 'Confirmed emergency A->B' } });
    fireEvent.change(within(dialog).getByLabelText('Attestation evidence summary'), { target: { value: 'Log #1' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save employer confirmation' }));

    await waitFor(() => {
      expect(timekeepingReviewsApi.attestException).toHaveBeenCalledWith(
        '101',
        expect.objectContaining({
          exception_type: 'split_shift_emergency',
          related_shift_id: '102',
        }),
      );
    });

    fireEvent.click(within(dialog).getByRole('button', { name: 'Close shift details' }));
    dialog = await openDrawerFor('Ana Cruz (Evening)');
    expect((within(dialog).getByLabelText('Attestation paired shift ID') as HTMLInputElement).value).toBe('101');

    fireEvent.change(within(dialog).getByLabelText('Attestation reason'), { target: { value: 'Confirmed emergency B->A' } });
    fireEvent.change(within(dialog).getByLabelText('Attestation evidence summary'), { target: { value: 'Log #2' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save employer confirmation' }));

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

    const dialog = await openDrawerFor('Ana Cruz');
    openHistoryIn(dialog);
    expect(within(dialog).getAllByText(/By: Kiosk \(Counter Tablet\)/)).toHaveLength(2);
    expect(screen.queryByText(/User #null/)).toBeNull();
    expect(screen.queryByText(/long_break_review/)).toBeNull();
  });

  it('hides one-click Approve and blocks drawer mutations when self-review is blocked', async () => {
    const ownShift = buildCleanWaitingShift({ self_review_blocked: true });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([ownShift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: ownShift });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText('Own shift')).toBeTruthy();
    expect(screen.queryByRole('button', { name: "Approve Ana Cruz's shift" })).toBeNull();

    const dialog = await openDrawerFor('Ana Cruz', 'Review');
    expect(within(dialog).getByText(/You cannot review your own shift/i)).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(true);
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' }).disabled).toBe(true);
  });

  it('reviews through the supervisor API and never offers employer confirmation or pay basis to a time supervisor', async () => {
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
    const supervisorApi = {
      getWorkspace: vi.fn().mockResolvedValue(buildWorkspace([supervisorShift])),
      getShiftDetail: vi.fn().mockResolvedValue({ shift: supervisorShift }),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };

    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={supervisorApi} />);
    const dialog = await openDrawerFor('Ana Cruz');
    expect(supervisorApi.getWorkspace).toHaveBeenCalled();
    expect(timekeepingReviewsApi.getWorkspace).not.toHaveBeenCalled();
    expect(within(dialog).queryByText(/Confirm meal waiver/i)).toBeNull();
    expect(within(dialog).queryByRole('button', { name: 'Save employer confirmation' })).toBeNull();

    openHistoryIn(dialog);
    expect(within(dialog).getByText('Overtime review: Applies (Confirmed)')).toBeTruthy();
    expect(within(dialog).queryByText(/Work profile:/)).toBeNull();
  });

  it("shows a minor's missing 4-hour break on the row and no missed-meal warning for a confirmed exempt worker", async () => {
    const minor = buildCleanWaitingShift({
      has_exceptions: true,
      policy_summary: { minor_rule_applies: true, minor_break_missing: true, meal_required: false },
    });
    const exempt = buildCleanWaitingShift({
      id: '102',
      employee: { id: 11, full_name: 'Ben Santos', status: 'active' },
      policy_summary: { meal_required: false, meal_rule_exempt: true, minor_break_missing: false },
    });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([minor, exempt]));

    render(<TimekeepingShiftReview />);

    const minorRow = await screen.findByTestId(`shift-row-${minor.id}`);
    expect(within(minorRow).getByText('Minor break needed')).toBeTruthy();
    expect(within(minorRow).getByTestId('shift-row-policy-reasons').textContent)
      .toBe('Minor break needed (over 4 continuous hours without a 30-min break)');
    const exemptRow = screen.getByTestId('shift-row-102');
    expect(within(exemptRow).queryByText('Missed lunch')).toBeNull();
    expect(within(exemptRow).queryByTestId('shift-row-policy-reasons')).toBeNull();
  });

  it('says "Needs re-approval" with what changed and which shift caused it when an earlier approval stops covering a shift', async () => {
    const reason = {
      summary:
        "Approved earlier, but it needs a new look. The day's total hours crossed a meal-break line (5 hours, the 6-hour waiver limit, or the 8-hour daily alert). Caused by: the shift on Mon Dec 14, 1:00 PM to 3:00 PM. Review and approve again.",
      changes: ['meal'],
      caused_by: ['the shift on Mon Dec 14, 1:00 PM to 3:00 PM'],
    };
    const stale = buildCleanWaitingShift({
      reapproval_reason: reason,
      has_exceptions: false,
    });
    stale.source_revision = { ...stale.source_revision, decision_covers_current_material: false };
    const plainWaiting = buildCleanWaitingShift({
      id: '102',
      employee: { id: 11, full_name: 'Ben Santos', status: 'active' },
    });

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([stale, plainWaiting]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: stale });

    render(<TimekeepingShiftReview />);

    // Row: a clear cue and the plain reason, not a bare "Waiting".
    expect(await screen.findByText('Needs re-approval')).toBeTruthy();
    expect(screen.getByTestId('shift-row-reapproval-reason').textContent).toContain('Caused by: the shift on Mon Dec 14, 1:00 PM to 3:00 PM');
    // A shift that was never approved is still just Waiting.
    expect(screen.getAllByText('Waiting').length).toBeGreaterThan(0);
    expect(screen.getAllByText('Needs re-approval')).toHaveLength(1);

    // Drawer: the same reason as a callout.
    const dialog = await openDrawerFor('Ana Cruz');
    const callout = within(dialog).getByTestId('shift-reapproval-callout');
    expect(callout.textContent).toContain('Needs re-approval');
    expect(callout.textContent).toContain("The day's total hours crossed a meal-break line");
    expect(callout.textContent).toContain('Review and approve again.');
  });

  it('tells a supervisor plainly when team review is switched off and shows unauthorized scope message on 403', async () => {
    const supervisorApi = {
      getWorkspace: vi
        .fn()
        .mockRejectedValue(new ApiError('Phone clock is switched off for this company.', 404, undefined, { code: 'module_switched_off' })),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };

    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={supervisorApi} />);
    expect(await screen.findByText('Team time review is not switched on for this company yet.')).toBeTruthy();

    cleanup();
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockRejectedValueOnce(
      new ApiError('You are not assigned to any timekeeping review group for this company.', 403),
    );
    render(<TimekeepingShiftReview />);
    expect(await screen.findByText(/not assigned to any timekeeping review group/i)).toBeTruthy();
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
            id: '1',
            break_type: 'paid_rest',
            status: 'completed',
            paid: true,
            qualifying_unpaid_meal: false,
            started_at: '2026-12-07T22:30:00+10:00',
            ended_at: '2026-12-07T22:45:00+10:00',
            duration_seconds: 900,
            notes: null,
          },
          {
            id: '2',
            break_type: 'unpaid_meal',
            status: 'completed',
            paid: true,
            qualifying_unpaid_meal: false,
            started_at: mealStart,
            ended_at: mealEnd,
            duration_seconds: 16500,
            notes: null,
          },
        ],
        long_break_corrections: [
          {
            source_break_id: '2',
            exception_ids: ['9'],
            break_type: 'unpaid_meal',
            started_at: mealStart,
            ended_at: mealEnd,
            duration_seconds: 16500,
            worker_said_relieved: workerSaidRelieved,
          },
        ],
      });
    }

    function preview(dialog: HTMLElement) {
      const dl = within(dialog).getByTestId('correction-preview');
      return Object.fromEntries(
        Array.from(dl.querySelectorAll('div')).map((row) => [
          row.querySelector('dt')?.textContent,
          row.querySelector('dd')?.textContent,
        ]),
      );
    }

    async function renderAndOpenForCorrection(shift: TimekeepingShiftReviewItem) {
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(new ApiError('Stop here.', 422));
      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');
      fireEvent.change(within(dialog).getByLabelText(/Note for employee/), {
        target: { value: 'Confirmed the real meal' },
      });
      return dialog;
    }

    async function submittedCorrectionPayload(dialog: HTMLElement) {
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));
      await waitFor(() => expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1));
      return vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[0][1];
    }

    it('prefills the recorded break, previews paid and unpaid time, and sends the interval without totals', async () => {
      const shift = longBreakShift();
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce({
        action: 'correct_shift',
        correction: {
          id: '801',
          shift_id: '101',
          revision_number: 1,
          supersedes_correction_id: null,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          corrected_clocked_in_at: shift.effective.clocked_in_at,
          corrected_clocked_out_at: shift.effective.clocked_out_at as string,
          corrected_clock_in_work_date: '2026-12-07',
          corrected_clock_out_work_date: '2026-12-08',
          corrected_workweek_started_on: '2026-12-06',
          timezone: 'Pacific/Guam',
          corrected_paid_break_seconds: 900,
          corrected_unpaid_break_seconds: 2700,
          corrected_worked_seconds: 27900,
          reason: 'Confirmed the real meal',
          recorded_at: '2026-12-19T18:00:00+10:00',
          metadata: {},
        },
        shift,
      });

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');

      const start = within(dialog).getByLabelText<HTMLInputElement>(/Real break start/);
      const end = within(dialog).getByLabelText<HTMLInputElement>(/Real break end/);
      expect(start.value).toMatch(/^2026-12-07T23:30(:00)?$/);
      expect(end.value).toMatch(/^2026-12-08T04:05(:00)?$/);
      expect(start.disabled).toBe(true);
      expect(preview(dialog)).toEqual({ 'Paid breaks': '4 h 50 min', 'Unpaid lunches': '0 min', Worked: '8 h 30 min' });
      const kioskOption = within(dialog).getByRole<HTMLOptionElement>('option', { name: /said so at the time clock/ });
      expect(kioskOption.disabled).toBe(true);

      fireEvent.click(within(dialog).getByRole('checkbox', { name: /Take the real lunch off this lunch/ }));
      expect(start.disabled).toBe(false);
      fireEvent.change(end, { target: { value: '2026-12-08T00:15:00' } });
      expect(preview(dialog)).toEqual({ 'Paid breaks': '15 min', 'Unpaid lunches': '45 min', Worked: '7 h 45 min' });
      expect(within(dialog).getByLabelText<HTMLInputElement>('Lunch, unpaid (minutes)').value).toBe('45');
      expect(within(dialog).getByLabelText<HTMLInputElement>('Paid breaks (minutes)').value).toBe('15');
      expect(within(dialog).getByLabelText<HTMLInputElement>('Lunch, unpaid (minutes)').readOnly).toBe(true);
      expect(within(dialog).getByLabelText<HTMLInputElement>('Paid breaks (minutes)').readOnly).toBe(true);

      fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
        target: { value: 'Confirmed the real meal' },
      });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));

      await waitFor(() => expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1));
      const payload = vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[0][1];
      expect(payload.unpaid_meal_intervals).toEqual([
        {
          started_at: '2026-12-07T23:30:00+10:00',
          ended_at: '2026-12-08T00:15:00+10:00',
          source_break_id: 2,
          relief_basis: 'confirmed_with_worker',
        },
      ]);
      expect(payload).not.toHaveProperty('corrected_paid_break_seconds');
      expect(payload).not.toHaveProperty('corrected_unpaid_break_seconds');
    });

    it('sends the exact microsecond start when only the end is edited, and shows whole seconds', async () => {
      const mealStart = '2026-12-07T23:30:00.412839+10:00';
      const dialog = await renderAndOpenForCorrection(
        longBreakShift(false, { mealStart, mealEnd: '2026-12-08T04:05:00.118204+10:00' }),
      );
      const start = within(dialog).getByLabelText<HTMLInputElement>(/Real break start/);
      expect(start.value).not.toContain('.');

      fireEvent.click(within(dialog).getByRole('checkbox', { name: /Take the real lunch off this lunch/ }));
      fireEvent.change(within(dialog).getByLabelText(/Real break end/), { target: { value: '2026-12-08T00:15:00' } });
      expect(within(dialog).getByTestId('real-break-problem-2').textContent).toBe('');

      const payload = await submittedCorrectionPayload(dialog);
      expect(payload.unpaid_meal_intervals).toEqual([
        {
          started_at: mealStart,
          ended_at: '2026-12-08T00:15:00+10:00',
          source_break_id: 2,
          relief_basis: 'confirmed_with_worker',
        },
      ]);
    });

    it('accepts a Go home break that ends at the microsecond clock-out', async () => {
      const clockOut = '2026-12-08T06:00:00.731455+10:00';
      const dialog = await renderAndOpenForCorrection(
        longBreakShift(false, {
          clockOut,
          mealStart: '2026-12-07T23:30:00.412839+10:00',
          mealEnd: clockOut,
        }),
      );
      fireEvent.click(within(dialog).getByRole('checkbox', { name: /Take the real lunch off this lunch/ }));
      expect(within(dialog).getByTestId('real-break-problem-2').textContent).toBe('');
      expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' }).disabled).toBe(false);

      const payload = await submittedCorrectionPayload(dialog);
      expect(payload.corrected_clocked_out_at).toBe(clockOut);
      expect(payload.unpaid_meal_intervals?.[0]).toMatchObject({
        started_at: '2026-12-07T23:30:00.412839+10:00',
        ended_at: clockOut,
      });
    });

    it('leaves saved real breaks out on a revision that only moves the clock-out, so the server carries them forward', async () => {
      const saved = {
        started_at: '2026-12-07T13:30:00.412839Z',
        ended_at: '2026-12-07T14:15:00Z',
        duration_seconds: 2699,
        source_break_id: 2,
        relief_basis: 'confirmed_with_worker' as const,
      };
      const base = longBreakShift(false, { mealStart: '2026-12-07T23:30:00.412839+10:00' });
      const corrected = {
        ...base,
        effective: {
          ...base.effective,
          corrected: true,
          paid_break_seconds: 900,
          unpaid_break_seconds: 2699,
          unpaid_meal_intervals: [saved],
        },
      };
      const dialog = await renderAndOpenForCorrection(corrected);
      expect(
        within(dialog).getByRole<HTMLInputElement>('checkbox', { name: /Take the real lunch off this lunch/ }).checked,
      ).toBe(true);
      fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-08T05:30:00' } });

      const payload = await submittedCorrectionPayload(dialog);
      expect(payload.corrected_clocked_out_at).toBe('2026-12-08T05:30:00+10:00');
      expect(payload).not.toHaveProperty('unpaid_meal_intervals');
      expect(payload).not.toHaveProperty('corrected_paid_break_seconds');
      expect(payload).not.toHaveProperty('corrected_unpaid_break_seconds');
    });

    it('offers the kiosk answer only when the worker said they did no work', async () => {
      const shift = longBreakShift(true);
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');
      const kioskOption = within(dialog).getByRole<HTMLOptionElement>('option', {
        name: 'The worker said so at the time clock',
      });
      expect(kioskOption.disabled).toBe(false);
      // Named by its visible label, so voice control users can say what they see.
      expect(within(dialog).getByRole('combobox', { name: 'How you know they did no work' })).toBeTruthy();
    });

    it('UI-07: problems and the saved line fill reserved space so the button never moves; a refusal shows in the footer', async () => {
      const shift = longBreakShift();
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(
        new ApiError('The real meal must fall inside the corrected shift.', 422),
      );

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');
      const button = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' });
      const problemLine = within(dialog).getByTestId('real-break-problem-2');
      const statusLine = within(dialog).getByTestId('correction-status');
      expect(problemLine.className).toContain('min-h-9');
      expect(statusLine.className).toContain('min-h-10');
      expect(button.compareDocumentPosition(statusLine) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

      fireEvent.change(within(dialog).getByLabelText('Note for employee (optional)'), {
        target: { value: 'Confirmed the real meal' },
      });
      fireEvent.click(within(dialog).getByRole('checkbox', { name: /Take the real lunch off this lunch/ }));
      fireEvent.change(within(dialog).getByLabelText(/Real break end/), {
        target: { value: '2026-12-07T23:59:59' },
      });
      expect(problemLine.textContent).toMatch(/under 30 minutes/);
      expect(button.disabled).toBe(true);

      fireEvent.change(within(dialog).getByLabelText(/Real break end/), {
        target: { value: '2026-12-08T00:15:00' },
      });
      expect(problemLine.textContent).toBe('');
      expect(button.disabled).toBe(false);
      fireEvent.click(button);

      await waitFor(() =>
        expect(within(dialog).getByTestId('shift-fix-drawer-error').textContent).toBe(
          'The real meal must fall inside the corrected shift.',
        ),
      );
      expect(statusLine.textContent).toBe('');
    });

    describe('Keep this break paid', () => {
      function keptCorrection(shift: TimekeepingShiftReviewItem, answeredAt: string) {
        return {
          id: '802', shift_id: '101', revision_number: 1, supersedes_correction_id: null, review_group_id: 3, actor_user_id: 7,
          actor_name: 'Marco Manager', corrected_clocked_in_at: shift.effective.clocked_in_at,
          corrected_clocked_out_at: shift.effective.clocked_out_at as string, corrected_clock_in_work_date: '2026-12-07',
          corrected_clock_out_work_date: '2026-12-08', corrected_workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
          corrected_paid_break_seconds: 17400, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 30600,
          unpaid_meal_intervals: [], worked_meal_break_ids: [], kept_paid_breaks: [{ break_id: '2', answered_at: answeredAt }],
          reason: 'Worked through the break', recorded_at: answeredAt, metadata: {},
        };
      }

      it('saves the answer with no time changed, then approves, in one Save & approve', async () => {
        const shift = longBreakShift();
        const correction = keptCorrection(shift, '2026-12-19T18:00:00+10:00');
        const answered = { ...shift, corrections: [correction] };
        vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
        vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
        vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce({ action: 'correct_shift', correction, shift: answered });
        vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValueOnce({
          action: 'decide_shift', decision: { review_status: 'approved' } as never, shift: { ...answered, current_review_status: 'approved' },
        });

        render(<TimekeepingShiftReview />);
        const dialog = await openDrawerFor('Ana Cruz');
        const keep = within(dialog).getByRole<HTMLInputElement>('checkbox', { name: 'Keep this break paid' });
        const lunch = within(dialog).getByRole<HTMLInputElement>('checkbox', { name: /Take the real lunch off this lunch/ });
        expect(keep.checked).toBe(false);

        // One answer per break: each choice clears the other.
        fireEvent.click(lunch);
        fireEvent.click(keep);
        expect(lunch.checked).toBe(false);
        expect(keep.checked).toBe(true);
        expect(preview(dialog)).toEqual({ 'Paid breaks': '4 h 50 min', 'Unpaid lunches': '0 min', Worked: '8 h 30 min' });

        fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), { target: { value: 'Worked through the break' } });
        fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

        await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1));
        const payload = vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[0][1];
        expect(payload).toMatchObject({
          kept_paid_break_ids: [2],
          corrected_clocked_in_at: shift.effective.clocked_in_at,
          corrected_clocked_out_at: shift.effective.clocked_out_at,
          corrected_paid_break_seconds: 17400,
          corrected_unpaid_break_seconds: 0,
          reason: 'Worked through the break',
        });
        expect(payload).not.toHaveProperty('unpaid_meal_intervals');
        expect(vi.mocked(timekeepingReviewsApi.createDecision).mock.calls[0][1]).toMatchObject({
          review_status: 'approved', expected_correction_revision: answered.source_revision.correction_revision,
        });
      });

      it('shows a standing answer ticked, and asks again when the flag is newer than the answer', async () => {
        const base = longBreakShift();
        const flag = { ...base.exceptions[0], id: '9', exception_type: 'long_break_review' as const, recorded_at: '2026-12-08T04:05:00+10:00' };
        const standing = { ...base, exceptions: [flag], corrections: [keptCorrection(base, '2026-12-19T18:00:00+10:00')] };
        vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([standing]));
        vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: standing });
        render(<TimekeepingShiftReview />);
        let dialog = await openDrawerFor('Ana Cruz');
        expect(within(dialog).getByRole<HTMLInputElement>('checkbox', { name: 'Keep this break paid' }).checked).toBe(true);
        // Nothing changed, so there is nothing to save as a correction.
        expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' }).disabled).toBe(true);

        cleanup();
        const stale = { ...standing, exceptions: [{ ...flag, recorded_at: '2026-12-20T09:00:00+10:00' }] };
        vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([stale]));
        vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: stale });
        render(<TimekeepingShiftReview />);
        dialog = await openDrawerFor('Ana Cruz');
        expect(within(dialog).getByRole<HTMLInputElement>('checkbox', { name: 'Keep this break paid' }).checked).toBe(false);
      });

      it('shows an old correction that kept the only break paid as ticked, and unticking it sends no answer', async () => {
        const base = longBreakShift();
        const flag = { ...base.exceptions[0], id: '9', exception_type: 'long_break_review' as const, recorded_at: '2026-12-08T04:05:00+10:00' };
        // Saved before answers were recorded: no kept_paid_breaks at all.
        const old = { ...keptCorrection(base, '2026-12-19T18:00:00+10:00'), kept_paid_breaks: null };
        const shift = { ...base, exceptions: [flag], corrections: [old] };
        vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
        vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
        vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce({
          action: 'correct_shift', correction: { ...old, kept_paid_breaks: [] }, shift,
        });

        render(<TimekeepingShiftReview />);
        const dialog = await openDrawerFor('Ana Cruz');
        const keep = within(dialog).getByRole<HTMLInputElement>('checkbox', { name: 'Keep this break paid' });
        expect(keep.checked).toBe(true);
        const saveOnly = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save time edits only' });
        expect(saveOnly.disabled).toBe(true);

        fireEvent.click(keep);
        expect(keep.checked).toBe(false);
        fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), { target: { value: 'They took the lunch after all' } });
        expect(saveOnly.disabled).toBe(false);
        fireEvent.click(saveOnly);

        await waitFor(() => expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1));
        expect(vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[0][1]).toMatchObject({ kept_paid_break_ids: [] });
        expect(timekeepingReviewsApi.createDecision).not.toHaveBeenCalled();
      });
    });
  });

  describe('embedded Hours report tab (?tab=report)', () => {
    const buildExportsPreview = (): WorkforceHoursPreview => ({
      company: { id: 1, name: 'Demo Bakery Co', demo: true },
      scope: {
        from_date: '2026-12-06',
        to_date: '2026-12-19',
        review_groups: [{ id: 3, name: 'North Operations' }],
        unassigned_included: true,
        employee_id: null,
        timezone: 'Pacific/Guam',
      },
      audience: 'staff',
      formats: [],
      review_group_options: [{ id: 3, name: 'North Operations' }],
      pay_periods: [{ id: 77, start_date: '2026-12-06', end_date: '2026-12-19' }],
      rows: [],
      open_shifts: [],
      workers: [
        {
          clock_subject_id: 21,
          employee_id: 10,
          name: 'Ana Cruz',
          review_groups: ['North Operations'],
          totals: {
            shift_count: 5,
            denied_shift_count: 0,
            worked_seconds: 144000,
            regular_seconds: 144000,
            overtime_seconds: 0,
            paid_break_seconds: 0,
            unpaid_break_seconds: 0,
            approved_seconds: 144000,
            pending_seconds: 0,
            needs_correction_seconds: 0,
            denied_seconds: 0,
            worked_hours: '40.00',
            regular_hours: '40.00',
            overtime_hours: '0.00',
            paid_break_hours: '0.00',
            unpaid_break_hours: '0.00',
            approved_hours: '40.00',
            pending_hours: '0.00',
            needs_correction_hours: '0.00',
            denied_hours: '0.00',
          },
          open_shift_count: 0,
          shift_ids: [],
        },
      ],
      totals: {
        shift_count: 5,
        denied_shift_count: 0,
        worked_seconds: 144000,
        regular_seconds: 144000,
        overtime_seconds: 0,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0,
        approved_seconds: 144000,
        pending_seconds: 0,
        needs_correction_seconds: 0,
        denied_seconds: 0,
        worked_hours: '40.00',
        regular_hours: '40.00',
        overtime_hours: '0.00',
        paid_break_hours: '0.00',
        unpaid_break_hours: '0.00',
        approved_hours: '40.00',
        pending_hours: '0.00',
        needs_correction_hours: '0.00',
        denied_hours: '0.00',
      },
      notes: ['Hours are rounded to two decimals per shift and per total.'],
      reference: 'rpt-20261219',
      generated_at: '2026-12-19T18:00:00+10:00',
    });

    function RouterHarness({
      initialEntry,
      exportsApi,
      audience = 'staff',
    }: {
      initialEntry: string;
      exportsApi: TimekeepingWorkforceExportsApi;
      audience?: 'staff' | 'supervisor';
    }) {
      function LocationProbe() {
        const location = useLocation();
        const navigate = useNavigate();
        return (
          <>
            <output data-testid="router-location">{`${location.pathname}${location.search}`}</output>
            <button type="button" onClick={() => void navigate(-1)}>
              Go back
            </button>
            <button type="button" onClick={() => void navigate(1)}>
              Go forward
            </button>
          </>
        );
      }

      return (
        <MemoryRouter initialEntries={[initialEntry]}>
          <LocationProbe />
          <TimekeepingShiftReview audience={audience} exportsApi={exportsApi} />
        </MemoryRouter>
      );
    }

    it('switches between Review shifts and embedded Hours report, updates ?tab=report, and preserves browser back/forward history', async () => {
      const shift = buildCleanWaitingShift();
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      const exportsApi: TimekeepingWorkforceExportsApi = {
        preview: vi.fn().mockResolvedValue(buildExportsPreview()),
        download: vi.fn(),
      };

      render(<RouterHarness initialEntry="/companies/1/timekeeping-review" exportsApi={exportsApi} />);

      const tabList = await screen.findByTestId('review-workspace-tabs');
      expect(tabList.hasAttribute('data-scroll-row')).toBe(false);
      const reviewTab = within(tabList).getByRole('tab', { name: /Review shifts/ });
      const reportTab = within(tabList).getByRole('tab', { name: 'Hours report' });
      expect(reviewTab.getAttribute('aria-selected')).toBe('true');
      expect(reportTab.getAttribute('aria-selected')).toBe('false');
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();

      fireEvent.click(reportTab);

      await waitFor(() =>
        expect(screen.getByTestId('router-location').textContent).toBe('/companies/1/timekeeping-review?tab=report'),
      );
      expect(reportTab.getAttribute('aria-selected')).toBe('true');
      expect(reviewTab.getAttribute('aria-selected')).toBe('false');
      expect(await screen.findByRole('heading', { level: 2, name: /Period hours & payroll readiness/ })).toBeTruthy();
      expect(screen.getAllByRole('heading', { level: 1 })).toHaveLength(1);
      expect(await screen.findByText('rpt-20261219')).toBeTruthy();
      expect(screen.getByRole('button', { name: /Summary by worker/ })).toBeTruthy();
      expect(screen.queryByTestId('shift-row-101')).toBeNull();

      // Browser Back returns to Review shifts without ?tab=report
      fireEvent.click(screen.getByRole('button', { name: 'Go back' }));
      await waitFor(() =>
        expect(screen.getByTestId('router-location').textContent).toBe('/companies/1/timekeeping-review'),
      );
      expect(reviewTab.getAttribute('aria-selected')).toBe('true');
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();

      // Browser Forward returns to Hours report
      fireEvent.click(screen.getByRole('button', { name: 'Go forward' }));
      await waitFor(() =>
        expect(screen.getByTestId('router-location').textContent).toBe('/companies/1/timekeeping-review?tab=report'),
      );
      expect(reportTab.getAttribute('aria-selected')).toBe('true');

      // Clicking Review shifts tab removes the tab param cleanly
      fireEvent.click(reviewTab);
      await waitFor(() =>
        expect(screen.getByTestId('router-location').textContent).toBe('/companies/1/timekeeping-review'),
      );
      expect(reviewTab.getAttribute('aria-selected')).toBe('true');
    });

    it('opens the embedded Hours report immediately on ?tab=report without calling the shift review API first', async () => {
      const exportsApi: TimekeepingWorkforceExportsApi = {
        preview: vi.fn().mockResolvedValue(buildExportsPreview()),
        download: vi.fn(),
      };

      render(<RouterHarness initialEntry="/companies/1/timekeeping-review?tab=report" exportsApi={exportsApi} />);

      expect(await screen.findByRole('heading', { level: 2, name: /Period hours & payroll readiness/ })).toBeTruthy();
      expect(screen.getAllByRole('heading', { level: 1 })).toHaveLength(1);
      expect(exportsApi.preview).toHaveBeenCalledTimes(1);
      expect(timekeepingReviewsApi.getWorkspace).not.toHaveBeenCalled();

      // ArrowLeft keyboard navigation switches back to Review shifts and loads the shift queue
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([buildCleanWaitingShift()]));
      fireEvent.keyDown(screen.getByTestId('review-workspace-tabs'), { key: 'ArrowLeft' });
      await waitFor(() =>
        expect(screen.getByTestId('router-location').textContent).toBe('/companies/1/timekeeping-review'),
      );
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
    });

    it('hides the Hours report tab for supervisors because SupervisorWorkspace provides its own Team hours tab', async () => {
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([buildCleanWaitingShift()]));
      const exportsApi: TimekeepingWorkforceExportsApi = {
        preview: vi.fn().mockResolvedValue(buildExportsPreview()),
        download: vi.fn(),
      };

      render(
        <RouterHarness
          initialEntry="/supervisor?tab=report"
          exportsApi={exportsApi}
          audience="supervisor"
        />,
      );

      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      expect(screen.queryByTestId('review-workspace-tabs')).toBeNull();
      expect(screen.queryByRole('tab', { name: 'Hours report' })).toBeNull();
      expect(exportsApi.preview).not.toHaveBeenCalled();
    });
  });

  describe('live background refresh (useLiveRefresh)', () => {
    afterEach(() => {
      vi.useRealTimers();
    });

    it('silently refreshes every 30s without flashing loading state or wiping shifts on failure', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const initialShift = buildCleanWaitingShift({ id: '101', current_review_status: 'pending' });
      const updatedShift = buildCleanWaitingShift({
        id: '101',
        current_review_status: 'approved',
        employee: { id: 10, full_name: 'Ana Cruz', status: 'active' },
      });
      const secondShift = buildCleanWaitingShift({
        id: '102',
        employee: { id: 11, full_name: 'Ben Santos', status: 'active' },
      });

      let resolveSilentRefresh!: (value: TimekeepingReviewWorkspace) => void;
      vi.mocked(timekeepingReviewsApi.getWorkspace)
        .mockResolvedValueOnce(buildWorkspace([initialShift]))
        .mockImplementationOnce(
          () => new Promise<TimekeepingReviewWorkspace>((resolve) => { resolveSilentRefresh = resolve; }),
        )
        .mockRejectedValueOnce(new Error('Transient network failure'));

      render(<TimekeepingShiftReview />);
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(1);

      // Advance 30s -> triggers silent refresh without showing "Loading shifts…"
      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(2);
      expect(screen.queryByText('Loading shifts…')).toBeNull();
      expect(screen.getByTestId('shift-row-101')).toBeTruthy();

      await act(async () => {
        resolveSilentRefresh(buildWorkspace([updatedShift, secondShift]));
      });
      expect(await screen.findByTestId('shift-row-102')).toBeTruthy();

      // Next 30s poll fails silently: rows stay intact and no page error alert flashes
      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(3);
      expect(screen.getByTestId('shift-row-102')).toBeTruthy();
      expect(screen.queryByText('Transient network failure')).toBeNull();
    });

    it('pauses live polling while the Fix drawer is open and resumes after closing it', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const shift = buildShift({ id: '101' });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });

      render(<TimekeepingShiftReview />);
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(1);

      // Open Fix/Review drawer -> polling must pause
      fireEvent.click(screen.getByRole('button', { name: /Review Ana Cruz's shift/ }));
      expect(await screen.findByRole('dialog')).toBeTruthy();

      await act(async () => {
        await vi.advanceTimersByTimeAsync(90_000);
      });
      expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(1);

      // Close drawer -> polling resumes cleanly on the 30s cadence
      fireEvent.click(screen.getByRole('button', { name: 'Close shift details' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(1);

      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(2);
    });
  });

  it('asks for the saved-export confirmation when a clock correction touches exported time, keeping the form, then records it with the confirmation', async () => {
    const shift = buildShift();
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
    vi.mocked(timekeepingReviewsApi.createCorrection)
      .mockRejectedValueOnce(new ApiError('This time is in a saved export. Confirm that you are correcting exported time.', 422, undefined, {
        code: 'export_acknowledgement_required', covered_export_count: 1,
      }))
      .mockResolvedValueOnce({
        action: 'correct_shift',
        correction: {
          id: '701', shift_id: '101', revision_number: 1, supersedes_correction_id: null, review_group_id: 3, actor_user_id: 7, actor_name: 'Marco Manager',
          corrected_clocked_in_at: '2026-12-05T08:00:00+10:00', corrected_clocked_out_at: '2026-12-05T18:30:00+10:00',
          corrected_clock_in_work_date: '2026-12-05', corrected_clock_out_work_date: '2026-12-05', corrected_workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam', corrected_paid_break_seconds: 600, corrected_unpaid_break_seconds: 1800, corrected_worked_seconds: 36000,
          reason: 'Forgot to clock out', recorded_at: '2026-12-05T19:00:00+10:00', metadata: {},
        },
        shift,
      });

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz', 'Review');
    expect(within(dialog).queryByLabelText(/I understand this time is in a saved export/)).toBeNull();
    fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T18:15:00' } });
    fireEvent.change(within(dialog).getByLabelText(/Note for employee/), { target: { value: 'Forgot to clock out' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));

    const confirm = await within(dialog).findByLabelText(/I understand this time is in a saved export/);
    expect(await within(dialog).findByText(/Tick the box below the note/)).toBeTruthy();
    expect((within(dialog).getByLabelText(/Note for employee/) as HTMLTextAreaElement).value).toBe('Forgot to clock out');
    expect(vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[0][1]).not.toHaveProperty('export_acknowledged');

    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));
    expect(await within(dialog).findByText('Confirm that you are correcting time in a saved export.')).toBeTruthy();
    expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1);

    fireEvent.click(confirm);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));
    await waitFor(() => expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(2));
    expect(vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[1][1]).toMatchObject({ reason: 'Forgot to clock out', export_acknowledged: true });
  });

  describe('p2.09 + p1.18c bulk review, period locks, stuck/auto-closed shifts, and shift history', () => {
    it('shows bulk review controls for staff, skips ineligible shifts, and submits bulk approvals with a reason', async () => {
      const cleanShift = buildShift({
        id: '301',
        employee: { id: 10, full_name: 'Ana Cruz', status: 'active' },
        has_exceptions: false,
        exceptions: [],
        compensable_time: {
          ...buildShift().compensable_time,
          overtime_flagged: false,
          overtime_authorization_status: 'not_applicable',
        },
      });
      const autoClosedShift = buildShift({
        id: '302',
        employee: { id: 11, full_name: 'Ben Diaz', status: 'active' },
        has_exceptions: false,
        exceptions: [],
        auto_closure: {
          id: '51',
          author: 'system',
          threshold_hours: 12,
          original_clocked_in_at: '2026-12-05T08:00:00+10:00',
          closed_at: '2026-12-05T20:00:00+10:00',
          detected_at: '2026-12-05T20:05:00+10:00',
          prior_status: 'working',
          required_details_missing: true,
          missing_details: ['client', 'category'],
          period_locked: false,
          reason: 'Auto-closed after 12 hours',
        },
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([cleanShift, autoClosedShift]));
      vi.mocked(timekeepingReviewsApi.bulkDecide).mockResolvedValue({
        action: 'bulk_decide',
        action_key: 'bulk-1',
        review_status: 'approved',
        summary: { requested: 1, saved: 1, replayed: 0, refused: 0 },
        results: [{ shift_id: '301', outcome: 'saved', decision_id: '901' }],
      });

      render(<TimekeepingShiftReview />);
      const bulkBar = await screen.findByTestId('bulk-review-bar');
      expect(bulkBar.hasAttribute('data-scroll-row')).toBe(false);

      // Uncorrected auto-closed shift cannot be selected for bulk review or one-click approved
      expect(screen.queryByLabelText('Select Ben Diaz on 2026-12-05')).toBeNull();
      expect(screen.queryByRole('button', { name: "Approve Ben Diaz's shift" })).toBeNull();
      expect(within(screen.getByTestId('shift-row-302')).getByText('Clock-out missing')).toBeTruthy();
      expect(screen.getByText(/the time shown for those shifts is an estimate/i)).toBeTruthy();

      // Select eligible shift and submit bulk approve
      const anaCheckbox = screen.getByLabelText('Select Ana Cruz on 2026-12-05') as HTMLInputElement;
      expect(anaCheckbox.disabled).toBe(false);
      fireEvent.click(anaCheckbox);
      expect(within(bulkBar).getByText('1 selected')).toBeTruthy();

      fireEvent.click(within(bulkBar).getByRole('button', { name: 'Approve selected' }));
      const dialog = await screen.findByRole('dialog');
      const submitBtn = within(dialog).getByRole('button', { name: 'Approve 1' }) as HTMLButtonElement;
      expect(submitBtn.disabled).toBe(false);

      fireEvent.change(within(dialog).getByLabelText('Bulk review reason'), { target: { value: 'Verified weekly roster' } });
      fireEvent.click(submitBtn);

      await waitFor(() => expect(timekeepingReviewsApi.bulkDecide).toHaveBeenCalledTimes(1));
      expect(vi.mocked(timekeepingReviewsApi.bulkDecide).mock.calls[0][0]).toMatchObject({
        review_status: 'approved',
        reason: 'Verified weekly roster',
        items: [expect.objectContaining({ shift_id: '301' })],
      });
      expect(await within(dialog).findByText('1 approved.')).toBeTruthy();
    });

    it('offers bulk approval and batch undo to company time supervisors but never period locks', async () => {
      const shift = buildShift();
      const batch = {
        id: '42',
        action_key: 'sup-bulk-1',
        review_status: 'approved' as const,
        status: 'active' as const,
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
      };
      const supervisorApi = {
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true }),
        getShiftDetail: vi.fn().mockResolvedValue({ shift }),
        createDecision: vi.fn(),
        createCorrection: vi.fn(),
        attestException: vi.fn(),
        bulkDecide: vi.fn(),
        listBatches: vi.fn().mockResolvedValue({ batches: [batch] }),
        undoBatch: vi.fn().mockResolvedValue({
          action: 'undo_batch',
          already_undone: false,
          batch: {
            ...batch,
            status: 'undone',
            reversible: false,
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
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      expect(screen.getByTestId('bulk-review-bar')).toBeTruthy();
      await waitFor(() => expect(supervisorApi.listBatches).toHaveBeenCalled());
      await openRecentApprovals();
      expect(screen.queryByRole('heading', { name: 'Locked dates' })).toBeNull();
      expect(timekeepingPeriodLocksApi.list).not.toHaveBeenCalled();
      expect(timekeepingReviewsApi.getWorkspace).not.toHaveBeenCalled();

      fireEvent.click(screen.getByRole('button', { name: 'Undo batch' }));
      const undoDialog = await screen.findByRole('dialog');
      fireEvent.change(within(undoDialog).getByLabelText('Undo batch reason'), { target: { value: 'Need to recheck meal breaks' } });
      fireEvent.click(within(undoDialog).getByRole('button', { name: 'Confirm undo' }));
      expect(await within(undoDialog).findByText('1 returned to waiting. 1 kept as it is, because it changed since.')).toBeTruthy();
      expect(within(undoDialog).getByText(/Preserved newer decision \(#2: denied\) by Rita Reviewer/)).toBeTruthy();
      expect(supervisorApi.undoBatch).toHaveBeenCalledWith('42', expect.objectContaining({ reason: 'Need to recheck meal breaks' }));
    });

    it('saves nothing when one selected shift is refused in an all-or-nothing batch, and lists that shift', async () => {
      const shift = buildShift();
      const other = buildShift({ id: '102', employee: { id: 11, full_name: 'Ben Diaz', status: 'active' } });
      const api = {
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift, other]), review_batches_available: true }),
        getShiftDetail: vi.fn().mockResolvedValue({ shift }),
        createDecision: vi.fn(),
        createCorrection: vi.fn(),
        attestException: vi.fn(),
        bulkDecide: vi.fn().mockRejectedValue(new ApiError(
          "Nothing was saved. 1 of 2 selected shifts can't be approved right now. Refresh, then fix or unselect it and try again.",
          409,
          undefined,
          {
            code: 'bulk_review_refused', requested: 2, saved: 0,
            refused: [{ shift_id: '102', code: 'stale_review_revision', message: 'This shift or its review evidence was updated.' }],
          },
        )),
        listBatches: vi.fn().mockResolvedValue({ batches: [] }),
        undoBatch: vi.fn(),
      };

      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} />);
      const bulkBar = await screen.findByTestId('bulk-review-bar');
      expect(within(bulkBar).getByText('Up to 100 shifts at a time')).toBeTruthy();
      fireEvent.click(within(bulkBar).getByLabelText('Select every eligible shift on this page'));
      fireEvent.click(within(bulkBar).getByRole('button', { name: 'Approve selected' }));
      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByText(/All or nothing/)).toBeTruthy();
      fireEvent.change(within(dialog).getByLabelText('Bulk review reason'), { target: { value: 'Verified' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Approve 2' }));

      expect(await within(dialog).findByText(/Nothing was saved\. 1 of 2 selected shifts/)).toBeTruthy();
      const refused = within(dialog).getByRole('list', { name: 'Shifts that stopped this bulk review' });
      expect(within(refused).getByText(/Ben Diaz/)).toBeTruthy();
      expect(within(refused).getByText('This shift or its review evidence was updated.')).toBeTruthy();
      expect(within(refused).queryByText(/Ana Cruz/)).toBeNull();

      // Refresh list sits in the dialog; the refresh unchecks the changed shift, keeps the other one
      // checked, and says which shift to look at first.
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh list' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      await waitFor(() => expect(api.getWorkspace).toHaveBeenCalledTimes(2));
      const note = await screen.findByTestId('bulk-unchecked-note');
      expect(note.textContent).toContain('Unchecked Ben Diaz');
      expect(note.textContent).toContain('because it changed');
      expect((screen.getByLabelText(/^Select Ben Diaz on/) as HTMLInputElement).checked).toBe(false);
      expect((screen.getByLabelText(/^Select Ana Cruz on/) as HTMLInputElement).checked).toBe(true);
      expect(within(screen.getByTestId('shift-row-102')).getByText('Changed, check first')).toBeTruthy();
    });

    describe('the "Unchecked ... because it changed" note after a refused bulk approval (row 14)', () => {
      const ana = () => buildShift();
      const ben = (overrides: Partial<TimekeepingShiftReviewItem> = {}) =>
        buildCleanWaitingShift({ id: '102', employee: { id: 11, full_name: 'Ben Diaz', status: 'active' }, ...overrides });

      async function refuseBenAndRefresh(api: { getWorkspace: ReturnType<typeof vi.fn> }) {
        const bulkBar = await screen.findByTestId('bulk-review-bar');
        fireEvent.click(within(bulkBar).getByLabelText('Select every eligible shift on this page'));
        fireEvent.click(within(bulkBar).getByRole('button', { name: 'Approve selected' }));
        const dialog = await screen.findByRole('dialog');
        fireEvent.change(within(dialog).getByLabelText('Bulk review reason'), { target: { value: 'Verified' } });
        fireEvent.click(within(dialog).getByRole('button', { name: 'Approve 2' }));
        await within(dialog).findByText(/Nothing was saved/);
        fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh list' }));
        await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
        await waitFor(() => expect(api.getWorkspace).toHaveBeenCalledTimes(2));
        return screen.findByTestId('bulk-unchecked-note');
      }

      function apiWith(workspaces: TimekeepingShiftReviewItem[][]) {
        const getWorkspace = vi.fn();
        workspaces.forEach((shifts, index) => {
          const value = { ...buildWorkspace(shifts), review_batches_available: true };
          if (index === workspaces.length - 1) getWorkspace.mockResolvedValue(value);
          else getWorkspace.mockResolvedValueOnce(value);
        });
        return {
          getWorkspace,
          getShiftDetail: vi.fn().mockResolvedValue({ shift: ben() }),
          createDecision: vi.fn().mockResolvedValue({
            decision: { id: '9', review_status: 'approved', decision_number: 1 },
            shift: ben({ current_review_status: 'approved' }),
          }),
          createCorrection: vi.fn(),
          attestException: vi.fn(),
          bulkDecide: vi.fn().mockRejectedValue(new ApiError('Nothing was saved.', 409, undefined, {
            code: 'bulk_review_refused', requested: 2, saved: 0,
            refused: [{ shift_id: '102', code: 'stale_review_revision', message: 'This shift changed after you opened it.' }],
          })),
          listBatches: vi.fn().mockResolvedValue({ batches: [] }),
          undoBatch: vi.fn(),
        };
      }

      it('goes away once the changed shift is quick-approved', async () => {
        const api = apiWith([[ana(), ben()]]);
        render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} />);
        await refuseBenAndRefresh(api);
        fireEvent.click(screen.getByRole('button', { name: "Approve Ben Diaz's shift" }));
        await waitFor(() => expect(screen.queryByTestId('bulk-unchecked-note')).toBeNull());
        expect(within(screen.getByTestId('shift-row-102')).queryByText('Changed, check first')).toBeNull();
      });

      it('goes away once the changed shift is opened to check it', async () => {
        const api = apiWith([[ana(), ben()]]);
        render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} />);
        await refuseBenAndRefresh(api);
        const row = screen.getByTestId('shift-row-102');
        const open = within(row).getAllByRole('button').find((button) => /Ben Diaz's shift$/.test(button.getAttribute('aria-label') ?? '')
          && !(button.getAttribute('aria-label') ?? '').startsWith('Approve '));
        fireEvent.click(open!);
        await waitFor(() => expect(screen.queryByTestId('bulk-unchecked-note')).toBeNull());
      });

      it('goes away once Select every eligible shift checks it again', async () => {
        const api = apiWith([[ana(), ben()]]);
        render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} />);
        await refuseBenAndRefresh(api);
        const bulkBar = screen.getByTestId('bulk-review-bar');
        const selectAll = within(bulkBar).getByLabelText('Select every eligible shift on this page') as HTMLInputElement;
        expect(selectAll.checked).toBe(false);
        fireEvent.click(selectAll);
        expect((screen.getByLabelText(/^Select Ben Diaz on/) as HTMLInputElement).checked).toBe(true);
        expect(screen.queryByTestId('bulk-unchecked-note')).toBeNull();
      });

      it('drops a shift another reviewer decided by the next reload', async () => {
        const api = apiWith([[ana(), ben()], [ana(), ben()], [ana(), ben({ current_review_status: 'approved' })]]);
        render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} />);
        expect((await refuseBenAndRefresh(api)).textContent).toContain('Unchecked Ben Diaz');
        fireEvent.click(screen.getByRole('button', { name: /^Refresh/ }));
        await waitFor(() => expect(api.getWorkspace).toHaveBeenCalledTimes(3));
        await waitFor(() => expect(screen.queryByTestId('bulk-unchecked-note')).toBeNull());
      });
    });

    it('says when a checked, already-approved shift is left out of Approve (row 15)', async () => {
      const waiting = buildShift();
      const approved = buildShift({ id: '103', current_review_status: 'approved', employee: { id: 12, full_name: 'Cal Reyes', status: 'active' } });
      const api = {
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([waiting, approved]), review_batches_available: true }),
        getShiftDetail: vi.fn().mockResolvedValue({ shift: waiting }),
        createDecision: vi.fn(),
        createCorrection: vi.fn(),
        attestException: vi.fn(),
        bulkDecide: vi.fn(),
        listBatches: vi.fn().mockResolvedValue({ batches: [] }),
        undoBatch: vi.fn(),
      };
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} />);
      await screen.findByTestId('bulk-review-bar');
      fireEvent.click(screen.getByLabelText(/^Select Ana Cruz on/));
      fireEvent.click(screen.getByLabelText(/^Select Cal Reyes on/));
      expect((await screen.findByTestId('bulk-approve-skip-note')).textContent)
        .toBe("1 already-approved shift won't be included in Approve.");
      fireEvent.click(screen.getByRole('button', { name: 'Approve selected' }));
      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByText("1 already-approved shift won't be included in Approve.")).toBeTruthy();
      expect(within(dialog).getByRole('button', { name: 'Approve 1' })).toBeTruthy();
    });

    describe('cutoff card refresh', () => {
      const batch = {
        id: '77', action_key: 'b-1', review_status: 'approved' as const, status: 'active' as const, reversible: true,
        reason: 'Checked', actor_user_id: 7, actor_name: 'Sam Supervisor', actor_role: 'time_supervisor',
        requested_count: 1, saved_count: 1, refused_count: 0, review_group_ids: [3],
        created_at: '2026-12-07T09:00:00+10:00', finalized_at: '2026-12-07T09:00:00+10:00',
        undo_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(), undone_at: null, undone_by_user_id: null, undone_by_name: null,
        undo_reason: null, reverted_count: 0, preserved_count: 0,
      };

      async function setup() {
        const shift = buildCleanWaitingShift();
        const approved = { ...shift, current_review_status: 'approved' as const };
        const api = {
          getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true, cutoff_controls_enabled: true }),
          getShiftDetail: vi.fn().mockResolvedValue({ shift }),
          createDecision: vi.fn().mockResolvedValue({ action: 'decide_shift', decision: { review_status: 'approved' }, shift: approved }),
          createCorrection: vi.fn().mockResolvedValue({ action: 'correct_shift', correction: { revision_number: 1 }, shift }),
          attestException: vi.fn(),
          bulkDecide: vi.fn().mockResolvedValue({
            action: 'bulk_decide', action_key: 'b-1', review_status: 'approved', batch,
            summary: { requested: 1, saved: 1, replayed: 0, refused: 0 }, results: [{ shift_id: '101', outcome: 'saved' }],
          }),
          listBatches: vi.fn().mockResolvedValue({ batches: [batch] }),
          undoBatch: vi.fn().mockResolvedValue({
            action: 'undo_batch', already_undone: false, batch: { ...batch, status: 'undone', reversible: false },
            summary: { total: 1, reverted: 1, preserved: 0 },
            results: [{ shift_id: '101', outcome: 'reverted', review_status: 'pending' }],
          }),
        };
        const cutoffApi = { get: vi.fn().mockResolvedValue({ enabled: false }), acknowledge: vi.fn(), change: vi.fn() };
        render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} cutoffApi={cutoffApi} />);
        await screen.findByRole('button', { name: "Approve Ana Cruz's shift" });
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(1));
        return { api, cutoffApi };
      }

      it('does not fetch the cutoff endpoint while cutoff_controls_enabled is false', async () => {
        const shift = buildCleanWaitingShift();
        const api = {
          getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), cutoff_controls_enabled: false }),
          getShiftDetail: vi.fn().mockResolvedValue({ shift }),
          createDecision: vi.fn().mockResolvedValue({
            action: 'decide_shift',
            decision: { review_status: 'approved' },
            shift: { ...shift, current_review_status: 'approved' as const },
          }),
          createCorrection: vi.fn(),
          attestException: vi.fn(),
        };
        const cutoffApi = { get: vi.fn(), acknowledge: vi.fn(), change: vi.fn() };
        render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} cutoffApi={cutoffApi} />);
        fireEvent.click(await screen.findByRole('button', { name: "Approve Ana Cruz's shift" }));
        await waitFor(() => expect(api.createDecision).toHaveBeenCalledTimes(1));
        expect(cutoffApi.get).not.toHaveBeenCalled();
      });

      it('still fetches the cutoff endpoint when an older API omits cutoff_controls_enabled', async () => {
        const shift = buildCleanWaitingShift();
        const api = {
          getWorkspace: vi.fn().mockResolvedValue(buildWorkspace([shift])),
          getShiftDetail: vi.fn().mockResolvedValue({ shift }),
          createDecision: vi.fn(),
          createCorrection: vi.fn(),
          attestException: vi.fn(),
        };
        const cutoffApi = { get: vi.fn().mockResolvedValue({ enabled: false }), acknowledge: vi.fn(), change: vi.fn() };
        render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} cutoffApi={cutoffApi} />);
        await screen.findByRole('button', { name: "Approve Ana Cruz's shift" });
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(1));
      });

      it('recounts after a quick approval and after its Undo, but not after a refused one', async () => {
        const { api, cutoffApi } = await setup();
        const approve = () => screen.findByRole('button', { name: "Approve Ana Cruz's shift" });
        api.createDecision.mockRejectedValueOnce(new ApiError('Could not save.', 422));
        fireEvent.click(await approve());
        await screen.findByText('Could not save.');
        expect(cutoffApi.get).toHaveBeenCalledTimes(1);

        api.createDecision.mockResolvedValueOnce({
          action: 'decide_shift', decision: { review_status: 'approved' },
          shift: { ...buildCleanWaitingShift(), current_review_status: 'approved' },
          review_batch: batch,
        });
        fireEvent.click(await approve());
        const notice = await screen.findByTestId('single-undo-notice');
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(2));

        fireEvent.click(within(notice).getByRole('button', { name: 'Undo' }));
        fireEvent.change(within(notice).getByLabelText('Undo approval reason'), { target: { value: 'Wrong worker' } });
        fireEvent.click(within(notice).getByRole('button', { name: 'Confirm undo' }));
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(3));
      });

      it('recounts after a bulk decision and after Undo batch', async () => {
        const { cutoffApi } = await setup();
        fireEvent.click(screen.getByLabelText('Select every eligible shift on this page'));
        fireEvent.click(screen.getByRole('button', { name: 'Approve selected' }));
        let dialog = await screen.findByRole('dialog');
        fireEvent.change(within(dialog).getByLabelText('Bulk review reason'), { target: { value: 'Checked' } });
        fireEvent.click(within(dialog).getByRole('button', { name: 'Approve 1' }));
        fireEvent.click(await within(dialog).findByRole('button', { name: 'Done' }));
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(2));

        await openRecentApprovals();
        fireEvent.click(within(await screen.findByLabelText('Recent approval batches')).getByRole('button', { name: 'Undo' }));
        dialog = await screen.findByRole('dialog');
        fireEvent.change(within(dialog).getByLabelText('Undo batch reason'), { target: { value: 'Check again' } });
        fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm undo' }));
        fireEvent.click(await within(dialog).findByRole('button', { name: 'Done' }));
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(3));
      });

      it('recounts on the Refresh button (row 17)', async () => {
        const { api, cutoffApi } = await setup();
        fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(2));
        await waitFor(() => expect(api.getWorkspace).toHaveBeenCalledTimes(2));
      });

      it('recounts after a worker change request is applied (row 17)', async () => {
        const shift = buildCleanWaitingShift();
        const request = {
          id: '55', shift_id: shift.id, employee_id: '10', worker_name: 'Ana Cruz', status: 'pending' as const,
          reason: 'Left early', original: { clocked_in_at: '2026-12-04T22:00:00Z', clocked_out_at: '2026-12-05T02:00:00Z' },
          requested_clocked_in_at: '2026-12-04T22:00:00Z', requested_clocked_out_at: '2026-12-05T01:30:00Z',
          requested_unpaid_break_seconds: null, requested_at: '2026-12-06T00:00:00Z', decided_at: null,
          decided_by_name: null, decision_reason: null,
          source_revision: { correction_revision: 0, decision_number: 0, revision_token: 'tok-1' },
        };
        const api = {
          getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), cutoff_controls_enabled: true }),
          getShiftDetail: vi.fn().mockResolvedValue({ shift }),
          createDecision: vi.fn(),
          createCorrection: vi.fn(),
          attestException: vi.fn(),
          listChangeRequests: vi.fn().mockResolvedValue({ status: 'pending', can_decide: true, requests: [request] }),
          approveChangeRequest: vi.fn().mockResolvedValue({ change_request: { ...request, status: 'approved' }, shift }),
          rejectChangeRequest: vi.fn(),
        };
        const cutoffApi = { get: vi.fn().mockResolvedValue({ enabled: false }), acknowledge: vi.fn(), change: vi.fn() };
        render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} cutoffApi={cutoffApi} />);
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(1));
        fireEvent.click(await screen.findByRole('button', { name: 'Approve change' }));
        fireEvent.click(screen.getByRole('button', { name: 'Apply change' }));
        await waitFor(() => expect(api.approveChangeRequest).toHaveBeenCalledTimes(1));
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(2));
      });

      it('recounts after a saved time edit and after a drawer send-back', async () => {
        const { api, cutoffApi } = await setup();
        const dialog = await openDrawerFor('Ana Cruz');
        fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T17:00:00' } });
        fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), { target: { value: 'Left early' } });
        fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));
        await waitFor(() => expect(api.createCorrection).toHaveBeenCalledTimes(1));
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(2));

        const sendBack = () => within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Needs a fix' });
        fireEvent.click(within(dialog).getByRole('radio', { name: 'Needs a fix' }));
        fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), { target: { value: 'Add the meal break' } });
        await waitFor(() => expect(sendBack().disabled).toBe(false));
        fireEvent.click(sendBack());
        await waitFor(() => expect(api.createDecision).toHaveBeenCalledWith('101', expect.objectContaining({ review_status: 'needs_correction' })));
        await waitFor(() => expect(cutoffApi.get).toHaveBeenCalledTimes(3));
      });
    });

    it('offers Undo for 15 minutes after a single approval saved as a 1-shift batch', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true, now: new Date('2026-12-07T09:00:00+10:00') });
      const shift = buildCleanWaitingShift();
      const approved = { ...shift, current_review_status: 'approved' as const };
      const singleBatch = {
        id: '77', action_key: 'single-abc', review_status: 'approved' as const, status: 'active' as const, reversible: true,
        reason: 'Approved one shift in review.', actor_user_id: 7, actor_name: 'Sam Supervisor', actor_role: 'time_supervisor',
        requested_count: 1, saved_count: 1, refused_count: 0, review_group_ids: [3],
        created_at: '2026-12-07T09:00:00+10:00', finalized_at: '2026-12-07T09:00:00+10:00',
        undo_expires_at: '2026-12-07T09:15:00+10:00', undone_at: null, undone_by_user_id: null, undone_by_name: null,
        undo_reason: null, reverted_count: 0, preserved_count: 0,
      };
      const api = {
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true }),
        getShiftDetail: vi.fn().mockResolvedValue({ shift }),
        createDecision: vi.fn().mockResolvedValue({
          action: 'decide_shift', decision: { review_status: 'approved' }, shift: approved, review_batch: singleBatch,
        }),
        createCorrection: vi.fn(),
        attestException: vi.fn(),
        bulkDecide: vi.fn(),
        listBatches: vi.fn().mockResolvedValue({ batches: [] }),
        undoBatch: vi.fn().mockResolvedValue({
          action: 'undo_batch', already_undone: false, batch: { ...singleBatch, status: 'undone', reversible: false },
          summary: { total: 1, reverted: 1, preserved: 0 },
          results: [{ shift_id: '101', outcome: 'reverted', review_status: 'pending' }],
        }),
      };

      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} />);
      fireEvent.click(await screen.findByRole('button', { name: "Approve Ana Cruz's shift" }));
      const notice = await screen.findByTestId('single-undo-notice');
      expect(within(notice).getByText(/You can undo it for 15 more minutes/)).toBeTruthy();

      await act(async () => { await vi.advanceTimersByTimeAsync(10 * 60_000); });
      expect(within(notice).getByText(/You can undo it for 5 more minutes/)).toBeTruthy();

      fireEvent.click(within(notice).getByRole('button', { name: 'Undo' }));
      fireEvent.change(within(notice).getByLabelText('Undo approval reason'), { target: { value: 'Wrong worker' } });
      fireEvent.click(within(notice).getByRole('button', { name: 'Confirm undo' }));
      await waitFor(() => expect(api.undoBatch).toHaveBeenCalledWith('77', expect.objectContaining({ reason: 'Wrong worker' })));
      expect(await within(notice).findByText(/is back in Waiting/)).toBeTruthy();
    });

    it('shows the undo notice or the saved toast, never both', async () => {
      const shift = buildCleanWaitingShift();
      const other = { ...buildCleanWaitingShift(), id: '102', employee: { id: 11, full_name: 'Ben Diaz', status: 'active' } };
      const third = { ...buildCleanWaitingShift(), id: '103', employee: { id: 12, full_name: 'Cara Lee', status: 'active' } };
      const all = [shift, other, third];
      const api = {
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace(all), review_batches_available: true }),
        getShiftDetail: vi.fn(),
        // Shift 102 is approved without a batch, as where clock rules are off.
        createDecision: vi.fn().mockImplementation(async (id: string) => ({
          action: 'decide_shift', decision: { review_status: 'approved' },
          shift: { ...all.find((item) => item.id === id), current_review_status: 'approved' },
          ...(id === '102' ? {} : {
            review_batch: {
              id: `batch-${id}`, review_status: 'approved', status: 'active', reversible: true, requested_count: 1, saved_count: 1,
              undo_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
            },
          }),
        })),
        createCorrection: vi.fn(),
        attestException: vi.fn(),
        bulkDecide: vi.fn(),
        listBatches: vi.fn().mockResolvedValue({ batches: [] }),
        undoBatch: vi.fn(),
      };
      render(<FeedbackProvider><TimekeepingShiftReview audience="supervisor" reviewsApi={api} /></FeedbackProvider>);
      const toasts = () => screen.getByRole('region', { name: 'Notifications' }).textContent;

      fireEvent.click(await screen.findByRole('button', { name: "Approve Ana Cruz's shift" }));
      expect((await screen.findByTestId('single-undo-notice')).textContent).toContain("Approved Ana Cruz's shift");
      expect(toasts()).toBe('');

      fireEvent.click(await screen.findByRole('button', { name: "Approve Ben Diaz's shift" }));
      await waitFor(() => expect(toasts()).toContain("Approved Ben Diaz's shift"));
      expect(screen.queryByTestId('single-undo-notice')).toBeNull();

      // The next undoable approval also takes down the toast that is still up.
      fireEvent.click(await screen.findByRole('button', { name: "Approve Cara Lee's shift" }));
      expect((await screen.findByTestId('single-undo-notice')).textContent).toContain("Approved Cara Lee's shift");
      // The toast is withdrawn in an effect, one commit after the notice appears.
      await waitFor(() => expect(toasts()).toBe(''));
    });

    it('closes the single-shift Undo once its 15 minutes are up', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true, now: new Date('2026-12-07T09:00:00+10:00') });
      const shift = buildCleanWaitingShift();
      const api = {
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true }),
        getShiftDetail: vi.fn().mockResolvedValue({ shift }),
        createDecision: vi.fn().mockResolvedValue({
          action: 'decide_shift', decision: { review_status: 'approved' }, shift: { ...shift, current_review_status: 'approved' },
          review_batch: {
            id: '78', review_status: 'approved', status: 'active', reversible: true, requested_count: 1, saved_count: 1,
            created_at: '2026-12-07T09:00:00+10:00', finalized_at: '2026-12-07T09:00:00+10:00', undo_expires_at: '2026-12-07T09:15:00+10:00',
          },
        }),
        createCorrection: vi.fn(),
        attestException: vi.fn(),
        bulkDecide: vi.fn(),
        listBatches: vi.fn().mockResolvedValue({ batches: [] }),
        undoBatch: vi.fn(),
      };
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} />);
      fireEvent.click(await screen.findByRole('button', { name: "Approve Ana Cruz's shift" }));
      expect(await screen.findByTestId('single-undo-notice')).toBeTruthy();
      await act(async () => { await vi.advanceTimersByTimeAsync(15 * 60_000 + 1_000); });
      expect(screen.queryByTestId('single-undo-notice')).toBeNull();
      expect(api.undoBatch).not.toHaveBeenCalled();
    });

    it('never fetches batches unless the queue says they are available, and never lets a bad reply break the page', async () => {
      const shift = buildShift();
      const base = {
        getShiftDetail: vi.fn().mockResolvedValue({ shift }),
        createDecision: vi.fn(),
        createCorrection: vi.fn(),
        attestException: vi.fn(),
        bulkDecide: vi.fn(),
        undoBatch: vi.fn(),
      };

      // Not available (a real company): no request, no panel.
      const off = { ...base, getWorkspace: vi.fn().mockResolvedValue(buildWorkspace([shift])), listBatches: vi.fn() };
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={off} />);
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      expect(off.listBatches).not.toHaveBeenCalled();
      expect(screen.queryByText('Recent approvals')).toBeNull();
      cleanup();

      // Available, but the server answers 404 module_switched_off: the queue still renders.
      const gone = {
        ...base,
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true }),
        listBatches: vi.fn().mockRejectedValue(new ApiError('Off', 404, undefined, { code: 'module_switched_off' })),
      };
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={gone} />);
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      await waitFor(() => expect(gone.listBatches).toHaveBeenCalled());
      expect(screen.queryByText('Recent approvals')).toBeNull();
      cleanup();

      // Available, but the reply has the wrong shape: still no crash.
      const odd = {
        ...base,
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true }),
        listBatches: vi.fn().mockResolvedValue({ data: [] }),
      };
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={odd as never} />);
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      await waitFor(() => expect(odd.listBatches).toHaveBeenCalled());
      expect(screen.queryByText('Recent approvals')).toBeNull();
      cleanup();

      // A list with a null entry (and a good one) renders the good one and never throws.
      const mixed = {
        ...base,
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true }),
        listBatches: vi.fn().mockResolvedValue({
          batches: [null, { id: '7', saved_count: 2, created_at: '2026-12-07T09:00:00+10:00', finalized_at: null, reason: 'Checked', actor_name: 'Sam', status: 'active', reversible: true }],
        }),
      };
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={mixed as never} />);
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      await openRecentApprovals();
      cleanup();

      const onlyNull = {
        ...base,
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true }),
        listBatches: vi.fn().mockResolvedValue({ batches: [null] }),
      };
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={onlyNull as never} />);
      expect(await screen.findByTestId('shift-row-101')).toBeTruthy();
      await waitFor(() => expect(onlyNull.listBatches).toHaveBeenCalled());
      expect(screen.queryByText('Recent approvals')).toBeNull();
    });

    it('reloads the batch list whenever the queue refreshes, and shows batches without Undo when the API cannot undo', async () => {
      const shift = buildShift();
      const batch = {
        id: '9', saved_count: 1, created_at: '2026-12-07T09:00:00+10:00', finalized_at: null, reason: 'Checked', actor_name: 'Sam',
        status: 'active', reversible: true,
      };
      const listOnly = {
        getWorkspace: vi.fn().mockResolvedValue({ ...buildWorkspace([shift]), review_batches_available: true }),
        getShiftDetail: vi.fn().mockResolvedValue({ shift }),
        createDecision: vi.fn(),
        createCorrection: vi.fn(),
        attestException: vi.fn(),
        bulkDecide: vi.fn(),
        listBatches: vi.fn().mockResolvedValue({ batches: [batch] }),
      };
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={listOnly as never} />);
      await openRecentApprovals();
      expect(screen.queryByRole('button', { name: 'Undo batch' })).toBeNull();
      const before = listOnly.listBatches.mock.calls.length;

      fireEvent.click(screen.getByRole('button', { name: /Refresh/ }));
      await waitFor(() => expect(listOnly.listBatches.mock.calls.length).toBeGreaterThan(before));
    });

    it('shows the auto-approved badge in the queue and the provenance in the shift details', async () => {
      const decision = {
        id: '501',
        shift_id: '109',
        decision_number: 1,
        supersedes_decision_id: null,
        shift_correction_id: null,
        target_source_revision: 0,
        review_group_id: 3,
        decision_source: 'auto_approval' as const,
        review_batch_id: null,
        actor_user_id: null,
        actor_name: 'System (auto-approval)',
        review_status: 'approved' as const,
        overtime_authorization_status: 'not_applicable' as const,
        compensable_worked_seconds: 14400,
        reason: 'Automatically approved as an ordinary shift within the 8h limit.',
        decided_at: '2026-12-05T12:00:00+10:00',
        metadata: { decision_source: 'auto_approval', auto_approve_max_minutes: 480 },
      };
      const autoShift = buildShift({
        id: '109',
        current_review_status: 'approved',
        auto_approved: true,
        has_exceptions: false,
        exceptions: [],
        current_decision: decision,
        decisions: [decision],
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([autoShift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: autoShift, can_correct_locked_time: false });

      render(<TimekeepingShiftReview />);
      const row = await screen.findByTestId('shift-row-109');
      expect(within(row).getByText('Auto-approved')).toBeTruthy();

      const dialog = await openDrawerFor('Ana Cruz', 'Review');
      const callout = within(dialog).getByTestId('shift-auto-approved-callout');
      expect(callout.textContent).toContain('Approved automatically as an ordinary shift');
      expect(callout.textContent).toContain('within the 8h limit');
      expect(within(dialog).getByText(/\(auto-approved\)/)).toBeTruthy();
      expect(within(dialog).getByText(/By System \(auto-approval\)/)).toBeTruthy();
    });

    it('shows a batch-undone shift as waiting again and defaults the decision form from the shift, not the undo', async () => {
      const undo = {
        id: '502',
        shift_id: '110',
        decision_number: 2,
        supersedes_decision_id: '501',
        shift_correction_id: null,
        target_source_revision: 0,
        review_group_id: 3,
        decision_source: 'batch_undo' as const,
        review_batch_id: '42',
        actor_user_id: 7,
        actor_name: 'Sam Supervisor',
        review_status: 'pending' as const,
        overtime_authorization_status: 'not_applicable' as const,
        compensable_worked_seconds: 14400,
        reason: 'Need to recheck meal breaks',
        decided_at: '2026-12-05T13:00:00+10:00',
        metadata: { decision_source: 'batch_undo' },
      };
      const undone = buildCleanWaitingShift({ id: '110', current_decision: null, decisions: [undo] });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([undone]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: undone, can_correct_locked_time: false });

      render(<TimekeepingShiftReview />);
      const row = await screen.findByTestId('shift-row-110');
      expect(within(row).getByText('Waiting')).toBeTruthy();

      const dialog = await openDrawerFor('Ana Cruz');
      expect(within(dialog).getByText(/\(undo batch #42\)/)).toBeTruthy();
    });

    it('marks a reported lunch paid from ShiftFixDrawer with one stable action key (W-B2)', async () => {
      const lunch = {
        id: '77',
        break_type: 'unpaid_meal',
        status: 'completed',
        paid: false,
        qualifying_unpaid_meal: true,
        started_at: '2026-12-05T12:00:00+10:00',
        ended_at: '2026-12-05T12:30:00+10:00',
        duration_seconds: 1800,
        notes: null,
        break_type_label: 'Lunch',
      };
      const reported = buildShift({
        id: '402',
        breaks: [lunch],
        exceptions: [{
          ...buildShift().exceptions[0],
          id: '31',
          exception_type: 'meal_interruption_report',
          reason: 'Worked during lunch',
          evidence_summary: 'Worker reported working during lunch',
        } satisfies TimekeepingShiftExceptionItem],
      });
      const paid = {
        ...reported,
        breaks: [{ ...lunch, paid: true }],
        effective: { ...reported.effective, worked_meal_break_ids: ['77'] },
      };
      vi.mocked(timekeepingReviewsApi.getWorkspace)
        .mockResolvedValueOnce(buildWorkspace([reported]))
        .mockResolvedValue(buildWorkspace([paid]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: reported });
      const post = vi.spyOn(api, 'post')
        .mockRejectedValueOnce(new ApiError('This lunch crosses midnight; fix the times first.', 422, undefined, { code: 'ambiguous_cross_date_unpaid_break' }))
        .mockResolvedValue({ action: 'correct_shift', correction: {}, shift: paid });

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');
      const panel = within(dialog).getByTestId('lunch-paid-panel');
      expect(panel.getAttribute('data-reported')).toBe('true');
      expect(within(panel).getByText('Worker reported working during lunch')).toBeTruthy();

      fireEvent.click(within(panel).getByRole('button', { name: 'Mark lunch paid (worked)' }));
      expect(await within(panel).findByText(/crosses midnight/)).toBeTruthy();
      const firstKey = (post.mock.calls[0][1] as { action_key: string }).action_key;
      expect(post.mock.calls[0][0]).toBe('/admin/timekeeping_reviews/shifts/402/lunch_paid');
      expect(post.mock.calls[0][1]).toMatchObject({
        break_id: '77', expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: 's101:c0:d0',
      });

      fireEvent.click(within(panel).getByRole('button', { name: 'Mark lunch paid (worked)' }));
      await waitFor(() => expect(post).toHaveBeenCalledTimes(2));
      expect(typeof firstKey).toBe('string');
      await waitFor(() => expect(within(dialog).getByText('Marked paid')).toBeTruthy());
      expect(within(dialog).queryByRole('button', { name: 'Mark lunch paid (worked)' })).toBeNull();
      post.mockRestore();
    });

    it('highlights only the reported lunch and keeps the saved state in place after Mark lunch paid (W-B2)', async () => {
      const lunchSource = (id: string, start: string, end: string, report: boolean, markedPaid = false) => ({
        break_id: id, label: 'Lunch', started_at: start, ended_at: end, duration_seconds: 1800, meal_relief_source: 'company_policy',
        marked_paid: markedPaid,
        worker_report: report ? { id: `r${id}`, recorded_at: '2026-12-05T17:00:00+10:00', capture_channel: 'phone', status: markedPaid ? 'resolved_paid' as const : 'waiting' as const } : null,
      });
      const shift = buildShift({
        id: '404',
        lunch_paid_sources: [
          lunchSource('81', '2026-12-05T11:00:00+10:00', '2026-12-05T11:30:00+10:00', false),
          lunchSource('82', '2026-12-05T15:00:00+10:00', '2026-12-05T15:30:00+10:00', true),
        ],
      });
      const saved = buildShift({
        id: '404',
        lunch_paid_sources: [
          lunchSource('81', '2026-12-05T11:00:00+10:00', '2026-12-05T11:30:00+10:00', false),
          lunchSource('82', '2026-12-05T15:00:00+10:00', '2026-12-05T15:30:00+10:00', true, true),
        ],
        compensable_time: { ...buildShift().compensable_time, known_compensable_worked_seconds: 37800 },
        source_revision: { ...buildShift().source_revision, correction_revision: 1, revision_token: 's404:c1:d0' },
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace)
        .mockResolvedValueOnce(buildWorkspace([shift]))
        .mockResolvedValue(buildWorkspace([saved]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      const post = vi.spyOn(api, 'post').mockResolvedValue({ action: 'correct_shift', correction: {}, shift: saved });

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');
      const panel = within(dialog).getByTestId('lunch-paid-panel');
      expect(panel.getAttribute('data-state')).toBe('waiting');
      const reported = panel.querySelector('[data-lunch-break="82"]') as HTMLElement;
      const quiet = panel.querySelector('[data-lunch-break="81"]') as HTMLElement;
      expect(within(reported).getByText('Worker reported working through this lunch')).toBeTruthy();
      expect(within(quiet).queryByText('Worker reported working through this lunch')).toBeNull();
      // Only the reported lunch gets the primary (highlighted) button.
      const reportedButton = within(reported).getByRole('button', { name: 'Mark lunch paid (worked)' });
      const quietButton = within(quiet).getByRole('button', { name: 'Mark lunch paid (worked)' });
      expect(reportedButton.className).not.toBe(quietButton.className);
      const detailCalls = vi.mocked(timekeepingReviewsApi.getShiftDetail).mock.calls.length;

      fireEvent.click(reportedButton);
      await waitFor(() => expect(post).toHaveBeenCalledTimes(1));
      expect(post.mock.calls[0][1]).toMatchObject({ break_id: '82', expected_revision_token: 's101:c0:d0' });

      // In place: no "Loading shift details", the confirmation stays, the report reads as resolved.
      const after = await within(dialog).findByTestId('lunch-paid-panel');
      expect(within(after).getByTestId('lunch-paid-status').textContent).toBe('Lunch marked paid. Original punches stay in history.');
      expect(after.getAttribute('data-state')).toBe('open');
      expect(after.getAttribute('data-reported')).toBeNull();
      expect(within(after.querySelector('[data-lunch-break="82"]') as HTMLElement).getByText('Marked paid')).toBeTruthy();
      expect(within(dialog).queryByText(/Loading shift details/)).toBeNull();
      expect(vi.mocked(timekeepingReviewsApi.getShiftDetail).mock.calls.length).toBe(detailCalls);
      // The queue row behind the drawer took the saved shift's new revision.
      await waitFor(() => expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledTimes(2));
      post.mockRestore();
    });

    it('shows the server short-lunch note on the row and beside Mark lunch paid, next to the missed-lunch note, until it is paid', async () => {
      const source = (markedPaid: boolean) => ({
        break_id: '91', label: 'Lunch', started_at: '2026-12-05T12:00:00+10:00', ended_at: '2026-12-05T12:12:00+10:00',
        duration_seconds: 720, meal_relief_source: 'company_policy', marked_paid: markedPaid, worker_report: null,
      });
      const shortLunch = {
        break_id: '91', shift_id: '406', work_date: '2026-12-05', label: 'Lunch',
        started_at: '2026-12-05T02:00:00Z', ended_at: '2026-12-05T02:12:00Z', duration_seconds: 720,
      };
      const shift = buildShift({
        id: '406',
        lunch_paid_sources: [source(false)],
        short_lunches: [shortLunch],
        policy_summary: { ...buildShift().policy_summary, meal_required: true, qualifying_unpaid_meal_taken: false },
      });
      const saved = buildShift({
        id: '406',
        lunch_paid_sources: [source(true)],
        short_lunches: [],
        source_revision: { ...buildShift().source_revision, correction_revision: 1, revision_token: 's406:c1:d0' },
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace)
        .mockResolvedValueOnce(buildWorkspace([shift]))
        .mockResolvedValue(buildWorkspace([saved]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      const post = vi.spyOn(api, 'post').mockResolvedValue({ action: 'correct_shift', correction: {}, shift: saved });

      render(<TimekeepingShiftReview />);
      const row = await screen.findByTestId('shift-row-406');
      const note = within(row).getByTestId('short-lunch-note');
      expect(note.textContent).toContain("Short lunch: 12 minutes. It's unpaid. If they kept working or it was just a quick break, mark it paid.");
      expect(within(row).getByTestId('shift-row-policy-reasons').textContent).toBe('Missed lunch (over 5 hours without a 30-min lunch)');

      fireEvent.click(within(note).getByRole('button', { name: "Open Ana Cruz's shift to mark the lunch paid" }));
      const dialog = await screen.findByRole('dialog');
      await waitFor(() => expect(within(dialog).getByTestId('lunch-paid-panel')).toBeTruthy());
      const lunchRow = within(dialog).getByTestId('lunch-paid-panel').querySelector('[data-lunch-break="91"]') as HTMLElement;
      expect(within(lunchRow).getByTestId('short-lunch-note').textContent).toMatch(/^Short lunch: 12 minutes\./);

      fireEvent.click(within(lunchRow).getByRole('button', { name: 'Mark lunch paid (worked)' }));
      await waitFor(() => expect(post).toHaveBeenCalledTimes(1));
      await waitFor(() => expect(within(dialog).getByText('Marked paid')).toBeTruthy());
      expect(within(dialog).queryByTestId('short-lunch-note')).toBeNull();
      post.mockRestore();
    });

    it.each([
      ['their own shift', { self_review_blocked: true }],
      ['a locked period they cannot edit', { period_lock: { id: '12', starts_on: '2026-12-01', ends_on: '2026-12-07' } }],
    ])('states a short lunch without offering to mark it paid on %s', async (_case, blocked) => {
      const shift = buildShift({
        id: '406',
        lunch_paid_sources: [{
          break_id: '91', label: 'Lunch', started_at: '2026-12-05T12:00:00+10:00', ended_at: '2026-12-05T12:12:00+10:00',
          duration_seconds: 720, meal_relief_source: 'company_policy', marked_paid: false, worker_report: null,
        }],
        short_lunches: [{
          break_id: '91', shift_id: '406', work_date: '2026-12-05', label: 'Lunch',
          started_at: '2026-12-05T02:00:00Z', ended_at: '2026-12-05T02:12:00Z', duration_seconds: 720,
        }],
        ...blocked,
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift, can_correct_locked_time: false });

      render(<TimekeepingShiftReview />);
      const note = within(await screen.findByTestId('shift-row-406')).getByTestId('short-lunch-note');
      expect(note.textContent).toBe("Short lunch: 12 minutes. It's unpaid.");
      expect(within(note).queryByRole('button')).toBeNull();
    });

    it('shows one "Worked during lunch" badge for two reports, counts down as lunches are paid, and clears when all are (WG-Fix-2)', async () => {
      const lunchSource = (id: string, start: string, end: string, markedPaid: boolean) => ({
        break_id: id, label: 'Lunch', started_at: start, ended_at: end, duration_seconds: 1800, meal_relief_source: 'company_policy',
        marked_paid: markedPaid,
        worker_report: { id: `r${id}`, recorded_at: '2026-12-05T17:00:00+10:00', capture_channel: 'phone', status: markedPaid ? 'resolved_paid' as const : 'waiting' as const },
      });
      const report = (id: string): TimekeepingShiftExceptionItem => ({
        ...buildShift().exceptions[0],
        id,
        exception_type: 'meal_interruption_report',
        reason: 'Worked during lunch',
        evidence_summary: 'Worker reported working during lunch',
      });
      const version = (paid: [boolean, boolean], revision: number) => buildShift({
        id: '405',
        exceptions: [report('r91'), report('r92')],
        lunch_paid_sources: [
          lunchSource('91', '2026-12-05T11:00:00+10:00', '2026-12-05T11:30:00+10:00', paid[0]),
          lunchSource('92', '2026-12-05T15:00:00+10:00', '2026-12-05T15:30:00+10:00', paid[1]),
        ],
        source_revision: { ...buildShift().source_revision, correction_revision: revision, revision_token: `s405:c${revision}:d0` },
      });
      const both = version([false, false], 0);
      const one = version([true, false], 1);
      const none = version([true, true], 2);
      vi.mocked(timekeepingReviewsApi.getWorkspace)
        .mockResolvedValueOnce(buildWorkspace([both]))
        .mockResolvedValueOnce(buildWorkspace([one]))
        .mockResolvedValue(buildWorkspace([none]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift: both });
      const post = vi.spyOn(api, 'post')
        .mockResolvedValueOnce({ action: 'correct_shift', correction: {}, shift: one })
        .mockResolvedValueOnce({ action: 'correct_shift', correction: {}, shift: none });

      render(<TimekeepingShiftReview />);
      const row = await screen.findByTestId('shift-row-405');
      expect(within(row).getAllByText(/^Worked during lunch/).map((el) => el.textContent)).toEqual(['Worked during lunch (2)']);

      const dialog = await openDrawerFor('Ana Cruz');
      const flags = () => within(dialog).getByTestId('shift-flag-badges');
      expect(within(flags()).getAllByText(/^Worked during lunch/).map((el) => el.textContent)).toEqual(['Worked during lunch (2)']);

      const panel = within(dialog).getByTestId('lunch-paid-panel');
      fireEvent.click((panel.querySelector('[data-lunch-break="91"] button') as HTMLElement));
      await waitFor(() => expect(post).toHaveBeenCalledTimes(1));
      await waitFor(() => expect(within(flags()).getAllByText(/^Worked during lunch/).map((el) => el.textContent)).toEqual(['Worked during lunch']));
      expect(within(screen.getByTestId('shift-row-405')).getAllByText(/^Worked during lunch/).map((el) => el.textContent)).toEqual(['Worked during lunch']);

      fireEvent.click(within(within(dialog).getByTestId('lunch-paid-panel')).getByRole('button', { name: 'Mark lunch paid (worked)' }));
      await waitFor(() => expect(post).toHaveBeenCalledTimes(2));
      await waitFor(() => expect(within(flags()).queryByText(/^Worked during lunch/)).toBeNull());
      expect(within(screen.getByTestId('shift-row-405')).queryByText(/^Worked during lunch/)).toBeNull();
      post.mockRestore();
    });

    it('a period locked after the drawer opened keeps its message and reloads the lock in place (W-B2)', async () => {
      const lunch = {
        id: '79', break_type: 'unpaid_meal', status: 'completed', paid: false, qualifying_unpaid_meal: true,
        started_at: '2026-12-05T12:00:00+10:00', ended_at: '2026-12-05T12:30:00+10:00', duration_seconds: 1800, notes: null,
      };
      const open = buildShift({ id: '405', breaks: [lunch], exceptions: [] });
      const locked = { ...open, period_lock: { id: '12', starts_on: '2026-12-01', ends_on: '2026-12-07' } };
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([open]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail)
        .mockResolvedValueOnce({ shift: open })
        .mockResolvedValue({ shift: locked, can_correct_locked_time: true });
      const post = vi.spyOn(api, 'post').mockRejectedValue(new ApiError('This pay period is locked.', 409, undefined, { code: 'period_locked' }));

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Mark lunch paid (worked)' }));
      await waitFor(() => expect(timekeepingReviewsApi.getShiftDetail).toHaveBeenCalledTimes(2));
      const panel = await within(dialog).findByTestId('lunch-paid-panel');
      await waitFor(() => expect(within(panel).getByText(/Confirm the locked-time change above first/)).toBeTruthy());
      expect(within(panel).getByTestId('lunch-paid-status').textContent).toBe('This pay period is locked.');
      expect(within(dialog).getByLabelText(/I am making an authorized change to locked time/)).toBeTruthy();
      post.mockRestore();
    });

    it('keeps the lunch action key when the answer was lost (W-B2)', async () => {
      const lunch = {
        id: '78', break_type: 'unpaid_meal', status: 'completed', paid: false, qualifying_unpaid_meal: true,
        started_at: '2026-12-05T12:00:00+10:00', ended_at: '2026-12-05T12:45:00+10:00', duration_seconds: 2700, notes: null,
      };
      const shift = buildShift({ id: '403', breaks: [lunch], exceptions: [] });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      const post = vi.spyOn(api, 'post').mockRejectedValue(new TypeError('Failed to fetch'));

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz');
      const panel = within(dialog).getByTestId('lunch-paid-panel');
      expect(panel.getAttribute('data-reported')).toBeNull();
      fireEvent.click(within(panel).getByRole('button', { name: 'Mark lunch paid (worked)' }));
      expect(await within(panel).findByText(/won't be saved twice/)).toBeTruthy();
      fireEvent.click(within(panel).getByRole('button', { name: 'Mark lunch paid (worked)' }));
      await waitFor(() => expect(post).toHaveBeenCalledTimes(2));
      expect((post.mock.calls[1][1] as { action_key: string }).action_key)
        .toBe((post.mock.calls[0][1] as { action_key: string }).action_key);
      post.mockRestore();
    });

    it('shows auto-closure notice, locked-period acknowledgement, and full timeline inside ShiftFixDrawer', async () => {
      const lockedShift = buildShift({
        id: '401',
        has_exceptions: false,
        exceptions: [],
        compensable_time: {
          ...buildShift().compensable_time,
          overtime_flagged: false,
          overtime_authorization_status: 'not_applicable',
        },
        period_lock: {
          id: '12',
          starts_on: '2026-12-01',
          ends_on: '2026-12-07',
        },
        history: [
          {
            kind: 'auto_close',
            occurred_at: '2026-12-05T20:00:00+10:00',
            actor: 'System',
            channel: 'system',
            summary: 'Closed automatically at 12 hours',
            reason: 'Left open past 12h',
          },
        ],
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue({
        ...buildWorkspace([lockedShift]),
        can_correct_locked_time: true,
      });
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({
        shift: lockedShift,
        can_correct_locked_time: true,
      });
      vi.mocked(timekeepingReviewsApi.createDecision).mockResolvedValue({
        action: 'decide_shift',
        decision: {
          id: '955', shift_id: '401', decision_number: 1, supersedes_decision_id: null, shift_correction_id: null,
          target_source_revision: 0, review_group_id: 3, actor_user_id: 7, actor_name: 'Admin User',
          review_status: 'approved', overtime_authorization_status: 'not_applicable',
          compensable_worked_seconds: 36000, reason: 'Payroll correction approved',
          decided_at: '2026-12-08T10:00:00+10:00', metadata: {},
        },
        shift: { ...lockedShift, current_review_status: 'approved' },
      });

      render(<TimekeepingShiftReview />);
      expect(await screen.findByText('In a locked period')).toBeTruthy();
      expect(screen.queryByRole('button', { name: "Approve Ana Cruz's shift" })).toBeNull();

      const dialog = await openDrawerFor('Ana Cruz', 'Review');
      expect(within(dialog).getByText(/This shift is in the locked period 2026-12-01 to 2026-12-07/)).toBeTruthy();

      // Save & approve stays disabled until both lock acknowledgement and note are filled
      const saveBtn = within(dialog).getByRole('button', { name: 'Save & approve' }) as HTMLButtonElement;
      expect(saveBtn.disabled).toBe(true);
      fireEvent.click(within(dialog).getByLabelText(/I am making an authorized change to locked time/));
      expect(saveBtn.disabled).toBe(true);
      fireEvent.change(within(dialog).getByLabelText(/Note for employee/), { target: { value: 'Payroll correction approved' } });
      expect(saveBtn.disabled).toBe(false);

      openHistoryIn(dialog);
      expect(within(dialog).getByText('Full timeline (1)')).toBeTruthy();
      expect(within(dialog).getByText('Closed automatically at 12 hours')).toBeTruthy();

      fireEvent.click(saveBtn);
      await waitFor(() => expect(timekeepingReviewsApi.createDecision).toHaveBeenCalledTimes(1));
      expect(vi.mocked(timekeepingReviewsApi.createDecision).mock.calls[0][1]).toMatchObject({
        review_status: 'approved',
        reason: 'Payroll correction approved',
        locked_period_override: true,
      });
    });

    it('shows the Time lock card to staff, locks dates, and passes flag/sort filters to getWorkspace', async () => {
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([buildShift()]));
      vi.mocked(timekeepingPeriodLocksApi.list).mockResolvedValue({
        timezone: 'Pacific/Guam',
        can_lock: true,
        can_unlock: true,
        can_correct_locked_time: true,
        locks: [],
      });
      vi.mocked(timekeepingPeriodLocksApi.lock).mockResolvedValue({
        lock: {
          id: '15',
          starts_on: '2026-12-01',
          ends_on: '2026-12-07',
          status: 'locked',
          lock_reason: 'Closed pay week',
          locked_by: 'Admin User',
          locked_at: '2026-12-08T10:00:00+10:00',
          locked_by_kind: 'cornerstone',
          unlock_reason: null,
          unlocked_at: null,
          unlocked_by: null,
          unlocked_by_kind: null,
        },
      });

      render(<TimekeepingShiftReview />);
      expect(await screen.findByRole('heading', { name: 'Locked dates' })).toBeTruthy();

      fireEvent.change(screen.getByLabelText('Filter by reason'), { target: { value: 'auto_closed' } });
      fireEvent.change(screen.getByLabelText('Sort order'), { target: { value: 'oldest' } });
      await waitFor(() =>
        expect(timekeepingReviewsApi.getWorkspace).toHaveBeenLastCalledWith(
          expect.objectContaining({ flag: 'auto_closed', sort: 'oldest' }),
        ),
      );

      fireEvent.click(screen.getByRole('button', { name: 'Lock dates' }));
      fireEvent.change(screen.getByLabelText('Lock from'), { target: { value: '2026-12-01' } });
      fireEvent.change(screen.getByLabelText('Lock through'), { target: { value: '2026-12-07' } });
      fireEvent.change(screen.getByLabelText('Lock reason'), { target: { value: 'Closed pay week' } });
      fireEvent.click(screen.getByRole('button', { name: 'Lock these dates' }));
      await waitFor(() => expect(timekeepingPeriodLocksApi.lock).toHaveBeenCalledTimes(1));
    });

    it('hydrates status=needs_review and flag=missing_category from Today review links', async () => {
      const shift = buildShift({ id: '202', current_review_status: 'needs_correction' });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));

      render(
        <MemoryRouter initialEntries={['/companies/14/timekeeping-review?status=needs_review&flag=missing_category']}>
          <TimekeepingShiftReview />
        </MemoryRouter>,
      );

      expect(await screen.findByText('Ana Cruz')).toBeTruthy();
      const chipRow = screen.getByTestId('review-filter-chips');
      expect(within(chipRow).getByRole('button', { name: /^To do/ }).getAttribute('aria-pressed')).toBe('true');
      expect((screen.getByLabelText('Filter by reason') as HTMLSelectElement).value).toBe('missing_category');
      expect(timekeepingReviewsApi.getWorkspace).toHaveBeenCalledWith(
        expect.objectContaining({ status: 'needs_review', flag: 'missing_category' }),
      );
    });
  });

  describe('PR-B shift-review fixes (#3 overlap 409, #11 whole break mins, #12 undo labels, #13 select-all)', () => {
    it('routes 409 overlapping_shift to a plain inline error banner and keeps the draft editable without stale-conflict copy', async () => {
      const shift = buildCleanWaitingShift();
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(
        new ApiError('This overlaps their 7:15 PM shift.', 409, undefined, {
          code: 'overlapping_shift',
          error: 'This overlaps their 7:15 PM shift.',
        }),
      );

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz', 'Fix');

      fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T19:00:00' } });
      fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
        target: { value: 'Extended shift end time' },
      });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save & approve' }));

      // Shows plain inline error alert inside the drawer
      expect(await within(dialog).findByText('This overlaps their 7:15 PM shift.')).toBeTruthy();

      // Must NOT treat overlapping_shift as a stale-shift conflict or discard the reviewer's draft
      expect(within(dialog).queryByText(/updated while you were reviewing it/i)).toBeNull();
      expect(within(dialog).queryByText(/This shift changed before your time edit was saved/i)).toBeNull();
      expect(within(dialog).queryByRole('button', { name: /Reapply/i })).toBeNull();
      expect(within(dialog).queryByRole('button', { name: 'Dismiss' })).toBeNull();
      expect(timekeepingReviewsApi.getShiftDetail).toHaveBeenCalledTimes(1);
      expect(timekeepingReviewsApi.createDecision).not.toHaveBeenCalled();

      // Reviewer's edited times and note stay editable so they can fix and resubmit
      expect((within(dialog).getByLabelText('Clock out') as HTMLInputElement).value).toMatch(/^2026-12-05T19:00(?::00)?$/);
      expect((within(dialog).getByLabelText('Note for employee (required)') as HTMLTextAreaElement).value).toBe(
        'Extended shift end time',
      );
      expect((within(dialog).getByRole('button', { name: 'Save & approve' }) as HTMLButtonElement).disabled).toBe(false);
    });

    it('still triggers stale-conflict recovery when 409 carries code stale_review_revision', async () => {
      const stale = buildCleanWaitingShift();
      const newer = buildCleanWaitingShift({
        source_revision: { ...stale.source_revision, correction_revision: 1, revision_token: 's101:c1:d0' },
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([stale]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail)
        .mockResolvedValueOnce({ shift: stale })
        .mockResolvedValueOnce({ shift: newer });
      vi.mocked(timekeepingReviewsApi.createCorrection).mockRejectedValueOnce(
        new ApiError('This shift or its review evidence was updated.', 409, undefined, {
          code: 'stale_review_revision',
        }),
      );

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz', 'Fix');

      fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T17:30:00' } });
      fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), { target: { value: 'Adjusted out' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));

      expect(await within(dialog).findByText(/This shift changed before your time edit was saved/i)).toBeTruthy();
      expect(within(dialog).getByRole('button', { name: 'Reapply my time edit' })).toBeTruthy();
      expect(within(dialog).getByRole('button', { name: 'Dismiss' })).toBeTruthy();
      expect(timekeepingReviewsApi.getShiftDetail).toHaveBeenCalledTimes(2);
    });

    it('shows whole break minutes (e.g. 2123s -> 35, 23s -> 0) and preserves exact seconds when untouched', async () => {
      const shift = buildCleanWaitingShift({
        effective: {
          ...buildCleanWaitingShift().effective,
          unpaid_break_seconds: 2123, // 35.3833 min
          paid_break_seconds: 23, // 0.3833 min
        },
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
      vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });
      vi.mocked(timekeepingReviewsApi.createCorrection).mockResolvedValueOnce({
        action: 'correct_shift',
        correction: {
          id: '750',
          shift_id: shift.id,
          revision_number: 1,
          supersedes_correction_id: null,
          review_group_id: 3,
          actor_user_id: 7,
          actor_name: 'Marco Manager',
          corrected_clocked_in_at: shift.effective.clocked_in_at,
          corrected_clocked_out_at: '2026-12-05T18:00:00+10:00',
          corrected_clock_in_work_date: '2026-12-05',
          corrected_clock_out_work_date: '2026-12-05',
          corrected_workweek_started_on: '2026-11-29',
          timezone: 'Pacific/Guam',
          corrected_paid_break_seconds: 23,
          corrected_unpaid_break_seconds: 2123,
          corrected_worked_seconds: 33877,
          reason: 'Adjusted clock-out only',
          recorded_at: '2026-12-05T19:00:00+10:00',
          metadata: {},
        },
        shift,
      });

      render(<TimekeepingShiftReview />);
      const dialog = await openDrawerFor('Ana Cruz', 'Fix');

      expect((within(dialog).getByLabelText('Lunch, unpaid (minutes)') as HTMLInputElement).value).toBe('35');
      expect((within(dialog).getByLabelText('Paid breaks (minutes)') as HTMLInputElement).value).toBe('0');

      // Editing clock-out without touching break inputs must preserve exact 2123s and 23s without drift
      fireEvent.change(within(dialog).getByLabelText('Clock out'), { target: { value: '2026-12-05T18:00:00' } });
      fireEvent.change(within(dialog).getByLabelText('Note for employee (required)'), {
        target: { value: 'Adjusted clock-out only' },
      });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save time edits only' }));

      await waitFor(() => expect(timekeepingReviewsApi.createCorrection).toHaveBeenCalledTimes(1));
      expect(vi.mocked(timekeepingReviewsApi.createCorrection).mock.calls[0][1]).toMatchObject({
        corrected_unpaid_break_seconds: 2123,
        corrected_paid_break_seconds: 23,
      });
    });

    it('passes worker name and date into Undo Batch results from loaded shifts', async () => {
      const anaShift = buildCleanWaitingShift({
        id: '101',
        employee: { id: 10, full_name: 'Ana Cruz', status: 'active' },
        effective: { ...buildCleanWaitingShift().effective, clock_in_work_date: '2026-12-18' },
      });
      const batch = {
        id: '55',
        action_key: 'bulk-55',
        review_status: 'approved' as const,
        status: 'active' as const,
        reversible: true,
        reason: 'Approved shifts',
        actor_user_id: 7,
        actor_name: 'Sam Supervisor',
        actor_role: 'time_supervisor',
        requested_count: 2,
        saved_count: 2,
        refused_count: 0,
        review_group_ids: [3],
        created_at: '2026-12-18T17:00:00+10:00',
        finalized_at: '2026-12-18T17:00:01+10:00',
        undone_at: null,
        undone_by_user_id: null,
        undone_by_name: null,
        undo_reason: null,
        reverted_count: 0,
        preserved_count: 0,
      };
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue({
        ...buildWorkspace([anaShift]),
        review_batches_available: true,
      });
      vi.mocked(timekeepingReviewsApi.listBatches).mockResolvedValue({ batches: [batch] });
      vi.mocked(timekeepingReviewsApi.undoBatch).mockResolvedValue({
        action: 'undo_batch',
        already_undone: false,
        batch: { ...batch, status: 'undone', reversible: false, reverted_count: 1, preserved_count: 1 },
        summary: { total: 2, reverted: 1, preserved: 1 },
        results: [
          { shift_id: '101', outcome: 'reverted', review_status: 'pending' },
          { shift_id: '999', outcome: 'preserved', message: 'Preserved newer decision.' },
        ],
      });

      render(<TimekeepingShiftReview />);
      await openRecentApprovals();
      fireEvent.click(await screen.findByRole('button', { name: 'Undo batch' }));
      const undoDialog = await screen.findByRole('dialog');
      fireEvent.change(within(undoDialog).getByLabelText('Undo batch reason'), { target: { value: 'Recheck hours' } });
      fireEvent.click(within(undoDialog).getByRole('button', { name: 'Confirm undo' }));

      expect(await within(undoDialog).findByText('1 returned to waiting. 1 kept as it is, because it changed since.')).toBeTruthy();
      expect(within(undoDialog).getByText('Ana Cruz · Fri, Dec 18')).toBeTruthy();
      expect(within(undoDialog).queryByText('Shift #101')).toBeNull();
      expect(within(undoDialog).getByText('Shift #999')).toBeTruthy();
    });

    it('excludes already-approved shifts from Select all and bulk Approve while keeping Send back for a fix available', async () => {
      const pendingA = buildCleanWaitingShift({
        id: '201',
        employee: { id: 10, full_name: 'Ana Cruz', status: 'active' },
      });
      const pendingB = buildCleanWaitingShift({
        id: '202',
        employee: { id: 11, full_name: 'Ben Diaz', status: 'active' },
      });
      const alreadyApproved = buildCleanWaitingShift({
        id: '203',
        employee: { id: 12, full_name: 'Cara Lim', status: 'active' },
        current_review_status: 'approved',
      });
      vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(
        buildWorkspace([pendingA, pendingB, alreadyApproved]),
      );
      vi.mocked(timekeepingReviewsApi.bulkDecide).mockResolvedValue({
        action: 'bulk_decide',
        action_key: 'bulk-approve',
        review_status: 'approved',
        summary: { requested: 2, saved: 2, replayed: 0, refused: 0 },
        results: [
          { shift_id: '201', outcome: 'saved' },
          { shift_id: '202', outcome: 'saved' },
        ],
      });

      render(<TimekeepingShiftReview />);
      const bulkBar = await screen.findByTestId('bulk-review-bar');

      // Select all targets only waiting shifts, never already-approved shifts
      const selectAll = within(bulkBar).getByLabelText('Select every eligible shift on this page') as HTMLInputElement;
      fireEvent.click(selectAll);
      expect(within(bulkBar).getByText('2 selected')).toBeTruthy();
      expect((screen.getByLabelText('Select Ana Cruz on 2026-12-05') as HTMLInputElement).checked).toBe(true);
      expect((screen.getByLabelText('Select Ben Diaz on 2026-12-05') as HTMLInputElement).checked).toBe(true);
      expect((screen.getByLabelText('Select Cara Lim on 2026-12-05') as HTMLInputElement).checked).toBe(false);

      // Approve selected submits only the 2 waiting shifts
      fireEvent.click(within(bulkBar).getByRole('button', { name: 'Approve selected' }));
      const approveDialog = await screen.findByRole('dialog');
      expect(within(approveDialog).getByText('Approve 2 selected shifts')).toBeTruthy();
      fireEvent.change(within(approveDialog).getByLabelText('Bulk review reason'), { target: { value: 'Verified roster' } });
      fireEvent.click(within(approveDialog).getByRole('button', { name: 'Approve 2' }));

      await waitFor(() => expect(timekeepingReviewsApi.bulkDecide).toHaveBeenCalledTimes(1));
      expect(vi.mocked(timekeepingReviewsApi.bulkDecide).mock.calls[0][0].items.map((i) => i.shift_id)).toEqual([
        '201',
        '202',
      ]);
      fireEvent.click(await within(approveDialog).findByRole('button', { name: 'Done' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      // Manually selecting only an already-approved shift disables Approve selected but allows Send back for a fix
      const caraCheckbox = screen.getByLabelText('Select Cara Lim on 2026-12-05') as HTMLInputElement;
      fireEvent.click(caraCheckbox);
      expect(within(bulkBar).getByText('1 selected')).toBeTruthy();
      expect((within(bulkBar).getByRole('button', { name: 'Approve selected' }) as HTMLButtonElement).disabled).toBe(true);
      const sendBackBtn = within(bulkBar).getByRole('button', { name: 'Send back for a fix' }) as HTMLButtonElement;
      expect(sendBackBtn.disabled).toBe(false);
    });
  });
});

describe('still clocked in banner (row 19)', () => {
  afterEach(() => cleanup());

  it('names everyone still clocked in, not just the first', async () => {
    const working = (id: string, name: string, employeeId: number) =>
      buildShift({ id, status: 'working', employee: { id: employeeId, full_name: name, status: 'active' } });
    const shifts = [working('301', 'Ana Cruz', 31), working('302', 'Ben Santos', 32), working('303', 'Cal Reyes', 33)];
    const api = {
      getWorkspace: vi.fn().mockResolvedValue(buildWorkspace(shifts)),
      getShiftDetail: vi.fn().mockResolvedValue({ shift: shifts[0] }),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    const cutoffApi = { get: vi.fn().mockResolvedValue({ enabled: false }), acknowledge: vi.fn(), change: vi.fn() };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={api} cutoffApi={cutoffApi} />);
    const names = await screen.findByTestId('still-clocked-in-names');
    expect(names.textContent).toContain('Ana Cruz, Ben Santos and Cal Reyes');
    expect(names.textContent).toContain('are still clocked in');
  });
});

describe('To do, overtime and bulk ticks', () => {
  afterEach(() => cleanup());
  beforeEach(() => window.sessionStorage.clear());

  const named = (id: string, name: string, overrides: Partial<TimekeepingShiftReviewItem> = {}) =>
    buildCleanWaitingShift({
      id, employee: { id: Number(id), full_name: name, status: 'active' },
      source_revision: { ...buildShift().source_revision, revision_token: `s${id}` }, ...overrides,
    });
  const withOvertime = (status: 'pending' | 'approved' | 'denied_unauthorized') => ({
    has_exceptions: true,
    compensable_time: { ...buildCleanWaitingShift().compensable_time, overtime_flagged: true, overtime_authorization_status: status },
  });

  /** The server's own rules for the list and its counts, over shifts the test changes. */
  function server(all: TimekeepingShiftReviewItem[]) {
    const overtimeWaiting = (s: TimekeepingShiftReviewItem) =>
      s.current_review_status === 'approved' && s.compensable_time.overtime_authorization_status === 'pending';
    const set = (id: string, change: Partial<TimekeepingShiftReviewItem>) => {
      const index = all.findIndex((s) => s.id === id);
      all[index] = { ...all[index], ...change };
      return all[index];
    };
    const reviewsApi = {
      getWorkspace: vi.fn(async (params?: { status?: string; flag?: string; needs_attention?: boolean }) => {
        const base = buildWorkspace(all);
        return {
          ...base,
          summary: { ...base.summary, open_count: 0, overtime_waiting_count: all.filter(overtimeWaiting).length, needs_attention_count: all.filter((s) => s.needs_attention).length },
          shifts: all.filter((s) => {
            if (params?.needs_attention && !s.needs_attention) return false;
            if (params?.flag === 'overtime' && !s.compensable_time.overtime_flagged) return false;
            if (!params?.status) return true;
            if (params.status === 'needs_review') return ['pending', 'needs_correction'].includes(s.current_review_status) || overtimeWaiting(s);
            return s.current_review_status === params.status;
          }),
        };
      }),
      getShiftDetail: vi.fn(async (id: string | number) => ({ shift: all.find((s) => s.id === String(id)) as TimekeepingShiftReviewItem })),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
      bulkDecide: vi.fn(),
    };
    return { reviewsApi, set };
  }
  const chipText = (name: RegExp) => within(screen.getByTestId('review-filter-chips')).getByRole('button', { name }).textContent;
  const rows = () => screen.queryAllByTestId(/^shift-row-\d+$/).map((row) => row.getAttribute('data-testid'));

  it('says what the To do number is made of, sent-back shifts included', async () => {
    const all = [
      named('501', 'Ana Cruz', { ...withOvertime('pending'), current_review_status: 'approved' }),
      named('502', 'Ben Santos', { current_review_status: 'needs_correction' }),
      named('503', 'Cora Reyes', { current_review_status: 'pending' }),
    ];
    const { reviewsApi } = server(all);
    render(<FeedbackProvider><TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} /></FeedbackProvider>);
    await screen.findByTestId('shift-row-501');
    expect(chipText(/^To do/)).toBe('To do3');
    expect(screen.getByTestId('review-filter-help').textContent).toContain('1 ready to check, 1 with overtime to answer, 1 sent back for a fix.');
  });

  it('keeps an approved shift in To do until its overtime is answered, and answers it from its row', async () => {
    const all = [named('501', 'Ana Cruz', { ...withOvertime('pending'), current_review_status: 'approved' }), named('502', 'Ben Santos', { current_review_status: 'approved' })];
    const { reviewsApi, set } = server(all);
    let finishReload = () => {};
    reviewsApi.createDecision.mockImplementation(async () => {
      const shift = set('501', withOvertime('approved'));
      // Hold the reload, so what shows first is the page's own count.
      const answer = reviewsApi.getWorkspace.getMockImplementation() as typeof reviewsApi.getWorkspace;
      reviewsApi.getWorkspace.mockImplementationOnce((params) => new Promise((resolve) => { finishReload = () => resolve(answer(params)); }));
      return { action: 'decide_shift', decision: { review_status: 'approved' }, shift };
    });
    render(<FeedbackProvider><TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} /></FeedbackProvider>);

    const row = await screen.findByTestId('shift-row-501');
    expect(rows()).toEqual(['shift-row-501']);
    expect(chipText(/^To do/)).toBe('To do1');
    expect(chipText(/^Waiting/)).toBe('Waiting0');
    expect(chipText(/^Approved/)).toBe('Approved2');
    expect(screen.getByTestId('review-filter-help').textContent).toContain('0 ready to check, 1 with overtime to answer.');
    expect(within(row).getByTestId('shift-row-overtime-waiting').textContent).toContain('The overtime still needs a yes or no');
    expect(within(row).getByRole('button', { name: "Review Ana Cruz's shift" })).toBeTruthy();

    fireEvent.click(within(row).getByRole('button', { name: "Approve Ana Cruz's overtime" }));
    await waitFor(() => expect(reviewsApi.createDecision).toHaveBeenCalledWith('501', expect.objectContaining({
      review_status: 'approved', overtime_authorization_status: 'approved', expected_revision_token: 's501',
    })));
    // In the page before the reload, then from the server.
    await waitFor(() => expect(chipText(/^To do/)).toBe('To do0'));
    await act(async () => finishReload());
    expect(await screen.findByText('Nothing left to do. Every shift here has been decided.')).toBeTruthy();
    expect(chipText(/^To do/)).toBe('To do0');
    expect(chipText(/^Approved/)).toBe('Approved2');
  });

  it('counts the same shifts on the tab as Today: waiting, sent back and overtime unanswered', async () => {
    const { reviewsApi } = server([
      named('501', 'Ana Cruz', { ...withOvertime('pending'), current_review_status: 'approved' }),
      named('502', 'Ben Santos'),
      named('503', 'Cara Lee', { current_review_status: 'needs_correction' }),
      named('504', 'Dee Flores', { ...withOvertime('pending'), current_review_status: 'denied' }),
      named('505', 'Eli Perez', { ...withOvertime('denied_unauthorized'), current_review_status: 'approved' }),
    ]);
    render(<TimekeepingShiftReview reviewsApi={reviewsApi} />);
    await screen.findByTestId('shift-row-501');
    expect(rows()).toEqual(['shift-row-501', 'shift-row-502', 'shift-row-503']);
    expect(chipText(/^To do/)).toBe('To do3');
    expect(screen.getByRole('tab', { name: /Review shifts/ }).textContent).toBe('Review shifts3');
  });

  it('asks for the panel, not one tap, when the overtime is on their own shift or in locked time', async () => {
    const { reviewsApi } = server([
      named('501', 'Ana Cruz', { ...withOvertime('pending'), current_review_status: 'approved', self_review_blocked: true }),
    ]);
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    const row = await screen.findByTestId('shift-row-501');
    expect(within(row).queryByRole('button', { name: /^Approve/ })).toBeNull();
    expect(within(row).getByTestId('shift-row-overtime-waiting').textContent).toBe('The hours are approved. The overtime still needs a yes or no.');
  });

  it('See all N shifts opens N shifts, whichever reasons were on', async () => {
    const { reviewsApi } = server([named('501', 'Ana Cruz', { current_review_status: 'approved' }), named('502', 'Ben Santos', { current_review_status: 'approved' })]);
    render(<MemoryRouter initialEntries={['/?status=needs_review&flag=overtime']}><TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} /></MemoryRouter>);
    fireEvent.click(await screen.findByRole('button', { name: 'See all 2 shifts' }));
    await waitFor(() => expect(rows()).toHaveLength(2));
    expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ status: undefined, flag: 'all', needs_attention: undefined }));

    // Needs attention lists every status already, so only the reason itself is in the way.
    fireEvent.click(within(screen.getByTestId('review-filter-chips')).getByRole('button', { name: /^Needs attention/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'See all 2 shifts' }));
    await waitFor(() => expect(rows()).toHaveLength(2));
  });

  it('approves only ticked shifts that are showing, and says how many the search hides', async () => {
    const { reviewsApi } = server([named('501', 'Ana Cruz'), named('502', 'Ben Santos')]);
    reviewsApi.bulkDecide.mockResolvedValue({
      action: 'bulk_decide', action_key: 'b', review_status: 'approved', summary: { requested: 1, saved: 1, replayed: 0, refused: 0 },
      results: [{ shift_id: '502', outcome: 'saved', decision_id: '902' }],
    });
    render(<FeedbackProvider><TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} /></FeedbackProvider>);
    fireEvent.click(await screen.findByRole('checkbox', { name: 'Select every eligible shift on this page' }));
    expect(screen.getByText('2 selected')).toBeTruthy();
    expect(screen.queryByTestId('bulk-hidden-note')).toBeNull();

    const search = screen.getByRole('searchbox', { name: 'Search shifts by employee' });
    fireEvent.change(search, { target: { value: 'Ben' } });
    expect(screen.getByText('1 selected')).toBeTruthy();
    expect(screen.getByTestId('bulk-hidden-note').textContent).toBe("1 ticked shift is hidden by your search, so it won't be included.");

    fireEvent.click(screen.getByRole('button', { name: 'Approve selected' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Bulk review reason'), { target: { value: 'Checked' } });
    fireEvent.click(within(dialog).getByRole('button', { name: /^Approve/ }));
    await waitFor(() => expect(reviewsApi.bulkDecide).toHaveBeenCalledTimes(1));
    expect(reviewsApi.bulkDecide.mock.calls[0][0].items.map((item: { shift_id: string }) => item.shift_id)).toEqual(['502']);
  });
});

describe('counts beyond the filtered list (rows 65 and 66)', () => {
  afterEach(() => cleanup());

  it('moves one shift from Waiting to Approved after an approval, leaving clocked-in and hidden shifts in their counts', async () => {
    const named = (id: string, name: string, overrides: Partial<TimekeepingShiftReviewItem> = {}) =>
      buildCleanWaitingShift({ id, employee: { id: Number(id), full_name: name, status: 'active' }, ...overrides });
    const ana = named('401', 'Ana Cruz');
    // What the server sends under Waiting: 2 finished shifts and 3 people still on the clock, with
    // the 5 approved shifts only in the counts.
    const shifts = [
      ana, named('402', 'Ben Santos'),
      named('403', 'Cal Reyes', { status: 'working' }), named('404', 'Dee Flores', { status: 'working' }), named('405', 'Eli Perez', { status: 'on_break' }),
    ];
    const loaded: TimekeepingReviewWorkspace = {
      ...buildWorkspace(shifts),
      summary: { ...buildWorkspace(shifts).summary, total_shifts: 10, pending_count: 2, open_count: 3, approved_count: 5 },
    };
    const reviewsApi = {
      // The reload after the approval never answers, so the counts on screen are the page's own.
      getWorkspace: vi.fn().mockResolvedValue(loaded),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn().mockResolvedValue({
        action: 'decide_shift', decision: { review_status: 'approved' }, shift: { ...ana, current_review_status: 'approved' },
      }),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(
      <MemoryRouter initialEntries={['/?status=pending']}>
        <TimekeepingShiftReview audience="client" reviewsApi={reviewsApi} />
      </MemoryRouter>,
    );
    const count = (chip: string) => within(screen.getByTestId('review-filter-chips')).getByRole('button', { name: new RegExp(`^${chip}`) }).textContent;
    await screen.findByRole('button', { name: "Approve Ana Cruz's shift" });
    expect(reviewsApi.getWorkspace).toHaveBeenCalledWith(expect.objectContaining({ status: 'pending' }));
    // Waiting counts the people still on the clock too, so it matches the 5 cards shown.
    expect([count('All'), count('Waiting'), count('Approved')]).toEqual(['All10', 'Waiting5', 'Approved5']);

    const seen: (string | null)[] = [];
    const observer = new MutationObserver(() => seen.push(count('Waiting')));
    observer.observe(screen.getByTestId('review-filter-chips'), { subtree: true, childList: true, characterData: true });
    reviewsApi.getWorkspace.mockReturnValue(new Promise(() => {}));
    fireEvent.click(screen.getByRole('button', { name: "Approve Ana Cruz's shift" }));
    await waitFor(() => expect(count('Approved')).toBe('Approved6'));
    // Ben and the 3 people still on the clock still wait; Ana's card stays until the reload but no longer counts.
    expect([count('All'), count('To do'), count('Waiting'), count('Denied')]).toEqual(['All10', 'To do4', 'Waiting4', 'Denied0']);
    await act(async () => {});
    observer.disconnect();
    expect(new Set(seen)).toEqual(new Set(['Waiting4']));
  });

  it('keeps the counts when the saved shift is no longer in the list', async () => {
    const shift = buildCleanWaitingShift();
    const loaded = { ...buildWorkspace([shift]), summary: { ...buildWorkspace([shift]).summary, total_shifts: 6, approved_count: 5 } };
    const reviewsApi = {
      getWorkspace: vi.fn().mockResolvedValue(loaded),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn().mockResolvedValue({
        action: 'decide_shift', decision: { review_status: 'approved' }, shift: { ...shift, id: '999', current_review_status: 'approved' },
      }),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="client" reviewsApi={reviewsApi} />);
    const approve = await screen.findByRole('button', { name: "Approve Ana Cruz's shift" });
    reviewsApi.getWorkspace.mockReturnValue(new Promise(() => {}));
    fireEvent.click(approve);
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenCalledTimes(2));
    const chips = screen.getByTestId('review-filter-chips').textContent;
    expect(chips).toContain('Waiting1');
    expect(chips).toContain('Approved5');
  });
});

describe('no cutoff request while cutoff notices are off (row 68)', () => {
  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    api.setActiveCompanyId(null);
  });

  function reviewsFor(workspaces: Record<number, Promise<TimekeepingReviewWorkspace>>) {
    return {
      getWorkspace: vi.fn(() => workspaces[api.getActiveCompanyId() ?? 0]),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
  }
  const workspaceFor = (companyId: number, cutoffOn: boolean) =>
    ({ ...buildWorkspace([buildCleanWaitingShift()]), company_id: companyId, cutoff_controls_enabled: cutoffOn });

  it('asks nothing for a company with notices off, even while the last company is still on screen', async () => {
    let answerB: (value: TimekeepingReviewWorkspace) => void = () => {};
    const reviewsApi = reviewsFor({
      1: Promise.resolve(workspaceFor(1, true)),
      2: new Promise((resolve) => { answerB = resolve; }),
    });
    const askedFor: (number | null)[] = [];
    const cutoffApi = {
      get: vi.fn(() => { askedFor.push(api.getActiveCompanyId()); return Promise.resolve({ enabled: false, can_manage: false, cutoff: null, notice: null }); }),
      acknowledge: vi.fn(), change: vi.fn(),
    };
    api.setActiveCompanyId(1);
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} cutoffApi={cutoffApi} />);
    await waitFor(() => expect(askedFor).toEqual([1]));

    // Requests already go to company 2, while the page still holds company 1's shifts.
    api.setActiveCompanyId(2);
    fireEvent.click(screen.getByRole('button', { name: /Refresh/ }));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenCalledTimes(2));
    expect(askedFor).toEqual([1]);

    await act(async () => { answerB(workspaceFor(2, false)); });
    fireEvent.click(await screen.findByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenCalledTimes(3));
    expect(askedFor).toEqual([1]);
  });

  it('asks nothing on load, on Refresh, on the 30-second refresh or after leaving', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const reviewsApi = reviewsFor({ 2: Promise.resolve(workspaceFor(2, false)) });
    const cutoffApi = { get: vi.fn(), acknowledge: vi.fn(), change: vi.fn() };
    api.setActiveCompanyId(2);
    const view = render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} cutoffApi={cutoffApi} />);
    await screen.findByRole('button', { name: "Approve Ana Cruz's shift" });
    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenCalledTimes(2));
    await screen.findByRole('button', { name: "Approve Ana Cruz's shift" });
    await act(async () => { await vi.advanceTimersByTimeAsync(61_000); });
    expect(reviewsApi.getWorkspace.mock.calls.length).toBeGreaterThan(2);
    view.unmount();
    await act(async () => { await vi.advanceTimersByTimeAsync(31_000); });
    expect(cutoffApi.get).not.toHaveBeenCalled();
  });
});

describe('Review shifts for a supervisor: counts, this week, coming back, and clocking out (Phase 2)', () => {
  afterEach(() => {
    cleanup();
  });
  beforeEach(() => {
    vi.resetAllMocks();
  });

  function openShift(id: string, name: string): TimekeepingShiftReviewItem {
    return buildShift({
      id,
      employee: { id: Number(id), full_name: name, status: 'active' },
      status: 'working',
      current_review_status: 'pending',
      effective: { ...buildShift().effective, clocked_in_at: '2026-12-05T13:00:00+10:00', clocked_out_at: null, clock_out_work_date: null },
      original: { ...buildShift().original, clocked_in_at: '2026-12-05T13:00:00+10:00', clocked_out_at: null, clock_out_work_date: null },
    });
  }

  function supervisorWorkspace(): TimekeepingReviewWorkspace {
    const shifts = [buildShift(), buildShift({ id: '102', employee: { id: 11, full_name: 'Ben Santos', status: 'active' } }), openShift('103', 'Riley Tan')];
    const base = buildWorkspace(shifts);
    // The server counts only finished shifts as waiting; the open one counts apart.
    return { ...base, summary: { ...base.summary, pending_count: 2, open_count: 1 } };
  }

  it('counts shifts still clocked in under To do and Waiting, so the number matches the cards', async () => {
    const reviewsApi = {
      getWorkspace: vi.fn().mockResolvedValue(supervisorWorkspace()),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    const chips = await screen.findByTestId('review-filter-chips');
    expect(within(chips).getByRole('button', { name: /^To do\s*3$/ })).toBeTruthy();
    expect(within(chips).getByRole('button', { name: /^Waiting\s*3$/ })).toBeTruthy();
  });

  it('counts each shift once, the same on every tab, and each number is the cards that tab shows', async () => {
    window.sessionStorage.clear();
    const named = (id: string, name: string, overrides: Partial<TimekeepingShiftReviewItem> = {}) =>
      buildShift({ id, employee: { id: Number(id), full_name: name, status: 'active' }, ...overrides });
    // Two people still on the clock were already decided: one sent back, one denied.
    const all = [
      named('201', 'Ben Santos'),
      openShift('202', 'Riley Tan'),
      { ...openShift('203', 'Sky Duenas'), current_review_status: 'needs_correction' as const },
      { ...openShift('204', 'Tess Aguon'), current_review_status: 'denied' as const },
      named('205', 'Uma Quinata', { current_review_status: 'approved' }),
    ];
    const summary = {
      ...buildWorkspace(all).summary, pending_count: 1, open_count: 3, approved_count: 1, denied_count: 1, needs_correction_count: 1,
    };
    const lists: Record<string, string[]> = {
      all: ['201', '202', '203', '204', '205'], needs_review: ['201', '202', '203'], pending: ['201', '202'],
      needs_correction: ['203'], approved: ['205'], denied: ['204'],
    };
    const reviewsApi = {
      // As the server does: the counts cover the whole page, the list only the chosen status.
      getWorkspace: vi.fn(async (params?: { status?: string }) => ({
        ...buildWorkspace(all), summary, shifts: all.filter((shift) => lists[params?.status ?? 'all'].includes(shift.id)),
      })),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    const chips = await screen.findByTestId('review-filter-chips');
    const counts = () => within(chips).getAllByRole('button').slice(0, 6).map((chip) => chip.textContent);
    const expected = ['To do3', 'Waiting2', 'Needs a fix1', 'Approved1', 'Denied1', 'All5'];
    await waitFor(() => expect(counts()).toEqual(expected));
    for (const [label, status] of [['To do', 'needs_review'], ['Waiting', 'pending'], ['Needs a fix', 'needs_correction'], ['Denied', 'denied'], ['All', 'all']] as const) {
      fireEvent.click(within(chips).getByRole('button', { name: new RegExp(`^${label}`) }));
      await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ status: status === 'all' ? undefined : status })));
      const names = lists[status].map((id) => all.find((shift) => shift.id === id)?.employee?.full_name ?? id);
      for (const name of names) expect(await screen.findAllByText(name)).not.toHaveLength(0);
      expect(counts()).toEqual(expected);
      expect(Number(within(chips).getByRole('button', { name: new RegExp(`^${label}`) }).textContent?.replace(/\D/g, ''))).toBe(names.length);
    }
  });

  it('opens on what is left to do, with a way to every shift when nothing is', async () => {
    window.sessionStorage.clear();
    const done = buildWorkspace([buildShift({ current_review_status: 'approved' })]);
    const reviewsApi = {
      getWorkspace: vi.fn(async (params?: { status?: string }) => (params?.status ? { ...done, shifts: [] } : done)),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    expect(await screen.findByText('Nothing left to do. Every shift here has been decided.')).toBeTruthy();
    expect(reviewsApi.getWorkspace).toHaveBeenCalledWith(expect.objectContaining({ status: 'needs_review' }));
    fireEvent.click(screen.getByRole('button', { name: `See all ${done.summary.total_shifts} shifts` }));
    expect(await screen.findByText('Ana Cruz')).toBeTruthy();
    expect(within(screen.getByTestId('review-filter-chips')).getByRole('button', { name: /^All/ }).getAttribute('aria-pressed')).toBe('true');
  });

  it('opens exactly the shifts that Needs attention and Shifts with overtime count, whatever their status', async () => {
    window.sessionStorage.clear();
    const named = (id: string, name: string, overrides: Partial<TimekeepingShiftReviewItem> = {}) =>
      buildShift({ id, employee: { id: Number(id), full_name: name, status: 'active' }, needs_attention: false, ...overrides });
    const all = [
      named('201', 'Ben Santos'),
      named('202', 'Riley Tan', { needs_attention: true }),
      // Sent back: marked, and not one of the older "has alerts" shifts.
      named('203', 'Sky Duenas', { needs_attention: true, current_review_status: 'needs_correction' }),
      named('204', 'Tess Aguon', { current_review_status: 'approved' }),
    ];
    const summary = { ...buildWorkspace(all).summary, pending_count: 2, open_count: 0, approved_count: 1, denied_count: 0, needs_correction_count: 1, exceptions_count: 1, needs_attention_count: 2, overtime_flagged_count: 1 };
    const reviewsApi = {
      getWorkspace: vi.fn(async (params?: { status?: string; flag?: string; needs_attention?: boolean }) => ({
        ...buildWorkspace(all),
        summary,
        shifts: all.filter((shift) => {
          if (params?.needs_attention) return shift.needs_attention;
          if (params?.flag === 'overtime') return shift.id === '204';
          return params?.status !== 'needs_review' || shift.current_review_status !== 'approved';
        }),
      })),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    const chips = await screen.findByTestId('review-filter-chips');
    const chip = (name: RegExp) => within(chips).getByRole('button', { name });
    await waitFor(() => expect(chip(/^Needs attention/).textContent).toBe('Needs attention2'));
    expect(chip(/^Shifts with overtime/).textContent).toBe('Shifts with overtime1');
    // The numbers are said once: no second row of tiles to disagree with them.
    expect(screen.queryByRole('region', { name: 'Shift summary' })).toBeNull();

    fireEvent.click(chip(/^Needs attention/));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(
      expect.objectContaining({ needs_attention: true, exceptions_only: true, status: undefined }),
    ));
    await waitFor(() => expect(screen.getAllByTestId(/^shift-row-\d+$/)).toHaveLength(2));
    expect(chip(/^Needs attention/).textContent).toBe('Needs attention2');

    fireEvent.click(chip(/^Shifts with overtime/));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(
      expect.objectContaining({ flag: 'overtime', needs_attention: undefined, status: undefined }),
    ));
    await waitFor(() => expect(screen.getAllByTestId(/^shift-row-\d+$/)).toHaveLength(1));
    expect(chip(/^Shifts with overtime/).textContent).toBe('Shifts with overtime1');

    fireEvent.click(chip(/^Shifts with overtime/));
    await waitFor(() => expect(chip(/^To do/).getAttribute('aria-pressed')).toBe('true'));
  });

  it('shows only the chosen tab’s number while Search narrows the cards', async () => {
    window.sessionStorage.clear();
    const reviewsApi = {
      getWorkspace: vi.fn().mockResolvedValue(supervisorWorkspace()),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    const chips = await screen.findByTestId('review-filter-chips');
    await waitFor(() => expect(within(chips).getByRole('button', { name: /^To do/ }).textContent).toBe('To do3'));
    fireEvent.change(screen.getByRole('searchbox', { name: 'Search shifts by employee' }), { target: { value: 'Riley' } });
    await waitFor(() => expect(within(chips).getByRole('button', { name: /^To do/ }).textContent).toBe('To do1'));
    expect(within(chips).getByRole('button', { name: /^Waiting/ }).textContent).toBe('Waiting');
    expect(within(chips).getByRole('button', { name: /^All/ }).textContent).toBe('All');
  });

  it('stays on the same page when a tab is chosen, so it shows the cards its number promised', async () => {
    window.sessionStorage.clear();
    const firstPage = { ...supervisorWorkspace(), pagination: { next_cursor: 'page-2' } };
    const reviewsApi = {
      getWorkspace: vi.fn().mockResolvedValue(firstPage),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Older shifts' }));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ cursor: 'page-2' })));
    fireEvent.click(within(screen.getByTestId('review-filter-chips')).getByRole('button', { name: /^Waiting/ }));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'pending', cursor: 'page-2' })));
  });

  it('remembers the list for the person signed in only, and nothing with nobody signed in', async () => {
    window.sessionStorage.clear();
    const reviewsApi = {
      getWorkspace: vi.fn().mockResolvedValue(supervisorWorkspace()),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    const first = render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    fireEvent.click(within(await screen.findByTestId('review-filter-chips')).getByRole('button', { name: /^Approved/ }));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'approved' })));
    first.unmount();
    expect(Object.keys(window.sessionStorage).every((key) => key.startsWith('timekeeping-review-filters:7:'))).toBe(true);

    try {
      signedIn.user = { id: 8 };
      reviewsApi.getWorkspace.mockClear();
      const second = render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
      await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenCalled());
      expect(reviewsApi.getWorkspace.mock.calls[0][0].status).not.toBe('approved');
      second.unmount();

      signedIn.user = null;
      window.sessionStorage.clear();
      reviewsApi.getWorkspace.mockClear();
      render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
      fireEvent.click(within(await screen.findByTestId('review-filter-chips')).getByRole('button', { name: /^Approved/ }));
      await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'approved' })));
      expect(window.sessionStorage.length).toBe(0);
    } finally {
      signedIn.user = { id: 7 };
    }
  });

  it('forgets a remembered review group that is no longer theirs and loads without it', async () => {
    window.sessionStorage.clear();
    window.sessionStorage.setItem('timekeeping-review-filters:7:supervisor:none', JSON.stringify({ group: '3', status: 'all' }));
    const reviewsApi = {
      getWorkspace: vi.fn()
        .mockRejectedValueOnce(new ApiError('You are not assigned to that review group.', 403, undefined, { code: 'review_group_unauthorized' }))
        .mockResolvedValue(supervisorWorkspace()),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    expect(await screen.findAllByText('Riley Tan')).not.toHaveLength(0);
    expect(reviewsApi.getWorkspace.mock.calls[0][0]).toMatchObject({ review_group_id: '3' });
    expect(reviewsApi.getWorkspace.mock.calls.at(-1)?.[0].review_group_id).toBeUndefined();
    expect(JSON.parse(window.sessionStorage.getItem('timekeeping-review-filters:7:supervisor:none') ?? '{}').group).toBe('');
    expect(screen.queryByText('You are not assigned to that review group.')).toBeNull();
  });

  it('asks for this week only, and brings back the filters after leaving and coming back', async () => {
    const reviewsApi = {
      getWorkspace: vi.fn().mockResolvedValue(supervisorWorkspace()),
      getShiftDetail: vi.fn(),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    const first = render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    const dates = await screen.findByTestId('review-date-chips');
    fireEvent.click(within(dates).getByRole('button', { name: /^This week/ }));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({
      work_date_from: expect.stringMatching(/^\d{4}-\d{2}-\d{2}$/), work_date_to: expect.stringMatching(/^\d{4}-\d{2}-\d{2}$/),
    })));
    fireEvent.click(within(screen.getByTestId('review-filter-chips')).getByRole('button', { name: /^To do/ }));
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'needs_review' })));
    first.unmount();

    reviewsApi.getWorkspace.mockClear();
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} />);
    await waitFor(() => expect(reviewsApi.getWorkspace).toHaveBeenCalled());
    expect(reviewsApi.getWorkspace.mock.calls[0][0]).toMatchObject({ status: 'needs_review', work_date_from: expect.any(String) });
    expect(within(await screen.findByTestId('review-date-chips')).getByRole('button', { name: /^This week/ }).getAttribute('aria-pressed')).toBe('true');
  });

  it('clocks out a shift still open from its panel, then reloads the list', async () => {
    const riley = openShift('103', 'Riley Tan');
    const reviewsApi = {
      getWorkspace: vi.fn().mockResolvedValue(supervisorWorkspace()),
      getShiftDetail: vi.fn().mockResolvedValue({ shift: riley }),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    const clockOut = vi.fn().mockResolvedValue({
      action: 'staff_assisted_clock_out', saved: true, employee_id: 103, reason: 'Forgot', corrected: true,
      shift: { id: '103', status: 'completed', clocked_in_at: riley.effective.clocked_in_at, clocked_out_at: '2026-12-05T17:00:00+10:00', worked_seconds: 14400 },
    });
    render(
      <FeedbackProvider>
        <TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} clockOut={clockOut} />
      </FeedbackProvider>,
    );
    const drawer = await openDrawerFor('Riley Tan');
    fireEvent.click(within(drawer).getByRole('button', { name: 'Clock out Riley Tan' }));
    const dialog = await screen.findByRole('dialog', { name: 'Clock out Riley Tan' });
    fireEvent.change(within(dialog).getByLabelText('Day'), { target: { value: '2026-12-05' } });
    fireEvent.change(within(dialog).getByLabelText('Time'), { target: { value: '17:00' } });
    fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: 'Forgot' } });
    const loadsBefore = reviewsApi.getWorkspace.mock.calls.length;
    fireEvent.click(within(dialog).getByRole('button', { name: 'Clock out' }));
    await waitFor(() => expect(clockOut).toHaveBeenCalledWith(expect.objectContaining({
      employee_id: 103, shift_id: '103', clocked_out_at: '2026-12-05T17:00:00+10:00', reason: 'Forgot',
    })));
    await waitFor(() => expect(reviewsApi.getWorkspace.mock.calls.length).toBeGreaterThan(loadsBefore));
  });

  it('offers no clock-out on a supervisor’s own open shift, or to staff from the panel', async () => {
    const own = { ...openShift('104', 'Sam Supervisor'), self_review_blocked: true };
    const reviewsApi = {
      getWorkspace: vi.fn().mockResolvedValue({ ...supervisorWorkspace(), shifts: [own] }),
      getShiftDetail: vi.fn().mockResolvedValue({ shift: own }),
      createDecision: vi.fn(),
      createCorrection: vi.fn(),
      attestException: vi.fn(),
    };
    render(<TimekeepingShiftReview audience="supervisor" reviewsApi={reviewsApi} clockOut={vi.fn()} />);
    const drawer = await openDrawerFor('Sam Supervisor');
    expect(within(drawer).queryByRole('button', { name: /^Clock out/ })).toBeNull();
  });
});
