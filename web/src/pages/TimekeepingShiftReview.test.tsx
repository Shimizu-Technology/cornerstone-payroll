// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import TimekeepingShiftReview from '@/pages/TimekeepingShiftReview';
import { formatBreakLabel } from '@/pages/timekeeping-review/review-formatters';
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

async function openDrawerFor(workerName: string, action: 'Fix' | 'Details' = 'Fix') {
  const buttonName = action === 'Fix' ? `Fix ${workerName}'s shift` : `Details for ${workerName}'s shift`;
  fireEvent.click(await screen.findByRole('button', { name: buttonName }));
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
  });

  it('formats short (<30 min) meal breaks, qualifying unpaid meals, and rest breaks in plain English (p1.12 nit #4)', () => {
    expect(
      formatBreakLabel({
        break_type: 'unpaid_meal',
        paid: true,
        duration_seconds: 1200,
        qualifying_unpaid_meal: false,
      }),
    ).toBe('Meal break · Paid (under 30 min)');

    expect(
      formatBreakLabel({
        break_type: 'unpaid_meal',
        paid: false,
        duration_seconds: 1800,
        qualifying_unpaid_meal: true,
      }),
    ).toBe('Meal break · Unpaid');

    expect(
      formatBreakLabel({
        break_type: 'paid_rest',
        paid: true,
        duration_seconds: 900,
        qualifying_unpaid_meal: false,
      }),
    ).toBe('Rest break · Paid');
  });

  it('one-click Approve submits approved with null reason, blocks double-submit, updates badge, and shows error on failure', async () => {
    const waiting = buildShift({
      compensable_time: {
        ...buildShift().compensable_time,
        overtime_flagged: false,
        overtime_authorization_status: 'not_applicable',
      },
    });
    const approved = buildShift({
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
          compensable_worked_seconds: 36000,
          reason: null,
          decided_at: '2026-12-05T19:00:00+10:00',
          metadata: {},
        },
        shift: approved,
      });
    });

    expect(await screen.findByText(/Approved Ana Cruz's shift \(10\.00 h\)\./)).toBeTruthy();
    const row = screen.getByTestId('shift-row-101');
    expect(within(row).getByText('Approved')).toBeTruthy();
    expect(screen.queryByRole('button', { name: "Approve Ana Cruz's shift" })).toBeNull();

    // Error handling when one-click approve fails
    cleanup();
    const secondShift = buildShift({ id: '102', employee: { id: 12, full_name: 'Ben Santos', status: 'active' } });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([secondShift]));
    vi.mocked(timekeepingReviewsApi.createDecision).mockRejectedValueOnce(new ApiError('Pay period is locked.', 422));

    render(<TimekeepingShiftReview />);
    fireEvent.click(await screen.findByRole('button', { name: "Approve Ben Santos's shift" }));
    expect(await screen.findByText('Pay period is locked.')).toBeTruthy();
  });

  it('keeps single-line data-scroll-row filter chips, filters by status and search, and reaches older shifts through an empty page', async () => {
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
    expect(chipRow.className).toContain('flex-nowrap');
    expect(chipRow.className).toContain('overflow-x-auto');
    expect(chipRow.className).toContain('whitespace-nowrap');

    // Client-side search filters cleanly
    const search = screen.getByLabelText('Search shifts by employee');
    fireEvent.change(search, { target: { value: 'nobody' } });
    expect(screen.getByText(/No shifts match “nobody”/)).toBeTruthy();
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

  it('shows plain-English labels (Waiting, Needs a fix, Time clock, Still clocked in) and short meal break wording instead of jargon', async () => {
    const shift = buildShift({
      status: 'working',
      current_review_status: 'needs_correction',
      entry_source: 'phone',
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
          notes: 'Short lunch',
        },
      ],
    });
    shift.punches[0].capture_channel = 'kiosk';
    shift.original.clocked_in_at = '2026-12-08T18:50:57.121539+10:00';
    shift.original.clocked_out_at = null;
    shift.effective.clocked_in_at = '2026-12-08T18:50:57.121539+10:00';
    shift.effective.clocked_out_at = null;
    shift.pay_policy.work_profile.overtime_status = 'needs_review';
    shift.pay_policy.work_profile.confirmation_status = 'needs_confirmation';

    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValue(buildWorkspace([shift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValue({ shift });

    render(<TimekeepingShiftReview />);
    const row = await screen.findByTestId('shift-row-101');
    expect(within(row).getByText(/Time clock/)).toBeTruthy();
    expect(within(row).getByText('Needs a fix')).toBeTruthy();
    expect(within(row).getAllByText(/Still clocked in/).length).toBeGreaterThan(0);
    expect(within(row).getByText(/Meal break · Paid \(under 30 min, 20m\)/)).toBeTruthy();
    expect(screen.queryByText(/Pending review/i)).toBeNull();
    expect(screen.queryByText(/Unpaid Meal · Paid/i)).toBeNull();
    expect(screen.queryByText(/121539/)).toBeNull();
    expect(screen.queryByText(/needs_review/)).toBeNull();

    // Open Fix drawer and verify History & audit log
    const dialog = await openDrawerFor('Ana Cruz');
    openHistoryIn(dialog);
    expect(within(dialog).getByText('In: Dec 8, 2026, 6:50:57 PM ChST')).toBeTruthy();
    expect(within(dialog).getByText('Out: Still clocked in')).toBeTruthy();
    expect(within(dialog).getByText('Meal break · Paid (under 30 min)')).toBeTruthy();
    expect(within(dialog).getByText(/Overtime status: Needs review \(Needs confirmation\)/)).toBeTruthy();
  });

  it('shows original capture evidence and identifies a review-group workweek subtotal inside the Fix drawer', async () => {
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
    expect(within(within(dialog).getByRole('region', { name: 'Original breaks' })).getByText('Meal break · Unpaid')).toBeTruthy();
    expect(
      within(within(dialog).getByRole('region', { name: 'Original recovery events' })).getByText('Confirmed with on-site crew lead'),
    ).toBeTruthy();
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

    fireEvent.click(screen.getByRole('button', { name: "Fix Ben Santos's shift" }));
    expect(await screen.findByText(/Loading shift details/)).toBeTruthy();

    // Close drawer and immediately open Kim Reyes before Ben's request rejects
    fireEvent.click(screen.getByRole('button', { name: 'Close shift details' }));
    fireEvent.click(screen.getByRole('button', { name: "Fix Kim Reyes's shift" }));

    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByRole('heading', { name: 'Kim Reyes' })).toBeTruthy();

    await act(async () => rejectOlderDetail(new ApiError('Scope denied for older selection', 403)));
    expect(within(dialog).getByRole('heading', { name: 'Kim Reyes' })).toBeTruthy();
    expect(screen.queryByText('Scope denied for older selection')).toBeNull();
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

    expect(await screen.findByText(/Overtime unapproved \(hours still paid\)/)).toBeTruthy();
  });

  it('allows approving from the Fix drawer without a note and requires a plain-English note for Needs a fix, Deny, and unapproved OT', async () => {
    const initial = buildShift();
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([initial]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: initial });

    render(<TimekeepingShiftReview />);
    const dialog = await openDrawerFor('Ana Cruz');

    const saveBtn = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' });

    // Approved + pending OT -> optional note, enabled immediately
    const optNote = within(dialog).getByLabelText<HTMLTextAreaElement>('Note for employee (optional)');
    expect(optNote.required).toBe(false);
    expect(saveBtn.disabled).toBe(false);

    // Needs a fix -> required note + helper text + disabled while empty/whitespace
    fireEvent.click(within(dialog).getByRole('radio', { name: 'Needs a fix' }));
    const reqNote = within(dialog).getByLabelText<HTMLTextAreaElement>('Note for employee (required)');
    expect(reqNote.required).toBe(true);
    expect(within(dialog).getByText(/Required for Needs a fix so the employee knows what to fix\./)).toBeTruthy();
    const fixSaveBtn = within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Needs a fix' });
    expect(fixSaveBtn.disabled).toBe(true);

    fireEvent.change(reqNote, { target: { value: '   ' } });
    expect(fixSaveBtn.disabled).toBe(true);

    fireEvent.change(reqNote, { target: { value: 'Missing meal punch' } });
    expect(fixSaveBtn.disabled).toBe(false);

    // Clear note, switch to Deny -> required
    fireEvent.change(reqNote, { target: { value: '' } });
    fireEvent.click(within(dialog).getByRole('radio', { name: 'Deny' }));
    expect(within(dialog).getByText(/Required when denying a shift so the employee and payroll record show why\./)).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Deny shift' }).disabled).toBe(true);

    // Switch back to Approve, then deny OT -> required
    fireEvent.click(within(dialog).getByRole('radio', { name: 'Approve' }));
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(false);

    fireEvent.change(within(dialog).getByLabelText('Overtime authorization'), {
      target: { value: 'denied_unauthorized' },
    });
    expect(within(dialog).getByLabelText('Note for employee (required)')).toBeTruthy();
    expect(
      within(dialog).getByText(/Required when marking overtime unapproved so the record shows why \(worked hours are still paid\)\./),
    ).toBeTruthy();
    expect(within(dialog).getByRole<HTMLButtonElement>('button', { name: 'Save & approve' }).disabled).toBe(true);
  });

  it('renders null decision reasons cleanly in History & audit log without "Reason: null"', async () => {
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
    const dialog = await openDrawerFor('Ana Cruz', 'Details');
    openHistoryIn(dialog);
    expect(within(dialog).getByText(/By Marco Manager on Dec 5, 2026/)).toBeTruthy();
    expect(within(dialog).queryByText(/Note:\s*(null|·)/i)).toBeNull();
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

    fireEvent.change(within(dialog).getByLabelText('Note for employee (optional)'), {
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
          corrected_unpaid_break_seconds: 1845,
          expected_correction_revision: 1,
          expected_revision_token: 's101:c1:d0',
        }),
      );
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
    const ownShift = buildShift({ self_review_blocked: true });
    vi.mocked(timekeepingReviewsApi.getWorkspace).mockResolvedValueOnce(buildWorkspace([ownShift]));
    vi.mocked(timekeepingReviewsApi.getShiftDetail).mockResolvedValueOnce({ shift: ownShift });

    render(<TimekeepingShiftReview />);
    expect(await screen.findByText('Own shift')).toBeTruthy();
    expect(screen.queryByRole('button', { name: "Approve Ana Cruz's shift" })).toBeNull();

    const dialog = await openDrawerFor('Ana Cruz');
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
      expect(preview(dialog)).toEqual({ 'Paid breaks': '4 h 50 min', 'Unpaid meals': '0 min', Worked: '8 h 30 min' });

      fireEvent.click(within(dialog).getByRole('checkbox', { name: /Take the real meal off this meal break/ }));
      expect(start.disabled).toBe(false);
      fireEvent.change(end, { target: { value: '2026-12-08T00:15:00' } });
      expect(preview(dialog)).toEqual({ 'Paid breaks': '15 min', 'Unpaid meals': '45 min', Worked: '7 h 45 min' });
      expect(within(dialog).getByLabelText<HTMLInputElement>('Unpaid meal (minutes)').value).toBe('45');
      expect(within(dialog).getByLabelText<HTMLInputElement>('Paid break (minutes)').value).toBe('15');
      expect(within(dialog).getByLabelText<HTMLInputElement>('Unpaid meal (minutes)').readOnly).toBe(true);
      expect(within(dialog).getByLabelText<HTMLInputElement>('Paid break (minutes)').readOnly).toBe(true);

      fireEvent.change(within(dialog).getByLabelText('Note for employee (optional)'), {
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

    it('UI-07: problems and the save result fill reserved space so the button never moves', async () => {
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
      fireEvent.click(within(dialog).getByRole('checkbox', { name: /Take the real meal off this meal break/ }));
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
        expect(statusLine.textContent).toBe('The real meal must fall inside the corrected shift.'),
      );
    });
  });
});
