import api from '@/services/api';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';
import type { CombinedSwitchStatus, EnforcementMode } from '@/services/platform-entitlements';

interface ModuleChange {
  id: number;
  on: boolean;
  at: string;
  by: string | null;
  reason?: string;
  checks?: { key: string; label: string; result: string; recipients?: Record<string, string>; schedule_id?: number }[];
  catch_up_from?: string | null;
}

export interface CompanyModule {
  key: string;
  label: string;
  on: boolean;
  latest_id: number | null;
  parent_label: string | null;
  parent_on: boolean;
  required_checks: Record<string, string>;
  activation_blocker: string | null;
  /** Demo clients only until it's released, so there's nothing for the office to finish. */
  not_available_yet?: boolean;
  /** Shown in the switch-on form without blocking it (certified payroll's pay schedule alignment, Phone clock's covered dates). */
  activation_warnings?: string[];
  /** Pay runs the Phone clock go-live blocker names, each linked for review. */
  activation_blocker_runs?: { id: number; label: string }[];
  /** Shown for a key whose behaviour arrives in a later update. */
  note?: string | null;
  /** Turning it on needs the admin's fresh second factor (useStepUpRequest). */
  second_factor_required?: boolean;
  remittance_readiness?: {
    schedule_id: number | null;
    schedule_frequency: string | null;
    pay_date_rule: string | null;
    pay_date_offset_days: number | null;
    statutory_cap_warning: boolean;
    recipients: string[];
    generic_order_recipients: string[];
  };
  missed_notifications: number;
  missed_task_sources?: number;
  history: ModuleChange[];
  // Entitlement status (PlatformEntitlements::CompanyView#switch_status), separate from readiness.
  owning_module?: string;
  also_entitled_by?: string[];
  entitled?: boolean;
  enforcement_mode?: EnforcementMode;
  enforcement_scope?: 'company' | 'organization';
  /** The plan isn't enforced for this switch's scope, so not_in_plan never appears. */
  advisory?: boolean;
  combined_status?: CombinedSwitchStatus;
}

export interface W4ReadinessCheck {
  key: string;
  name: string;
  status: 'passed' | 'failed';
  detail: string;
}

export interface ModuleSwitchStatus {
  practice_copy: boolean;
  w4_readiness?: { self_service: W4ReadinessCheck[]; assisted_in_person: W4ReadinessCheck[] } | null;
  guam_today: string;
  modules: CompanyModule[];
}

export type Transition = {
  key: string;
  expected_id: number | null;
} & ({ on: true; checks: Record<string, string | number | null | Record<string, string>>; catch_up_from: string | null } | { on: false; reason: string });

const path = (companyId: number) => `/admin/companies/${companyId}/module_switches`;

export const moduleSwitchesApi = {
  get: (companyId: number, signal?: AbortSignal) =>
    api.get<ModuleSwitchStatus>(path(companyId), undefined, { companyId, signal }),
  previewCatchUp: (companyId: number, from: string, signal: AbortSignal, key?: string) =>
    api.get<{ employees: number; sources: number }>(path(companyId), { catch_up_from: from, key }, { companyId, signal }),
  update: (companyId: number, transition: Transition) =>
    api.patch<ModuleSwitchStatus>(path(companyId), transition, { companyId }),
  /** The same change as a raw request, for useStepUpRequest to retry after Clerk's prompt. */
  sendWithToken: (token: string, companyId: number, transition: Transition) =>
    sendPayrollApprovalRequest(token, companyId, path(companyId), 'PATCH', transition),
};
