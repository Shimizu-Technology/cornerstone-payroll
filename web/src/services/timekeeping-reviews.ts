import api, { ApiError } from '@/services/api';
import type { AttendanceSummary } from '@/services/timekeeping-schedule';
import type { TimekeepingShortLunch } from '@/lib/short-lunch';

export type ShiftReviewStatus = 'pending' | 'approved' | 'denied' | 'needs_correction';
export type ShiftDecisionStatus = 'approved' | 'denied' | 'needs_correction';
export type OvertimeAuthorizationStatus = 'not_applicable' | 'pending' | 'approved' | 'denied_unauthorized';

export interface TimekeepingReviewGroupSummary {
  id: number;
  name: string;
  code: string | null;
  status: 'active' | 'archived';
}

export interface TimekeepingShiftPunch {
  id: string;
  punch_type: string;
  capture_channel: string;
  occurred_at: string;
  work_date: string;
  timezone: string;
  notes: string | null;
  /** Who typed in a punch that wasn't clocked live: the worker in their own app, or a manager for them. */
  entered_by?: 'worker' | 'staff' | null;
  /** Set when the worker entered this clock-out time themselves ("I stopped earlier"): when they entered it. */
  worker_entered_at?: string | null;
  location_check?: TimekeepingLocationCheck | null;
}

/** p3.03: the stored result of a phone clock-in location check, never coordinates. */
export interface TimekeepingLocationCheck {
  result: 'inside' | 'outside' | 'refused' | 'unavailable' | 'no_site_pin';
  decision: 'allowed' | 'allowed_flagged' | 'blocked';
  reason: string | null;
  site_name: string | null;
  radius_meters: number | null;
  distance_meters: number | null;
  accuracy_meters: number | null;
}

/** A clock-in the site location rules refused, shown beside a location-blocked recovery. */
export interface TimekeepingLocationBlockAttempt {
  attempted_at: string;
  code: string;
  location_check: TimekeepingLocationCheck | null;
}

export interface TimekeepingShiftBreak {
  minimum_unpaid_meal_seconds?: number;
  id: string;
  break_type: string;
  status: string;
  paid: boolean;
  qualifying_unpaid_meal: boolean;
  started_at: string;
  ended_at: string | null;
  duration_seconds: number | null;
  notes: string | null;
  /** The company's name for the break (W-B1), e.g. "Lunch". */
  break_type_label?: string | null;
}

/** One finished unpaid lunch "Mark lunch paid (worked)" can pay (W-B1 `lunch_paid_sources`). */
export interface TimekeepingLunchPaidSource {
  break_id: string;
  label: string;
  started_at: string;
  ended_at: string;
  duration_seconds: number | null;
  meal_relief_source?: string | null;
  /** A correction already marked this lunch worked (paid). */
  marked_paid: boolean;
  /** The worker's "I worked during lunch" report: waiting until a reviewer marks it paid. */
  worker_report: {
    id: string;
    recorded_at: string;
    capture_channel: string;
    status: 'waiting' | 'resolved_paid';
  } | null;
}

export interface TimekeepingShiftExceptionItem {
  id: string;
  shift_id?: string;
  exception_type:
    | 'meal_waiver'
    | 'split_shift_emergency'
    | 'long_break_review'
    | 'stale_shift_review'
    | 'late_delivery_review'
    /** The worker said they worked during an unpaid lunch (W-B1); the manager can mark it paid. */
    | 'meal_interruption_report';
  authority_kind: 'worker_report' | 'employer_attestation';
  // 'system': the 12-hour automatic close's long-break review (actor_label "System").
  capture_channel: 'phone' | 'manual_recovery' | 'employer_review' | 'kiosk' | 'system';
  work_date: string;
  related_shift_id: string | null;
  worker_consented: boolean;
  employer_consented: boolean;
  extraordinary_emergency: boolean;
  reason: string;
  evidence_summary: string;
  recorded_at: string;
  // Null for kiosk rows, which read as their tablet through actor_label.
  actor_user_id: number | null;
  actor_name: string | null;
  actor_label?: string | null;
}

export interface TimekeepingShiftRecoveryEvent {
  id: string;
  recovery_kind: string;
  recovery_source: string;
  reason: string;
  occurred_at: string;
  work_date: string;
  actor_user_id: number;
}

