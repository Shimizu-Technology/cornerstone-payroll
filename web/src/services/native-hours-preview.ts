import api from '@/services/api';

export interface NativeHoursBreakItem {
  id: number;
  break_type: string;
  paid: boolean;
  qualifying_unpaid_meal: boolean;
  duration_seconds: number;
}

export interface NativeHoursContributingShift {
  shift_id: number;
  correction_id: number | null;
  correction_revision: number;
  decision_id: number | null;
  decision_number: number;
  review_status: string;
  overtime_authorization_status: string;
  decision_current: boolean;
  reviewer_user_id: number | null;
  reviewer_name: string | null;
  decided_at: string | null;
  material_evidence_fingerprint: string;
  revision_token: string;
  day_worked_seconds: number;
  effective_clocked_in_at: string | null;
  effective_clocked_out_at: string | null;
  crosses_midnight: boolean;
  breaks: NativeHoursBreakItem[];
}

export interface NativeHoursBreakSummary {
  paid_rest_seconds: number;
  paid_meal_seconds: number;
  on_duty_meal_seconds: number;
  unpaid_meal_seconds: number;
  qualifying_unpaid_meal_seconds: number;
  qualifying_unpaid_meal_count: number;
  paid_break_seconds: number | null;
  unpaid_break_seconds: number | null;
}

export interface NativeHoursMealWaiverTrace {
  status: string;
  meal_required: boolean;
  meal_waiver_eligible: boolean;
  worker_reported: boolean;
  employer_attested: boolean;
  pending_employer_attestation: boolean;
  effective: boolean;
}

export interface NativeHoursSplitShiftTrace {
  detected: boolean;
  overnight: boolean;
  span_seconds: number | null;
  exceeds_14_hours: boolean;
  emergency_recorded: boolean;
  emergency_approved: boolean;
  emergency_pending_approval: boolean;
  related_shift_ids: number[];
}

export interface NativeHoursOvertimeDisposition {
  statuses: string[];
  any_pending: boolean;
  any_denied_unauthorized: boolean;
  all_approved_or_not_applicable: boolean;
}

export interface NativeHoursDayTrace {
  work_date: string;
  workweek_started_on: string;
  status:
    | 'approved_projected'
    | 'approved_unprojected'
    | 'held_unapproved'
    | 'held_stale_review'
    | 'held_incomplete_scope';
  needs_projection?: boolean;
  allocation_complete?: boolean;
  hold_reasons?: string[];
  daily_time_record_id: number | null;
  revision: number | null;
  supersedes_id: number | null;
  ledger_key: string;
  source: string;
  projection_fingerprint: string | null;
  replayed: boolean;
  worked_seconds: number;
  regular_seconds: number | null;
  overtime_seconds: number | null;
  daily_overtime_seconds?: number | null;
  weekly_overtime_seconds?: number | null;
  worked_hours: number;
  regular_hours: number | null;
  overtime_hours: number | null;
  daily_overtime_hours?: number | null;
  weekly_overtime_hours?: number | null;
  break_summary: NativeHoursBreakSummary | null;
  meal_waiver: NativeHoursMealWaiverTrace | null;
  split_shift: NativeHoursSplitShiftTrace | null;
  overtime_disposition: NativeHoursOvertimeDisposition | null;
  contributing_shifts: NativeHoursContributingShift[];
}

export interface NativeHoursWorkweekSummary {
  workweek_started_on: string;
  workweek_ended_on: string;
  starts_on_weekday: number;
  confirmation_status?: string;
  weekly_overtime_threshold_hours?: number;
  daily_overtime_threshold_hours?: number | null;
  allocation_complete: boolean;
  incomplete_reason: string | null;
  worked_seconds: number;
  regular_seconds: number | null;
  overtime_seconds: number | null;
  daily_overtime_seconds?: number | null;
  weekly_overtime_seconds?: number | null;
  worked_hours: number;
  regular_hours: number | null;
  overtime_hours: number | null;
  daily_overtime_hours?: number | null;
  weekly_overtime_hours?: number | null;
  exact_overtime?: boolean | null;
  overtime_counted_once?: boolean | null;
  crosses_period_boundary: boolean;
  // Only in the one week the company's clock changed hands: what the old clock
  // adds to this week's overtime, or why it can't be read yet.
  old_clock?: {
    from: string;
    to: string;
    hours: string | null;
    message: string;
  };
}

export interface NativeHoursRateSegment {
  workweek_started_on: string;
  rate: number;
  label: string;
  employee_wage_rate_id: number | null;
  workweek_worked_seconds: number;
  workweek_worked_hours: number;
  workweek_straight_time_pay: number;
  period_worked_seconds: number;
  period_worked_hours: number;
  period_straight_time_pay: number;
  dates: string[];
  // Hours the old clock's payroll already paid; they only set the week's rate.
  old_clock?: boolean;
}

