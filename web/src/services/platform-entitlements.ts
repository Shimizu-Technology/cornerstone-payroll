import api, { ApiError, getActiveCompanyId, getApiBaseUrl } from '@/services/api';
import { supportToken } from '@/support/grant';
import { trackedFetch } from '@/lib/tracked-fetch';

// Platform entitlements: what a company or organization is allowed to use.
// Switches (module_switches, organization module switches, the Employee App
// switch) still decide what is turned on. No prices live here or on the API.

export type PlanKey = 'base' | 'portals_hr' | 'workforce_suite';
export type PayerType = 'firm' | 'client';
export type EnforcementMode = 'advisory' | 'enforced';
export type CompanyAddonKey = 'company.website' | 'company.certified_payroll' | 'company.register_import';
export type OrganizationAddonKey = 'org.firm_ops' | 'org.tax_practice' | 'org.website';
export type CombinedSwitchStatus = 'not_in_plan' | 'entitled_off_readiness_pending' | 'entitled_ready' | 'active';

export const PLAN_KEYS: PlanKey[] = ['base', 'portals_hr', 'workforce_suite'];
export const COMPANY_ADDON_KEYS: CompanyAddonKey[] = ['company.website', 'company.certified_payroll', 'company.register_import'];

/** Labels the screens need before (or without) the catalog; the catalog's own labels win when loaded. */
export const MODULE_LABELS: Record<string, string> = {
  'core.payroll': 'Core Payroll',
  'company.portals_and_hr': 'Portals & HR',
  'company.timekeeping': 'Timekeeping',
  'company.register_import': 'Register Import',
  'company.certified_payroll': 'Certified Payroll',
  'company.website': 'Website',
  'org.firm_ops': 'Firm Operations',
  'org.tax_practice': 'Tax Practice',
  'org.website': 'Website',
};
export const PLAN_LABELS: Record<PlanKey, string> = { base: 'Base', portals_hr: 'Portals & HR', workforce_suite: 'Workforce Suite' };
export const PAYER_LABELS: Record<PayerType, string> = { firm: 'Firm pays', client: 'Client pays' };
export const ENFORCEMENT_LABELS: Record<EnforcementMode, string> = { advisory: 'Advisory', enforced: 'Enforced' };
export const LEGACY_PLAN_LABEL = 'Legacy / plan not assigned (advisory)';

export function moduleLabel(key: string, catalog?: PlatformCatalog | null): string {
  return catalog?.modules.modules.find((item) => item.key === key)?.label ?? MODULE_LABELS[key] ?? key;
}

// ---- /auth/me ------------------------------------------------------------

export interface CapacitySummary {
  live_payroll_clients: { count: number; limit: number | null; unlimited: boolean; over_limit: boolean };
  staff_seats: {
    count: number; regular_limit: number | null; seasonal_limit: number | null;
    seasonal_seats_active_until: string | null; seasonal_boost_active: boolean;
    capacity: number | null; unlimited: boolean; over_limit: boolean;
  };
  custom_domain_limit: number | null;
}

/** Staff (super_admin, org_admin, admin, manager, accountant): commercial terms included. */
export interface StaffAuthEntitlements {
  organization_id: number;
  organization_modules: string[];
  organization_enforcement_mode: EnforcementMode;
  organization_legacy: boolean;
  company_id: number | null;
  company_plan: PlanKey | null;
  company_addons: string[] | null;
  company_modules: string[] | null;
  company_legacy: boolean | null;
  payer_type: PayerType | null;
  enforcement_mode: EnforcementMode | null;
  limits_summary: CapacitySummary;
}
/** tax_only: organization modules and nothing commercial. */
export interface TaxOnlyAuthEntitlements { organization_modules: string[] }
/** Other roles the server answers for: module keys only, never plan, payer or limits. */
export interface LimitedAuthEntitlements { company_modules: string[] | null; enforcement_mode: EnforcementMode | null }

export type AuthEntitlements = StaffAuthEntitlements | TaxOnlyAuthEntitlements | LimitedAuthEntitlements;

export function isStaffEntitlements(value: AuthEntitlements | null | undefined): value is StaffAuthEntitlements {
  return Boolean(value && 'organization_id' in value && 'limits_summary' in value);
}

// ---- Catalog ---------------------------------------------------------------