export interface TimekeepingShiftCorrectionItem {
  id: string;
  shift_id: string;
  revision_number: number;
  supersedes_correction_id: string | null;
  review_group_id: number | null;
  actor_user_id: number;
  actor_name: string | null;
  corrected_clocked_in_at: string;
  corrected_clocked_out_at: string;
  corrected_clock_in_work_date: string;
  corrected_clock_out_work_date: string;
  corrected_workweek_started_on: string;
  timezone: string;
  corrected_paid_break_seconds: number;
  corrected_unpaid_break_seconds: number;
  corrected_worked_seconds: number;
  unpaid_meal_intervals?: TimekeepingUnpaidMealInterval[];
  /** Every lunch marked paid because the worker worked through it, up to this correction. */
  worked_meal_break_ids?: string[];
  /** Flagged long breaks the reviewer chose to keep paid, each with when that answer was given. Null on a correction saved before "Keep this break paid" answers were recorded. */
  kept_paid_breaks?: { break_id: string; answered_at: string | null }[] | null;
  reason: string;
  recorded_at: string;
  metadata: Record<string, unknown>;
}

/** How the manager knows the worker was fully relieved during the real meal (spec 8.13). */
export type MealReliefBasis = 'confirmed_with_worker' | 'worker_answer_at_kiosk';

/** A real unpaid meal placed inside a long break. Times are ISO 8601 UTC. */
export interface TimekeepingUnpaidMealInterval {
  started_at: string;
  ended_at: string;
  duration_seconds: number;
  source_break_id: number;
  relief_basis: MealReliefBasis;
}

export interface TimekeepingUnpaidMealIntervalInput {
  started_at: string;
  ended_at: string;
  source_break_id: number;
  relief_basis: MealReliefBasis;
}

/** A long break flagged for review that a correction can fix with its real meal time. */
export interface TimekeepingLongBreakCorrectionSource {
  source_break_id: string;
  exception_ids: string[];
  break_type: string;
  started_at: string;
  ended_at: string;
  duration_seconds: number;
  worker_said_relieved: boolean;
}

export type DecisionSource = 'manual' | 'bulk_batch' | 'batch_undo' | 'auto_approval';

export interface TimekeepingShiftReviewDecisionItem {
  id: string;
  shift_id: string;
  decision_number: number;
  supersedes_decision_id: string | null;
  shift_correction_id: string | null;
  target_source_revision: number;
  review_group_id: number | null;
  review_batch_id?: string | null;
  decision_source?: DecisionSource;
  actor_user_id: number | null;
  actor_name: string | null;
  review_status: ShiftReviewStatus;
  overtime_authorization_status: OvertimeAuthorizationStatus;
  compensable_worked_seconds: number;
  reason: string | null;
  decided_at: string;
  metadata: Record<string, unknown>;
}

export interface TimekeepingReapprovalReason {
  summary: string;
  changes: string[];
  caused_by: string[];
}

export interface TimekeepingSourceRevision {
  shift_id: string;
  clock_subject_id: string;
  correction_revision: number;
  latest_correction_id: string | null;
  decision_number: number;
  latest_decision_id: string | null;
  target_source_revision: number | null;
  decision_covers_latest_correction: boolean;
  decision_covers_current_material?: boolean;
  material_evidence_fingerprint?: string;
  effective_work_date: string;
  effective_workweek_started_on: string;
  timezone: string;
  revision_token: string;
}

/** The system's record of a shift it closed after 12 hours open (p2.09). */
export interface TimekeepingShiftAutoClosure {
  id: string;
  author: 'system';
  prior_status: 'working' | 'on_break';
  threshold_hours: number;
  original_clocked_in_at: string;
  closed_at: string;
  detected_at: string;
  required_details_missing: boolean;
  missing_details: string[];
  period_locked: boolean;
  reason: string;
  /** The reviewed outcome beside the system's close, which never changes (p3.02). */
  review_outcome?: {
    corrected: boolean;
    corrected_clocked_in_at: string | null;
    corrected_clocked_out_at: string | null;
    corrected_worked_seconds: number | null;
    corrected_by: string | null;
    corrected_at: string | null;
    review_status: string;
  };
}

/** One hours alert threshold against the worker's time (p3.02). */
export interface TimekeepingHoursAlertThreshold {
  threshold_minutes: number;
  worked_seconds: number;
  exceeded: boolean;
  /** `review_group_scoped`: the hours count only the review groups you are assigned to; whether it passed counts all of the worker's time. */
  scope?: 'complete' | 'review_group_scoped';
}