export interface NativeHoursWorkweekRateCalculation {
  workweek_started_on: string;
  workweek_ended_on: string;
  calculation_method?: 'single_rate' | 'weighted_average_29_cfr_778_115';
  workweek_worked_seconds: number;
  workweek_worked_hours: number;
  workweek_overtime_seconds: number;
  workweek_overtime_hours: number;
  workweek_straight_time_pay: number;
  effective_regular_rate: number | null;
  period_worked_seconds: number;
  period_worked_hours: number;
  period_overtime_seconds: number;
  period_overtime_hours: number;
  period_straight_time_pay: number;
  period_overtime_premium_pay: number;
  period_regular_pay?: number;
  period_overtime_pay?: number;
  period_gross_pay?: number;
  prior_period_overtime_hours?: number;
  prior_period_partial_regular_rate?: number;
  prior_period_ot_true_up?: number;
  prior_period_ot_true_up_applied_to_gross?: boolean;
}

export interface NativeHoursPreviewDifference {
  code: string;
  category:
    | 'paid_break'
    | 'meal_waiver'
    | 'split_shift'
    | 'overtime_authorization'
    | 'overtime_threshold'
    | 'wage_rate';
  severity: 'info' | 'warning' | 'exception';
  work_date: string | null;
  workweek_started_on: string | null;
  compensable_preserved: boolean;
  payable_impact: string;
  summary: string;
  details: Record<string, unknown>;
}

export interface NativeHoursEmployeePreview {
  employee_id: number;
  employee_name: string;
  employment_type: string;
  compensable_hours: {
    allocation_complete: boolean;
    regular_seconds: number | null;
    overtime_seconds: number | null;
    daily_overtime_seconds?: number | null;
    weekly_overtime_seconds?: number | null;
    total_seconds: number;
    regular_hours: number | null;
    overtime_hours: number | null;
    daily_overtime_hours?: number | null;
    weekly_overtime_hours?: number | null;
    total_hours: number;
  };
  pay_preview: {
    supported: boolean;
    rate_profile_status: string;
    calculation_method?: 'single_rate' | 'weighted_average_29_cfr_778_115' | null;
    suppression_reason: string | null;
    pay_rate: number | null;
    effective_regular_rate?: number | null;
    estimated_straight_time_pay?: number | null;
    estimated_overtime_premium_pay?: number | null;
    estimated_regular_pay: number | null;
    estimated_overtime_pay: number | null;
    estimated_gross_pay: number | null;
    rate_segments?: NativeHoursRateSegment[];
    workweek_rate_calculations?: NativeHoursWorkweekRateCalculation[];
  };
  review_disposition: {
    all_days_approved: boolean;
    workweek_allocation_complete: boolean;
    approved_day_count: number;
    projected_day_count?: number;
    pending_projection_day_count?: number;
    held_day_count: number;
    overtime_authorization_statuses: string[];
    has_pending_overtime_authorization: boolean;
    has_denied_overtime_authorization: boolean;
  };
  workweeks: NativeHoursWorkweekSummary[];
  differences?: NativeHoursPreviewDifference[];
  days: NativeHoursDayTrace[];
}

export interface NativeHoursPreviewManifest {
  manifest_version: number;
  manifest_digest: string;
  projected_day_count: number;
  pending_projection_day_count: number;
  held_day_count: number;
  difference_count?: number;
  daily_time_record_revisions: Array<{
    employee_id: number;
    work_date: string;
    daily_time_record_id: number;
    revision: number;
    supersedes_id: number | null;
    projection_fingerprint: string;
  }>;
  boundary_workweek_revisions: Array<{
    employee_id: number;
    work_date: string;
    daily_time_record_id: number | null;
    revision: number | null;
    projection_fingerprint: string;
  }>;
  pending_projection_days: Array<{
    employee_id: number;
    work_date: string;
    projection_fingerprint: string;
  }>;
  held_days: Array<{
    employee_id: number;
    work_date: string;
    status: string;
    hold_reasons: string[];
  }>;
  generated_at: string;
}

export interface NativeHoursWorksheetPreviewResponse {
  adapter_key: 'native_clock_preview';
  preview_only: true;
  payable: false;
  authority_level: 'preview_only';
  demo_only: boolean;
  persisted: boolean;
  company_id: number;
  pay_period_id: number;
  pay_period_start_date: string;
  pay_period_end_date: string;
  timezone: string;
  // The company's default paid-meal view (p1.08 B5). Labels only: break_summary
  // always keeps on_duty_meal_seconds and paid_meal_seconds apart.
  meal_pay_reporting_mode?: 'separate' | 'combined';
  manifest: NativeHoursPreviewManifest;
  // Present when this payroll needs the old clock's hours for overtime.
  old_clock_hours?: {
    status: 'final' | 'not_final';
    reason: string | null;
    message: string | null;
    from: string;
    to: string;
  };
  employees: NativeHoursEmployeePreview[];
}

export const nativeHoursPreviewApi = {
  async getPreview(payPeriodId: number, employeeId?: number): Promise<NativeHoursWorksheetPreviewResponse> {
    const query = employeeId ? `?employee_id=${encodeURIComponent(String(employeeId))}` : '';
    return api.get<NativeHoursWorksheetPreviewResponse>(
      `/admin/pay_periods/${payPeriodId}/native_hours_preview${query}`
    );
  },

  async generatePreview(payPeriodId: number, employeeId?: number): Promise<NativeHoursWorksheetPreviewResponse> {
    const query = employeeId ? `?employee_id=${encodeURIComponent(String(employeeId))}` : '';
    return api.post<NativeHoursWorksheetPreviewResponse>(
      `/admin/pay_periods/${payPeriodId}/native_hours_preview${query}`,
      {}
    );
  },
};