export interface CatalogModule {
  key: string;
  scope: 'company' | 'organization';
  label: string;
  kind: 'base' | 'tier' | 'addon';
  description: string;
  always_entitled: boolean;
  placeholder: boolean;
  requires: string[];
  implies: string[];
  surfaces: string[];
  switch_keys: string[];
}
export interface CatalogSwitch {
  key: string;
  registry: string;
  owning_module: string;
  also_entitled_by: string[];
  forthcoming?: boolean | null;
  enforcement_scope: 'company' | 'organization';
}
export interface CatalogPlan { key: PlanKey; label: string; module_keys: string[] }
export interface PlatformCatalog {
  modules: { version: number; modules: CatalogModule[]; switches: CatalogSwitch[] };
  plans: {
    version: number;
    plans: CatalogPlan[];
    default_plan_key: PlanKey;
    company_addons: { key: CompanyAddonKey; label: string }[];
    organization_addons: { key: OrganizationAddonKey; label: string }[];
  };
  enforcement_modes: EnforcementMode[];
  payer_types: PayerType[];
  organization_limit_keys: string[];
  company_limit_keys: string[];
}

// ---- Entitlement records ---------------------------------------------------

export interface CompanyEntitlement {
  company_id: number;
  company_name: string;
  organization_id: number;
  /** No current entitlement row: shown as "Legacy · plan not assigned", always advisory. */
  legacy: boolean;
  practice_copy: boolean;
  demo: boolean;
  version: number | null;
  effective_on: string | null;
  plan_key: PlanKey | null;
  plan_label: string | null;
  addon_module_keys: string[];
  payer_type: PayerType | null;
  enforcement_mode: EnforcementMode;
  organization_enforcement_mode: EnforcementMode;
  limits: Record<string, number | null>;
  module_keys: string[];
  organization_module_keys: string[];
}

/** One company in the organization payload (Presenter.managed_company). */
export interface ManagedCompanyEntitlement {
  id: number;
  name: string;
  active: boolean;
  live_payroll: boolean;
  demo: boolean;
  practice_copy: boolean;
  legacy: boolean;
  plan_key: PlanKey | null;
  addon_module_keys: string[];
  payer_type: PayerType | null;
  enforcement_mode: EnforcementMode;
}

/** Presenter.organization: what a dry run's current and proposed hold (no name, no companies). */
export interface OrganizationEntitlementView {
  organization_id: number;
  legacy: boolean;
  version: number | null;
  effective_on: string | null;
  enforcement_mode: EnforcementMode;
  enabled_module_keys: string[];
  module_keys: string[];
  implied_module_keys: string[];
  limits: Record<string, number | null>;
  seasonal_seats_active_until: string | null;
  capacity: CapacitySummary;
}

/** The show and saved payloads: the view plus the organization's name and every company it manages. */
export interface OrganizationEntitlement extends OrganizationEntitlementView {
  organization_name: string;
  companies: ManagedCompanyEntitlement[];
}

// ---- Conflicts and the typed downgrade confirmation (four surfaces) --------

export interface ConfirmDowngradePayload {
  organization_switch_ids: number[];
  company_switch_ids: number[];
  employee_app_activation_ids: number[];
  client_portal_profile_ids: number[];
}
export interface OrganizationSwitchConflict {
  id: number | null; key: string; label: string; owning_module: string; turned_on_at: string | null;
  blocking: boolean; active_grants_count?: number; legacy_flag_only?: boolean;
}
export interface CompanySwitchConflict {
  id: number; company_id: number; company_name: string; key: string; label: string;
  owning_module: string; also_entitled_by: string[]; blocking: boolean;
}
export interface EmployeeAppActivationConflict {
  id: number; company_id: number; company_name: string; part: string; activated_at: string; module_key: string; blocking: boolean;
}
export interface OperatingProfileConflict {
  id: number; company_id: number; company_name: string; version: number; effective_on: string; ends_on: string | null;
  client_portal_enabled: boolean; employee_portal_enabled: boolean; employee_app_switch_keys: string[];
  module_key: string; blocking: boolean;
}
export interface FirmOpsUsageSignal { surface: string; count: number; module_key: string; enforced: boolean; blocking: false; message: string }
export interface LimitConflict {
  limit_key: string;
  current_count: number;
  proposed_limit: number;
  requires_confirmation: boolean;
  message: string;
  /** Staff seat conflicts only. */
  regular_limit?: number | null;
  seasonal_limit?: number | null;
  seasonal_boost_active?: boolean;
}

export interface EntitlementConflicts {
  has_conflicts: boolean;
  has_blocking_conflicts: boolean;
  requires_confirmation: boolean;
  confirmation_flags_required: string[];
  confirmation_payload: ConfirmDowngradePayload;
  organization_switches: OrganizationSwitchConflict[];
  company_switches: CompanySwitchConflict[];
  employee_app_activations: EmployeeAppActivationConflict[];
  operating_profiles: OperatingProfileConflict[];
  firm_ops_usage: FirmOpsUsageSignal[];
  limit_conflicts: LimitConflict[];
}

export interface EntitlementDryRun<View> {
  dry_run: true;
  can_apply: boolean;
  requires_confirmation: boolean;
  confirmation_flags_required: string[];
  confirmation_payload: ConfirmDowngradePayload;
  current: View;
  proposed: View;
  conflicts: EntitlementConflicts;
}