/** The worker's day and workweek against the company's hours alerts; hours only, never pay. */
export interface TimekeepingHoursAlert {
  work_date: string;
  workweek_started_on: string;
  workweek_ends_on: string;
  daily: TimekeepingHoursAlertThreshold | null;
  weekly: TimekeepingHoursAlertThreshold | null;
  triggered: boolean;
}

/** The shift's work category history: the clock-in choice, then each mid-shift switch (p3.02). */
export interface TimekeepingShiftWorkCategory {
  current_work_category: { id: string; name: string } | null;
  switches: {
    id: string;
    sequence_number: number;
    from_work_category_name: string;
    to_work_category_name: string;
    switched_at: string;
    capture_channel: 'phone' | 'manual_recovery';
    actor_name: string | null;
    reason: string | null;
  }[];
  segments: {
    work_category_id: string | null;
    work_category_name: string;
    started_at: string;
    ended_at: string | null;
    worked_seconds: number;
  }[];
  by_category: { work_category_id: string | null; work_category_name: string; worked_seconds: number }[];
}

export interface TimekeepingLockedPeriodRef {
  id: string;
  starts_on: string;
  ends_on: string;
}

/** One entry in a shift's full history, oldest first (p2.09). */
export interface TimekeepingShiftHistoryEvent {
  kind: 'clock_in' | 'clock_out' | 'recovery' | 'auto_close' | 'correction' | 'decision' | 'work_category_switch';
  occurred_at: string | null;
  actor: string;
  channel: string;
  reason: string | null;
  summary: string;
  locked_period_override?: boolean;
}

export type ReviewQueueFlag =
  | 'all'
  | 'auto_closed'
  | 'stuck'
  | 'unscheduled'
  | 'staff_assisted'
  | 'exceptions'
  | 'overtime'
  | 'hours_alert'
  | 'missing_category';
export type ReviewQueueSort = 'newest' | 'oldest';

export interface TimekeepingShiftReviewItem {
  id: string;
  clock_subject_id: string;
  employee: {
    id: number;
    full_name: string;
    status: string;
  } | null;
  review_group: TimekeepingReviewGroupSummary | null;
  status: 'working' | 'on_break' | 'completed';
  entry_source: 'phone' | 'kiosk' | 'manual_recovery';
  self_review_blocked: boolean;
  current_review_status: ShiftReviewStatus;
  auto_approved?: boolean;
  has_exceptions: boolean;
  /** The server's answer for the card's color and the "Needs attention" list. */
  needs_attention?: boolean;
  /** Attendance evidence from clock-in (p2.08); absent for older shifts. */
  attendance?: AttendanceSummary | null;
  location_flagged?: boolean;
  location_block_attempts?: TimekeepingLocationBlockAttempt[];
  original: {
    clocked_in_at: string;
    clocked_out_at: string | null;
    clock_in_work_date: string;
    clock_out_work_date: string | null;
    workweek_started_on: string;
    timezone: string;
    worked_seconds: number;
    paid_break_seconds: number;
    unpaid_break_seconds: number;
  };
  effective: {
    corrected: boolean;
    clocked_in_at: string;
    clocked_out_at: string | null;
    clock_in_work_date: string;
    clock_out_work_date: string | null;
    workweek_started_on: string;
    timezone: string;
    worked_seconds: number;
    paid_break_seconds: number;
    unpaid_break_seconds: number;
    unpaid_meal_intervals?: TimekeepingUnpaidMealInterval[];
    /** Unpaid lunches a manager marked paid because the worker worked during them (W-B1). */
    worked_meal_break_ids?: string[];
  };
  compensable_time: {
    known_compensable_worked_seconds: number;
    original_worked_seconds: number;
    corrected_worked_seconds: number | null;
    weekly_worked_seconds: number;
    weekly_overtime_threshold_seconds: number | null;
    weekly_overtime_seconds: number;
    workweek_breakdown?: Record<string, {
      worked_seconds: number;
      overtime_seconds: number | null;
      weekly_overtime_seconds?: number | null;
    }>;
    weekly_totals_scope?: 'complete' | 'review_group_scoped';
    includes_out_of_scope_shifts?: boolean;
    daily_over_8h: boolean;
    overtime_flagged: boolean;
    overtime_authorization_status: OvertimeAuthorizationStatus;
    compensable_regardless_of_ot_authorization: boolean;
    notice: string;
  };
  pay_policy: {
    workweek: {
      starts_on_weekday: number;
      timezone: string;
      confirmation_status: string;
      workweek_started_on: string;
    };
    work_profile: {
      pay_basis?: string | null;
      overtime_status?: string;
      overtime_review_applies?: boolean;
      confirmation_status: string | null;
      standard_weekly_hours?: number | null;
    };
  };
  policy_summary: Record<string, unknown>;
  work_choice: Record<string, unknown> | null;
  punches: TimekeepingShiftPunch[];
  breaks: TimekeepingShiftBreak[];
  /** The unpaid lunches a reviewer can mark paid in one tap, each with any worker report (W-B1). */
  lunch_paid_sources?: TimekeepingLunchPaidSource[];
  /** Unpaid lunches under 20 minutes, a note for the reviewer only (never blocks approval). */
  short_lunches?: TimekeepingShortLunch[];
  exceptions: TimekeepingShiftExceptionItem[];
  recovery_events: TimekeepingShiftRecoveryEvent[];
  corrections: TimekeepingShiftCorrectionItem[];
  long_break_corrections?: TimekeepingLongBreakCorrectionSource[];
  decisions: TimekeepingShiftReviewDecisionItem[];
  current_decision: TimekeepingShiftReviewDecisionItem | null;
  /**
   * Set when an earlier approval no longer covers this shift: what changed,
   * and which other shift caused it. Plain English, ready to show.
   */
  reapproval_reason?: TimekeepingReapprovalReason | null;
  source_revision: TimekeepingSourceRevision;
  auto_closure?: TimekeepingShiftAutoClosure | null;
  /** Still open past the 12-hour mark. */
  stuck?: boolean;
  period_lock?: TimekeepingLockedPeriodRef | null;
  /** Present on the shift detail only. */
  history?: TimekeepingShiftHistoryEvent[] | null;
  /** Null when the company has no hours alert set. */
  hours_alert?: TimekeepingHoursAlert | null;
  work_category?: TimekeepingShiftWorkCategory | null;
}

