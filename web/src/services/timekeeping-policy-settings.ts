import type { BreakOption, BreakPolicy, BreakSettings, BreakType, BreakTypeDraft } from '@/components/timekeeping/BreakSettingsCard';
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
  rest_break_minutes?: number;
  minimum_unpaid_meal_minutes?: number;
  long_break_pay_policy: LongBreakPayPolicy;
  long_meal_threshold_minutes: number;
  long_rest_threshold_minutes: number;
  stale_shift_hours: number;
  stale_shift_post_schedule_hours: number;
  unscheduled_long_shift_hours: number;
  late_delivery_review_seconds: number;
  meal_pay_reporting_mode: MealPayReportingMode;
  // Ask "I did no work" after lunch (W-B). Off by default.
  meal_relief_question?: boolean;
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
  // For the wording revision below; an approval of an earlier one is false.
  approved: boolean;
  approved_at: string | null;
  approved_by: PolicyUserRef | null;
  // The revision the approval on record was for, so a superseded one shows.
  approved_revision: string | null;
  note: string | null;
  // The wording revision the kiosk shows now.
  revision: string;
  // False for demo companies and practice copies: no approval is needed.
  required_for_switch_on: boolean;
  // Whether the caller may record or withdraw it (organization admins).
  can_manage: boolean;
}

export interface TimekeepingPolicySettingsResponse {
  break_types?: BreakType[];
  // The offered breaks, company types or built-ins (W-B).
  break_options?: BreakOption[];
  custom_break_types?: boolean;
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

  update: (settings: Partial<TimekeepingPolicyValues & BreakSettings>, expectedVersion: number, companyId?: number) =>
    api.put<TimekeepingPolicySettingsResponse>(PATH, { settings, expected_version: expectedVersion }, { companyId }),

  // The company's own break types (W-B): the whole list, versioned with the policy.
  updateBreakTypes: (breakTypes: BreakTypeDraft[], expectedVersion: number, companyId?: number) =>
    api.put<TimekeepingPolicySettingsResponse>(`${PATH}/break_types`, { break_types: breakTypes, expected_version: expectedVersion }, { companyId }),

  // approved: false withdraws a recorded approval.
  recordWordingApproval: (payload: { approved: boolean; note?: string; expectedVersion: number; expectedWordingRevision?: string }, companyId?: number) =>
    api.post<TimekeepingPolicySettingsResponse>(`${PATH}/wording_approval`, {
      approved: payload.approved,
      note: payload.note,
      expected_version: payload.expectedVersion,
      ...(payload.expectedWordingRevision !== undefined ? { expected_wording_revision: payload.expectedWordingRevision } : {}),
    }, { companyId }),
};

const CLIENT_BREAKS = '/client/timekeeping_break_settings';

export const clientBreakSettingsApi = {
  get: (companyId: number) => api.get<BreakPolicy>(CLIENT_BREAKS, undefined, { companyId }),
  update: (companyId: number, settings: Partial<BreakSettings>, expectedVersion: number) =>
    api.patch<BreakPolicy>(CLIENT_BREAKS, { settings, expected_version: expectedVersion }, { companyId }),
  updateBreakTypes: (companyId: number, breakTypes: BreakTypeDraft[], expectedVersion: number) =>
    api.put<BreakPolicy>(`${CLIENT_BREAKS}/break_types`, { break_types: breakTypes, expected_version: expectedVersion }, { companyId }),
};