/** What DowngradeCascade turned off in the same transaction as the save. */
export interface CascadeSummary {
  revoked_organization_switch_ids: number[];
  revoked_company_switch_ids: number[];
  revoked_employee_app_activation_ids: number[];
  updated_profile_ids: number[];
  cleared_tax_staff_shared_login_flag: boolean;
}
export type AppliedEntitlement<View> = View & { conflicts: EntitlementConflicts; cascade?: CascadeSummary };

/** The saved record without the write's conflicts and cascade report. */
export function entitlementView<View extends object>(applied: AppliedEntitlement<View>): View {
  const view: Record<string, unknown> = { ...applied };
  delete view.conflicts;
  delete view.cascade;
  return view as View;
}

export interface CompanyEntitlementChanges {
  plan_key?: PlanKey;
  addon_module_keys?: string[];
  payer_type?: PayerType;
  enforcement_mode?: EnforcementMode;
  /** Guam today only: the API refuses backdated or future dates. */
  effective_on?: string;
}
export interface OrganizationEntitlementChanges {
  enabled_module_keys?: string[];
  enforcement_mode?: EnforcementMode;
  limits?: Record<string, number | null>;
  seasonal_seats_active_until?: string | null;
  effective_on?: string;
}
/** A save: the change, its required reason, and the previewed surfaces it confirms. */
export type EntitlementWrite<Changes> = Changes & {
  reason: string;
  confirm_downgrade?: ConfirmDowngradePayload;
  confirm_limit_below_current?: boolean;
};

/** Employee App parts (EmployeeAppActivation#part and profile switch keys) in plain English. */
export const EMPLOYEE_APP_PART_LABELS: Record<string, string> = {
  employee_portal_enabled: 'Employee app',
  subdomain_enabled: 'Company web address for the employee app',
  'employee_portal.features.stubs': 'Pay stubs',
  'employee_portal.features.tax_forms': 'Tax forms',
  'employee_portal.features.profile_requests': 'Profile change requests',
  'employee_portal.features.delivery_consent': 'Paperless delivery consent',
  'employee_portal.features.w4_requests': 'W-4 requests',
};

export function downgradeItemCount(conflicts: EntitlementConflicts | null | undefined): number {
  if (!conflicts) return 0;
  return conflicts.organization_switches.length + conflicts.company_switches.length
    + conflicts.employee_app_activations.length + conflicts.operating_profiles.length;
}

// ---- Write failures ----------------------------------------------------------

export type EntitlementFailureKind =
  | 'confirmation_required' // entitlement_conflicts: open the downgrade modal with these conflicts
  | 'confirmation_stale' // downgrade_confirmation_stale: refresh the preview and confirm again
  | 'limit_confirmation_required' // client_limit_below_current: confirm the lower client limit, then save again
  | 'lock_conflict' // entitlement_lock_conflict: nothing changed, retry
  | 'step_up' // the fresh second-factor check failed, was cancelled, or needs enrollment
  | 'forbidden'
  | 'invalid'
  | 'retry_later' // refused before any write (maintenance, sign-in ended, too many tries): nothing was saved
  | 'unconfirmed'; // the outcome is unknown (network, server error)

export interface EntitlementFailure {
  kind: EntitlementFailureKind;
  message: string;
  code?: string;
  conflicts?: EntitlementConflicts;
}

export const ENTITLEMENT_UNCONFIRMED =
  "Payroll couldn't confirm whether the package change was saved. Reload the page to see the current package before trying again.";
const LOCK_CONFLICT = 'Someone else is changing this account right now, so nothing was saved. Try again in a moment.';
const STALE = 'Something turned on or off since you reviewed this change. Review the updated list below, then confirm again.';
const LIMIT_BELOW_CURRENT = 'The new client limit is lower than the number of live payroll clients today. Existing clients stay as they are, but no more can be added or reactivated. Confirm the lower limit to save.';
const STEP_UP_INCOMPLETE = "This change needs a fresh two-step sign-in check, and it wasn't completed. Nothing was changed. Try again and confirm it's you when asked.";

function record(value: unknown): Record<string, unknown> {
  return value && typeof value === 'object' ? value as Record<string, unknown> : {};
}