export interface TimekeepingReviewWorkspace {
  company_id: number;
  timezone: string;
  workweek_starts_on_weekday: number;
  assigned_review_groups: TimekeepingReviewGroupSummary[];
  summary: {
    total_shifts: number;
    /** Completed shifts waiting for review. Shifts still in progress are in open_count. */
    pending_count: number;
    /** Shifts still clocked in or on a break. */
    open_count?: number;
    approved_count: number;
    /** Approved shifts whose overtime still waits for a yes or no. They are in "To do" as well as Approved. */
    overtime_waiting_count?: number;
    denied_count: number;
    needs_correction_count: number;
    exceptions_count: number;
    needs_attention_count?: number;
    overtime_flagged_count: number;
    auto_closed_count?: number;
    stuck_count?: number;
    period_locked_count?: number;
    hours_alert_count?: number;
  };
  filters?: { flag: ReviewQueueFlag; sort: ReviewQueueSort };
  /** The reviewer may change locked time with an acknowledged override (organization admins). */
  can_correct_locked_time?: boolean;
  /** Reversible approval batches exist only in eligible demo companies (p3.09); absent means off. */
  review_batches_available?: boolean;
  /** False skips GET .../timekeeping_cutoff; true enables it and surfaces real 404s; omitted falls back for older APIs during web-first deploys. */
  cutoff_controls_enabled?: boolean;
  stuck_after_hours?: number;
  shifts: TimekeepingShiftReviewItem[];
  pagination?: { next_cursor: string | null };
}

export interface BulkDecisionResult {
  shift_id: string;
  outcome: 'saved' | 'replayed' | 'refused';
  decision_id?: string | null;
  decision_number?: number | null;
  review_status?: ShiftDecisionStatus | null;
  revision_token?: string | null;
  code?: string;
  message?: string;
  details?: Record<string, unknown>;
}

