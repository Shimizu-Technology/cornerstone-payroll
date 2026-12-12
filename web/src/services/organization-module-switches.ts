import api, { ApiError, getActiveCompanyId, getApiBaseUrl } from '@/services/api';
import type { EnforcementMode } from '@/services/platform-entitlements';
import { supportToken } from '@/support/grant';
import { trackedFetch } from '@/lib/tracked-fetch';

// Organization-scoped operational switches (OrganizationModuleSwitchService).
// Organization admins and platform admins only; a contained (demo or
// practice) client selected in the switcher makes every write fail closed.

export type OrganizationSwitchKey = 'org.firm_ops.enabled' | 'org.tax_staff_shared_login' | 'org.website.publishing';

export interface OrganizationReadinessCheck {
  key: string;
  label: string;
  status: 'passed' | 'failed';
  detail: string;
}

export interface OrganizationSwitchChange {
  id: number;
  on: boolean;
  at: string | null;
  by: string | null;
  reason?: string | null;
  checks?: Record<string, unknown> | null;
}

export interface OrganizationModuleSwitch {
  key: OrganizationSwitchKey;
  label: string;
  on: boolean;
  open_switch_id: number | null;
  /** Sent back on every change: the open switch's ID, or null while off. */
  expected_id: number | null;
  latest_id: number | null;
  turned_on_at: string | null;
  turned_on_by: string | null;
  owning_module: string;
  entitled: boolean;
  /** Entitled, or the organization's plan is advisory. */
  permitted: boolean;
  enforcement_mode: EnforcementMode;
  /** Turning it on needs the admin's own fresh second factor. Turning it off never does. */
  second_factor_required: boolean;
  checks: Record<string, unknown>;
  readiness_checks: OrganizationReadinessCheck[];
  ready: boolean;
  activation_blocker: string | null;
  history: OrganizationSwitchChange[];
}

export interface OrganizationModuleSwitchStatus {
  organization_id: number;
  organization_name: string;
  enforcement_mode: EnforcementMode;
  module_switches: OrganizationModuleSwitch[];
  /** Only on a PATCH response: the switch that changed. */
  module_switch?: OrganizationModuleSwitch;
}

export type OrganizationSwitchTransition =
  | { on: true; expected_id: number | null; checks: Record<string, string>; reason?: string }
  | { on: false; expected_id: number | null; reason: string };

export const ORGANIZATION_SWITCH_REASON_MAX_LENGTH = 500;

const path = (organizationId: number) => `/admin/organizations/${organizationId}/module_switches`;
const switchPath = (organizationId: number, key: string) => `${path(organizationId)}/${encodeURIComponent(key)}`;

/** The selected client, so the API's containment policy still sees a demo or practice workspace. */
function writeHeaders(organizationId: number): Record<string, string> {
  const companyId = getActiveCompanyId();
  return { ...(companyId ? { 'X-Company-Id': String(companyId) } : {}), 'X-Organization-Id': String(organizationId) };
}

export const organizationModuleSwitchesApi = {
  get: (organizationId: number, signal?: AbortSignal) =>
    api.get<OrganizationModuleSwitchStatus>(path(organizationId), undefined, { signal }),
  update: (organizationId: number, key: string, transition: OrganizationSwitchTransition) =>
    api.patch<OrganizationModuleSwitchStatus>(switchPath(organizationId, key), transition,
      { headers: { 'X-Organization-Id': String(organizationId) } }),
  /** The same change as a raw request, so the second-factor prompt can retry it with a new token. */
  sendWithToken: (token: string, organizationId: number, key: string, transition: OrganizationSwitchTransition): Promise<Response> => {
    // A support view is read only, and this raw request skips the app's request wrapper.
    if (supportToken) return Promise.reject(new ApiError('This support session is view only.', 403));
    return trackedFetch(`${getApiBaseUrl()}${switchPath(organizationId, key)}`, {
      method: 'PATCH',
      cache: 'no-store',
      redirect: 'error',
      headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), 'Content-Type': 'application/json', ...writeHeaders(organizationId) },
      body: JSON.stringify(transition),
    });
  },
};