/** Turns a refused entitlement write (status and JSON body) into what the screen should do next. */
export function entitlementFailure(status: number, body: unknown): EntitlementFailure {
  const data = record(body);
  const code = typeof data.code === 'string' ? data.code : undefined;
  const serverMessage = typeof data.error === 'string' && data.error.trim() ? data.error : undefined;
  const conflicts = data.conflicts && typeof data.conflicts === 'object' ? data.conflicts as EntitlementConflicts : undefined;
  if (status === 409) {
    if (code === 'downgrade_confirmation_stale') return { kind: 'confirmation_stale', code, message: STALE, conflicts };
    if (code === 'entitlement_conflicts' || code === 'downgrade_confirmation_invalid') {
      return { kind: 'confirmation_required', code, message: 'Review what will be turned off, then confirm.', conflicts };
    }
    if (code === 'entitlement_lock_conflict') return { kind: 'lock_conflict', code, message: LOCK_CONFLICT };
    if (code === 'client_limit_below_current') return { kind: 'limit_confirmation_required', code, message: LIMIT_BELOW_CURRENT, conflicts };
    return { kind: 'invalid', code, message: serverMessage ?? 'This change conflicts with the current package. Reload and try again.', conflicts };
  }
  if (status === 403) {
    if (record(data.clerk_error).reason === 'reverification-error') return { kind: 'step_up', code: 'step_up_required', message: STEP_UP_INCOMPLETE };
    if (code === 'mfa_enrollment_required' || code === 'mfa_required') {
      return { kind: 'step_up', code, message: serverMessage ?? 'Set up two-step sign-in on your own account before changing a package.' };
    }
    return { kind: 'forbidden', code, message: serverMessage ?? "Your login isn't allowed to change this package. Nothing was changed." };
  }
  // These refusals come before the write, so nothing was saved; say how to recover.
  if (status === 503 && code === 'write_maintenance') {
    return { kind: 'retry_later', code, message: `${serverMessage ?? 'Payroll is briefly paused for maintenance.'} Nothing was saved. Try again in a few minutes.` };
  }
  if (status === 401) return { kind: 'retry_later', code, message: 'Your sign-in has ended, so nothing was saved. Sign in again, then save the change.' };
  if (status === 429) return { kind: 'retry_later', code, message: 'Too many tries in a short time, so nothing was saved. Wait a minute, then try again.' };
  if (status === 422 || status === 404) return { kind: 'invalid', code, message: serverMessage ?? 'The package could not be saved. Check the form and try again.' };
  return { kind: 'unconfirmed', code, message: ENTITLEMENT_UNCONFIRMED };
}

// ---- Requests ----------------------------------------------------------------

const companyPath = (companyId: number) => `/admin/companies/${companyId}/entitlements`;
const organizationPath = (organizationId: number) => `/admin/organizations/${organizationId}/entitlements`;

/** The selected client, so the API's test-workspace containment checks still see a demo or practice workspace. */
function selectedCompanyHeader(): Record<string, string> {
  const companyId = getActiveCompanyId();
  return companyId ? { 'X-Company-Id': String(companyId) } : {};
}

/** A raw write for useOptionalStepUpRequest, so Clerk can retry it after the second-factor prompt. */
function sendWrite(token: string, path: string, body: object, headers: Record<string, string>): Promise<Response> {
  // A support view is read only, and this raw request skips the app's request wrapper.
  if (supportToken) return Promise.reject(new ApiError('This support session is view only.', 403));
  return trackedFetch(`${getApiBaseUrl()}${path}`, {
    method: 'PATCH',
    cache: 'no-store',
    redirect: 'error',
    headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), 'Content-Type': 'application/json', ...headers },
    body: JSON.stringify(body),
  });
}

/** A dry run never needs the step-up check; refusals come back as ApiError with the body in data. */
function preview<View>(path: string, changes: object, companyId?: number) {
  return api.patch<EntitlementDryRun<View>>(path, { ...changes, dry_run: true }, companyId === undefined ? {} : { companyId });
}

export const platformEntitlementsApi = {
  catalog: (signal?: AbortSignal) => api.get<PlatformCatalog>('/admin/platform/catalog', undefined, { signal }),

  company: (companyId: number, signal?: AbortSignal) =>
    api.get<CompanyEntitlement>(companyPath(companyId), undefined, { companyId, signal }),
  previewCompany: (companyId: number, changes: CompanyEntitlementChanges) =>
    preview<CompanyEntitlement>(companyPath(companyId), changes, companyId),
  sendCompanyWithToken: (token: string, companyId: number, write: EntitlementWrite<CompanyEntitlementChanges>) =>
    sendWrite(token, companyPath(companyId), write, { 'X-Company-Id': String(companyId) }),

  organization: (organizationId: number, signal?: AbortSignal) =>
    api.get<OrganizationEntitlement>(organizationPath(organizationId), undefined, { signal }),
  // Like organizationsApi, these keep the selected client's X-Company-Id so containment policy applies.
  previewOrganization: (organizationId: number, changes: OrganizationEntitlementChanges) =>
    preview<OrganizationEntitlementView>(organizationPath(organizationId), changes),
  sendOrganizationWithToken: (token: string, organizationId: number, write: EntitlementWrite<OrganizationEntitlementChanges>) =>
    sendWrite(token, organizationPath(organizationId), write, { ...selectedCompanyHeader(), 'X-Organization-Id': String(organizationId) }),
};