export interface TimekeepingReviewBatchItem {
  id: string;
  action_key: string;
  review_status: 'approved' | 'needs_correction';
  status: 'active' | 'undone';
  reversible: boolean;
  reason: string;
  actor_user_id: number;
  actor_name: string;
  actor_role: string;
  requested_count: number;
  saved_count: number;
  refused_count: number;
  review_group_ids: number[];
  created_at: string;
  finalized_at: string | null;
  /** When Undo closes: 15 minutes after the batch was saved (AP-5). */
  undo_expires_at?: string | null;
  undone_at: string | null;
  undone_by_user_id: number | null;
  undone_by_name: string | null;
  undo_reason: string | null;
  reverted_count: number;
  preserved_count: number;
}

export interface UndoBatchResult {
  shift_id: string;
  outcome: 'reverted' | 'preserved';
  worker_name?: string | null;
  work_date?: string | null;
  decision_id?: string | null;
  decision_number?: number | null;
  review_status?: ShiftReviewStatus | null;
  code?: string;
  message?: string;
  newer_decision?: {
    id: string;
    decision_number: number;
    review_status: ShiftReviewStatus;
    decision_source: DecisionSource;
    actor_name: string;
    decided_at: string;
  };
  newer_correction?: {
    id: string;
    revision_number: number;
    actor_name: string;
    recorded_at: string;
  };
}

export interface UndoBatchResponse {
  action: 'undo_batch';
  batch: TimekeepingReviewBatchItem;
  already_undone: boolean;
  summary: {
    total: number;
    reverted: number;
    preserved: number;
    previously_reverted?: number;
    previously_preserved?: number;
  };
  results: UndoBatchResult[];
}

export interface BulkDecisionResponse {
  action: 'bulk_decide';
  action_key: string;
  review_status: 'approved' | 'needs_correction';
  batch?: TimekeepingReviewBatchItem;
  summary: { requested: number; saved: number; replayed: number; refused: number };
  results: BulkDecisionResult[];
}

/** The most shifts one bulk review can save (AP-5). */
export const BULK_REVIEW_LIMIT = 100;

/** A refused row of an all-or-nothing bulk review (409 bulk_review_refused): nothing was saved. */
export interface BulkReviewRefusedRow {
  shift_id: string;
  code: string;
  message: string;
}

/** The refused rows in a bulk_review_refused error body, or null for any other error. */
export function bulkReviewRefusedRows(err: unknown): BulkReviewRefusedRow[] | null {
  if (reviewErrorCode(err) !== 'bulk_review_refused') return null;
  const rows = ((err as ApiError).data as Record<string, unknown>).refused;
  if (!Array.isArray(rows)) return [];
  return rows.filter((row): row is BulkReviewRefusedRow =>
    !!row && typeof row === 'object' && typeof (row as BulkReviewRefusedRow).shift_id === 'string');
}

export interface BulkDecisionItem {
  shift_id: string;
  expected_correction_revision: number;
  expected_decision_number: number;
  expected_revision_token: string;
}

/** The refusal code in an API error body, such as period_locked. */
export function reviewErrorCode(err: unknown): string | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const code = (err.data as Record<string, unknown>).code;
  return typeof code === 'string' ? code : null;
}

const STALE_REVIEW_CONFLICT_CODES = new Set(['stale_review_revision', 'stale_shift', 'conflict']);

/**
 * True only when an HTTP 409 means the shift changed since it loaded (stale revision).
 * Non-stale 409 validation or business refusals (such as overlapping_shift, period_locked,
 * shift_not_completed, self_review_forbidden, action_key_conflict, or fence blocks) return
 * false so they render as a plain error without discarding the reviewer's draft.
 */
export function isStaleReviewConflict(err: unknown): err is ApiError {
  if (!(err instanceof ApiError) || err.status !== 409) return false;
  const code = reviewErrorCode(err);
  return code === null || STALE_REVIEW_CONFLICT_CODES.has(code);
}

export function formatSecondsAsHours(seconds: number | null | undefined): string {
  if (seconds == null || !Number.isFinite(seconds)) return '0.00 h';
  // Hundredths rounded half up from whole seconds, as the server's hours exports round
  // (`(seconds / 3600).toFixed(2)` drifts on halves like 0.005 h).
  return `${(Math.round(seconds / 36) / 100).toFixed(2)} h`;
}

export function generateReviewActionKey(prefix: string): string {
  const random = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
  return `${prefix}-${random}`.slice(0, 128);
}

