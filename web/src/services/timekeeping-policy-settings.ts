import api from './api';

const PATH = '/admin/timekeeping_policy_settings';

// A company's timekeeping policy (p1.08 B5). The server owns every default
// and range; the card draws what it returns.
export type LongBreakPayPolicy = 'paid_until_reviewed' | 'unpaid_until_reviewed';
export type MealPayReportingMode = 'separate' | 'combined';

export type PolicyNumberField =
  | 'long_meal_threshold_minutes'
  | 'long_rest_threshold_minutes'
  | 'stale_shift_hours'
  | 'stale_shift_post_schedule_hours'
  | 'unscheduled_long_shift_hours'
  | 'late_delivery_review_seconds';

export interface TimekeepingPolicyValues {
  long_break_pay_policy: LongBreakPayPolicy;
  long_meal_threshold_minutes: number;
  long_rest_threshold_minutes: number;
  stale_shift_hours: number;
  stale_shift_post_schedule_hours: number;
  unscheduled_long_shift_hours: number;
  late_delivery_review_seconds: number;
  meal_pay_reporting_mode: MealPayReportingMode;
}

export interface PolicyBound {
  min: number;
  max: number;
  unit: 'minutes' | 'hours' | 'seconds';
}

export interface LongBreakPayPolicyOption {
  value: LongBreakPayPolicy;
  available: boolean;
  unavailable_reason: string | null;
}

export interface PolicyUserRef {
  id: number;
  name: string;
}

export interface KioskWordingApproval {
  approved: boolean;
  approved_at: string | null;
  approved_by: PolicyUserRef | null;
  note: string | null;
  revision: string;
  // False for demo companies: they can turn the clock on without it.
  required_for_switch_on: boolean;
}

export interface TimekeepingPolicySettingsResponse {
  settings: TimekeepingPolicyValues;
  defaults: TimekeepingPolicyValues;
  bounds: Record<PolicyNumberField, PolicyBound>;
  long_break_pay_policy_options: LongBreakPayPolicyOption[];
  meal_pay_reporting_modes: MealPayReportingMode[];
  version: number;
  persisted: boolean;
  updated_at: string | null;
  updated_by: PolicyUserRef | null;
  kiosk_wording: KioskWordingApproval;
}

// companyId pins the request to that company when the card sits on a page
// for a company other than the active one.
export const timekeepingPolicySettingsApi = {
  get: (companyId?: number, signal?: AbortSignal) =>
    api.get<TimekeepingPolicySettingsResponse>(PATH, undefined, { companyId, signal }),

  update: (settings: Partial<TimekeepingPolicyValues>, expectedVersion: number, companyId?: number) =>
    api.put<TimekeepingPolicySettingsResponse>(PATH, { settings, expected_version: expectedVersion }, { companyId }),

  // approved: false withdraws a recorded approval.
  recordWordingApproval: (payload: { approved: boolean; note?: string; expectedVersion: number }, companyId?: number) =>
    api.post<TimekeepingPolicySettingsResponse>(`${PATH}/wording_approval`, {
      approved: payload.approved,
      note: payload.note,
      expected_version: payload.expectedVersion,
    }, { companyId }),
};
