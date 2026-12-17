import api from '@/services/api';
import type { HoursSources } from '@/services/hours-source-choice';
import type { LifecyclePreflight } from '@/services/staff-employee-lifecycle';

export type SettingValue = string | number | boolean | string[] | number[] | null;
export type Settings = Record<string, SettingValue>;

export interface CatalogEntry {
  id: string;
  label: string;
  section: string;
  storage: 'column' | 'option';
  type: 'enum' | 'nullable_enum' | 'boolean' | 'nullable_string' | 'integer' | 'nullable_string_array' | 'uploaders';
  default: SettingValue;
  allowed: string[] | boolean[] | { min: number; max: number } | null;
  what: string;
  example: string;
  effect: string;
  requires: string[];
  deprecated?: boolean;
  locked_until_milestone?: number | null;
  /** Turned on and off on the Turn employee app on or off page, not here. */
  managed_by_employee_app_switch?: boolean;
}

export interface OperatingProfileVersion {
  id: number | null;
  effective_on: string;
  ends_on: string | null;
  version: number;
  options: Record<string, unknown>;
  offering: string;
  hours_source: string;
  intake_adapter: string | null;
  intake_rules_format?: string | null;
  client_portal_enabled: boolean;
  employee_portal_enabled: boolean;
  persisted: boolean;
  reason: string | null;
  /** Kept on its values from before firm defaults; when false, firm-defaultable settings outside explicit_override_keys inherit. */
  legacy_pinned?: boolean;
  /** The firm-defaultable settings this version sets itself. A reset key may still have its old value in options. */
  explicit_override_keys?: string[];
}

export interface OperatingProfileResponse {
  as_of: string;
  client_name: string;
  lock_version: number;
  available_effective_dates: string[];
  /** Settings pay never reads: saved on their own, they can start today (as_of). */
  today_forward_keys?: string[];
  workbook_overtime_defaults?: Record<string, { overtime_mode: string; workweek_alignment: string }>;
  workbook_setup?: {
    portal_selected: boolean;
    earliest_draft_date: string | null;
    drafts: Record<string, { workweek_problem: string | null }>;
  };
  effective: OperatingProfileVersion;
  history: OperatingProfileVersion[];
  catalog: CatalogEntry[];
  editable_keys: string[];
  locked_keys: string[];
  offering_presets: Record<string, Settings>;
  connected_source_active: boolean;
  hours_sources?: HoursSources;
  payroll_intake_source_types?: string[];
  employee_lifecycle_preflight?: LifecyclePreflight | null;
  /** The firm-defaultable settings as payroll resolves them today, with the layer each comes from. */
  layered_settings?: LayeredSettings;
  /** The scheduled version (history[0], starting after as_of) as payroll will resolve it from its start; null with none scheduled. */
  scheduled_layered_settings?: LayeredSettings | null;
}

export type ProvenanceKey = 'platform' | 'workbook' | 'adapter' | 'plan' | 'firm' | 'client' | 'legacy_pinned';

export interface LayeredSetting {
  key: string;
  label: string;
  /** The allowlisted option it belongs to; the overtime pair shares one. */
  option_key: string;
  owning_module: string;
  pay_calc: boolean;
  value: SettingValue;
  /** Platform default, Workbook default, Adapter/Legacy settings, Plan default, Firm default, Client override or Pinned to client. */
  provenance: string;
  provenance_key: ProvenanceKey;
  explicit_override: boolean;
  inherits: boolean;
  firm_default_value: SettingValue;
  /** What it would resolve to without this company's override. */
  inherited_value: SettingValue;
}

export interface LayeredSettings {
  /** Kept at the values it had before firm defaults existed, until someone resets or adopts. */
  legacy_pinned: boolean;
  intake_format: string | null;
  firm_default: { version: number; effective_on: string; options: Record<string, SettingValue> } | null;
  settings: LayeredSetting[];
}

export interface OperatingProfileUpdate {
  effective_on: string;
  reason: string;
  lock_version: number;
  changes?: Settings;
  /** Reset to inherited (the overtime pair resets together). */
  reset_override_keys?: string[];
  /** Every firm-defaultable setting follows the firm from now on. */
  adopt_firm_defaults?: boolean;
}

export const operatingProfileApi = {
  /** on (YYYY-MM-DD) resolves the profile and its layered settings as of that date instead of today. */
  get: (companyId: number, signal?: AbortSignal, on?: string) =>
    api.get<OperatingProfileResponse>(`/admin/companies/${companyId}/operating_profile`, on ? { on } : undefined, { companyId, signal }),
  updatePrimaryHoursSource: (companyId: number, input: {
    primary_hours_source: string;
    expected_primary_hours_source: string;
    reason: string;
  }) => api.patch<OperatingProfileResponse>(`/admin/companies/${companyId}/operating_profile`, input, { companyId }),
  update: (companyId: number, input: OperatingProfileUpdate) =>
    api.patch<OperatingProfileResponse & { saved: OperatingProfileVersion }>(
      `/admin/companies/${companyId}/operating_profile`, input, { companyId },
    ),
};