/** A worker's request to change a pending shift (AP-6). */
export interface ShiftChangeRequestItem {
  id: string;
  shift_id: string;
  employee_id: string;
  worker_name: string;
  status: 'pending' | 'approved' | 'rejected' | 'cancelled' | 'withdrawn';
  reason: string;
  original: {
    clocked_in_at?: string;
    clocked_out_at?: string;
    unpaid_break_seconds?: number;
    worked_seconds?: number;
  } | null;
  requested_clocked_in_at: string | null;
  requested_clocked_out_at: string | null;
  requested_unpaid_break_seconds: number | null;
  requested_at: string;
  decided_at: string | null;
  decided_by_name: string | null;
  decision_reason: string | null;
  /** The shift's revision when the list loaded (pending requests only); approving sends it back. */
  source_revision?: Pick<TimekeepingSourceRevision, 'correction_revision' | 'decision_number' | 'revision_token'> | null;
}

export interface ShiftChangeRequestList {
  status: string;
  /** False for client viewers and anyone who cannot correct time here. */
  can_decide: boolean;
  requests: ShiftChangeRequestItem[];
}

/** Staff review lives under /admin; a company-scoped time supervisor's under /supervisor (#874). */
export type TimekeepingReviewsBase = '/admin' | '/supervisor' | '/client';

export function createTimekeepingReviewsApi(base: TimekeepingReviewsBase) {
  return {
    getWorkspace: (filters?: {
      review_group_id?: number | string;
      employee_id?: number | string;
      status?: string;
      exceptions_only?: boolean;
      needs_attention?: boolean;
      flag?: ReviewQueueFlag;
      sort?: ReviewQueueSort;
      work_date_from?: string;
      work_date_to?: string;
      cursor?: string;
    }) => {
      const query = new URLSearchParams();
      if (filters?.review_group_id) query.set('review_group_id', String(filters.review_group_id));
      if (filters?.employee_id) query.set('employee_id', String(filters.employee_id));
      if (filters?.status && filters.status !== 'all') query.set('status', filters.status);
      if (filters?.exceptions_only) query.set('exceptions_only', 'true');
      if (filters?.needs_attention) query.set('needs_attention', 'true');
      if (filters?.flag && filters.flag !== 'all') query.set('flag', filters.flag);
      if (filters?.sort && filters.sort !== 'newest') query.set('sort', filters.sort);
      if (filters?.work_date_from) query.set('work_date_from', filters.work_date_from);
      if (filters?.work_date_to) query.set('work_date_to', filters.work_date_to);
      if (filters?.cursor) query.set('cursor', filters.cursor);
      const suffix = query.toString() ? `?${query.toString()}` : '';
      return api.get<TimekeepingReviewWorkspace>(`${base}/timekeeping_reviews${suffix}`);
    },

    getShiftDetail: (shiftId: string | number) =>
      api.get<{ shift: TimekeepingShiftReviewItem; can_correct_locked_time?: boolean }>(`${base}/timekeeping_reviews/shifts/${shiftId}`),

    /** One reason for every selected shift; each row reports its own outcome. */
    bulkDecide: (payload: {
      action_key: string;
      review_status: 'approved' | 'needs_correction';
      reason: string;
      items: BulkDecisionItem[];
    }) => api.post<BulkDecisionResponse>(`${base}/timekeeping_reviews/bulk_decisions`, payload),

    listBatches: (): Promise<{ batches: TimekeepingReviewBatchItem[] }> =>
      api.get<{ batches: TimekeepingReviewBatchItem[] }>(`${base}/timekeeping_reviews/batches`),

    undoBatch: (
      batchId: string | number,
      payload: { action_key: string; reason: string },
    ): Promise<UndoBatchResponse> => api.post<UndoBatchResponse>(`${base}/timekeeping_reviews/batches/${batchId}/undo`, payload),

    createDecision: (
      shiftId: string | number,
      payload: {
        action_key: string;
        review_status: ShiftDecisionStatus;
        overtime_authorization_status?: OvertimeAuthorizationStatus;
        reason?: string | null;
        expected_correction_revision: number;
        expected_decision_number: number;
        expected_revision_token: string;
        /** Confirms correcting time that a saved hours export covers. */
        export_acknowledged?: boolean;
        locked_period_override?: boolean;
      },
    ) =>
      api.post<{
        action: 'decide_shift';
        decision: TimekeepingShiftReviewDecisionItem;
        shift: TimekeepingShiftReviewItem;
        /** Where review batches exist, a single approval is saved as a 1-shift batch that can be undone for 15 minutes. */
        review_batch?: TimekeepingReviewBatchItem;
      }>(`${base}/timekeeping_reviews/shifts/${shiftId}/decisions`, payload),

    createCorrection: (
      shiftId: string | number,
      payload: {
        action_key: string;
        corrected_clocked_in_at: string;
        corrected_clocked_out_at: string;
        corrected_paid_break_seconds?: number;
        corrected_unpaid_break_seconds?: number;
        unpaid_meal_intervals?: TimekeepingUnpaidMealIntervalInput[];
        /** Flagged long breaks to keep paid ("Keep this break paid"). Leave out to keep the saved answers. */
        kept_paid_break_ids?: number[];
        reason: string;
        expected_correction_revision: number;
        expected_decision_number: number;
        expected_revision_token: string;
        /** Confirms correcting time that a saved hours export covers. */
        export_acknowledged?: boolean;
        locked_period_override?: boolean;
      },
    ) =>
      api.post<{
        action: 'correct_shift';
        correction: TimekeepingShiftCorrectionItem;
        shift: TimekeepingShiftReviewItem;
      }>(`${base}/timekeeping_reviews/shifts/${shiftId}/corrections`, payload),

    attestException: (
      shiftId: string | number,
      payload: {
        action_key: string;
        exception_type: 'meal_waiver' | 'split_shift_emergency';
        reason: string;
        evidence_summary: string;
        expected_revision_token: string;
        work_date?: string;
        related_shift_id?: string | number;
      },
    ) =>
      api.post<Record<string, unknown>>(
        `${base}/timekeeping_reviews/shifts/${shiftId}/exceptions/attest`,
        payload,
      ),

    /** Workers' change requests on pending shifts (AP-6). */
    listChangeRequests: (status: 'pending' | 'approved' | 'rejected' | 'cancelled' = 'pending') =>
      api.get<ShiftChangeRequestList>(`${base}/timekeeping_shift_change_requests?status=${status}`),

    /** Applies the requested times as an audited correction. */
    approveChangeRequest: (
      requestId: string,
      payload: {
        action_key: string;
        note?: string;
        expected_correction_revision: number;
        expected_decision_number: number;
        expected_revision_token: string;
        export_acknowledged?: boolean;
      },
    ) => api.post<{ change_request: ShiftChangeRequestItem; shift: TimekeepingShiftReviewItem }>(
      `${base}/timekeeping_shift_change_requests/${requestId}/approve`, payload,
    ),

    /** Leaves the shift as recorded. */
    rejectChangeRequest: (requestId: string, payload: { action_key: string; reason: string }) =>
      api.post<{ change_request: ShiftChangeRequestItem }>(`${base}/timekeeping_shift_change_requests/${requestId}/reject`, payload),
  };
}

