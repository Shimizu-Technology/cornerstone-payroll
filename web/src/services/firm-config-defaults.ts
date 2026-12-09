import api from '@/services/api';

// An organization's (firm's) effective-dated configuration defaults
// (OrganizationConfigDefaults::UpdateService). Organization admins and
// platform admins only; the API refuses support views, and a demo or
// practice client selected in the switcher (sent as X-Company-Id by the
// request wrapper) keeps every write contained.

export type FirmDefaultValue = string | number | boolean;
export type FirmDefaultOptions = Record<string, FirmDefaultValue>;

export interface FirmDefaultSetting {
  key: string;
  label: string;
  type: 'enum' | 'boolean' | 'integer';
  allowed: string[] | boolean[] | { min: number; max: number };
  platform_default: FirmDefaultValue;
}

/** One allowlisted option; the overtime pair is one option with two settings. */
export interface FirmDefaultOption {
  key: string;
  keys: string[];
  owning_module: string;
  /** Changes what payroll calculates, so committed pay periods guard it. */
  pay_calc: boolean;
  validation: string;
  help_text: string;
  settings: FirmDefaultSetting[];
}

export interface FirmDefaultVersion {
  id: number;
  version: number;
  effective_on: string;
  ends_on: string | null;
  superseded_at: string | null;
  lock_version: number;
  options: FirmDefaultOptions;
  changed_by_id: number | null;
  reason: string | null;
  created_at: string | null;
}

export interface FirmConfigDefaults {
  organization_id: number;
  organization_name: string;
  /** Guam today on the server. */
  as_of: string;
  current_version: number | null;
  effective: FirmDefaultVersion | null;
  scheduled: FirmDefaultVersion[];
  history: FirmDefaultVersion[];
  catalog: { version: number; options: FirmDefaultOption[]; provenance_labels: string[] };
  inheriting_company_count: number;
  /** Only on a PATCH response: the version just written. */
  saved?: FirmDefaultVersion;
}

export interface FirmDefaultsChange {
  effective_on: string;
  options: FirmDefaultOptions;
  reason: string;
  expected_version: number | null;
}

/** The 422 a pay-calculation default gets when an inheriting company's locked pay period would change. */
export interface PayPeriodImmutableError {
  error: string;
  code: 'pay_period_immutable';
  blocking_company_id: number;
  blocking_company_name: string;
  blocking_pay_period_id: number;
  earliest_safe_effective_on: string;
}

export const FIRM_DEFAULTS_REASON_MAX_LENGTH = 500;
export const OVERTIME_PAIR = ['overtime.mode', 'workweek.alignment'] as const;

/** 29 CFR 778.104: Warn if offset only works with source-reported overtime. */
export function incompatibleOvertimePair(overtime: unknown, alignment: unknown): boolean {
  return alignment === 'warn_if_offset' && overtime !== 'source_reports';
}

export function isPayPeriodImmutableError(value: unknown): value is PayPeriodImmutableError {
  const data = value && typeof value === 'object' ? value as Record<string, unknown> : {};
  return data.code === 'pay_period_immutable' && typeof data.blocking_company_name === 'string'
    && typeof data.earliest_safe_effective_on === 'string';
}

const path = (organizationId: number) => `/admin/organizations/${organizationId}/config_defaults`;
const headers = (organizationId: number) => ({ 'X-Organization-Id': String(organizationId) });

export const firmConfigDefaultsApi = {
  get: (organizationId: number, signal?: AbortSignal) =>
    api.get<FirmConfigDefaults>(path(organizationId), undefined, { signal }),
  update: (organizationId: number, change: FirmDefaultsChange) =>
    api.patch<FirmConfigDefaults>(path(organizationId), change, { headers: headers(organizationId) }),
};
