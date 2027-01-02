import type { ProvenanceKey, SettingValue } from '@/services/operating-profile';

// Plain-English values and layer names for the firm-defaultable settings
// (PlatformConfigCatalog), shared by Firm defaults and How this client runs.

export const SETTING_VALUE_LABELS: Record<string, Record<string, string>> = {
  'tips.default': {
    paid_in_check: 'Paid on the check',
    already_paid_out: 'Already paid out',
  },
  'overtime.mode': {
    source_reports: 'Source reports',
    weekly_split: 'Weekly split',
    total_as_regular_warn_over_80: 'Total as regular (warn over 80 hours)',
    daily_records: 'Daily records',
  },
  'workweek.alignment': {
    aligned: 'Aligned',
    warn_if_offset: 'Warn if offset',
  },
  'withholding.supplemental_method': {
    flat_rate: 'Flat supplemental rate',
    aggregate: 'Aggregate with regular pay',
  },
  'payday.non_business_day_rule': {
    keep_in_calendar_year: 'Previous business day, keeping the pay count in the calendar year (recommended)',
    previous_business_day: 'Previous business day',
    next_business_day: 'Next business day, within 7 days of the period end',
    no_shift: 'Keep the scheduled date',
  },
  'payday.calendar': {
    fed_and_guam: 'Federal Reserve and Guam holidays',
    fed_only: 'Federal Reserve holidays only',
  },
};

const BOOLEAN_LABELS: Record<string, [string, string]> = {
  'client_portal.sensitive_documents_visible': ['Visible to client users', 'Hidden from client users'],
  'employee_portal.phone_sign_in': ['Phone or email', 'Email only'],
};

/** A setting's value as staff read it. */
export function settingValueLabel(key: string, value: SettingValue | undefined): string {
  if (value === null || value === undefined || value === '') return 'Not set';
  if (typeof value === 'boolean') {
    const labels = BOOLEAN_LABELS[key];
    return labels ? labels[value ? 0 : 1] : value ? 'On' : 'Off';
  }
  if (key === 'employee_portal.former_access_years' && typeof value === 'number') return `${value} ${value === 1 ? 'year' : 'years'}`;
  if (typeof value === 'string') return SETTING_VALUE_LABELS[key]?.[value] ?? value.replaceAll('_', ' ');
  return String(value);
}

export const PROVENANCE_LABELS: Record<ProvenanceKey, string> = {
  platform: 'Standard setting',
  workbook: 'From its payroll workbook',
  adapter: 'From its file import',
  plan: 'Plan default',
  firm: 'Firm default',
  client: 'Client’s own setting',
  legacy_pinned: 'Kept its earlier setting',
};

const PROVENANCE_HELP: Record<ProvenanceKey, string> = {
  platform: 'Payroll’s standard value; neither the firm nor this client sets it.',
  workbook: 'Set by the payroll workbook format this client uses.',
  adapter: 'Set by this client’s file import or its earlier saved settings.',
  plan: 'Set by this client’s plan.',
  firm: 'Follows the firm’s default, and changes when the firm’s default changes.',
  client: 'This client’s own value; it stays put when the firm’s default changes.',
  legacy_pinned: 'Kept at this client’s value from before firm defaults; it ignores the firm’s default until reset or adopted.',
};

export const PROVENANCE_VARIANT: Record<ProvenanceKey, 'default' | 'info' | 'warning' | 'outline' | 'success'> = {
  platform: 'default',
  workbook: 'outline',
  adapter: 'outline',
  plan: 'outline',
  firm: 'info',
  client: 'success',
  legacy_pinned: 'warning',
};

export function provenanceHelp(key: ProvenanceKey): string {
  return PROVENANCE_HELP[key] ?? '';
}

/** Where a setting's value comes from, in this app's words rather than the API's label. */
export function provenanceLabel(setting: { provenance: string; provenance_key: ProvenanceKey }): string {
  return PROVENANCE_LABELS[setting.provenance_key] ?? setting.provenance;
}