export interface MarkLunchPaidPayload {
  action_key: string;
  break_id: string;
  reason?: string;
  expected_correction_revision: number;
  expected_decision_number: number;
  expected_revision_token: string;
  export_acknowledged?: boolean;
  locked_period_override?: boolean;
}

export interface MarkLunchPaidResponse {
  action: 'correct_shift';
  correction: TimekeepingShiftCorrectionItem;
  shift: TimekeepingShiftReviewItem;
}

/** Where each review audience posts (staff use the admin routes). */
export function timekeepingReviewsBaseFor(audience: 'staff' | 'supervisor' | 'client'): TimekeepingReviewsBase {
  return audience === 'client' ? '/client' : audience === 'supervisor' ? '/supervisor' : '/admin';
}

/**
 * "Mark lunch paid (worked)" (W-B1): one unpaid lunch becomes paid through the normal
 * correction path, cross-midnight shifts included. It takes the same freshness checks as a
 * correction, and the same action_key replays the first answer.
 */
export function markShiftLunchPaid(
  base: TimekeepingReviewsBase,
  shiftId: string | number,
  payload: MarkLunchPaidPayload,
): Promise<MarkLunchPaidResponse> {
  return api.post<MarkLunchPaidResponse>(`${base}/timekeeping_reviews/shifts/${shiftId}/lunch_paid`, payload);
}

export const timekeepingReviewsApi = createTimekeepingReviewsApi('/admin');
export const clientTimekeepingReviewsApi = createTimekeepingReviewsApi('/client');
export type TimekeepingReviewsApi = ReturnType<typeof createTimekeepingReviewsApi>;
