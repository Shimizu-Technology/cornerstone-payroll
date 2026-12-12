import api, { ApiError, getActiveCompanyId, getApiBaseUrl } from '@/services/api';
import { supportToken } from '@/support/grant';
import type { TaxStaffAccessGrantRecord, TaxStaffRole } from '@/types';
import { trackedFetch } from '@/lib/tracked-fetch';

// Organization-level Tax Practice controls for organization and platform
// admins: the three org.tax_practice.* switches, Tax staff access grants and
// (platform admins only) the counsel clearance a live organization needs
// before any Tax switch turns on. Turning a switch on, every grant change and
// every clearance change need the admin's own fresh second factor, so those
// go out as raw requests useStepUpRequest can retry after Clerk's prompt.

export const TAX_PRACTICE_SWITCH_KEYS = [
  'org.tax_practice.workspace',
  'org.tax_practice.client_portal',
  'org.tax_practice.public_intake',
] as const;
export type TaxPracticeSwitchKey = typeof TAX_PRACTICE_SWITCH_KEYS[number];

export interface TaxReadinessCheck {
  key: string;
  label: string;
  status: 'passed' | 'failed';
  detail: string;
}

export interface TaxSwitchChange {
  id: number;
  on: boolean;
  at: string | null;
  by: string | null;
  reason?: string | null;
}

export interface TaxPracticeSwitch {
  key: string;
  label: string;
  on: boolean;
  /** Sent back on every change: the open switch's ID, or null while off. */
  expected_id: number | null;
  turned_on_at: string | null;
  turned_on_by: string | null;
  entitled: boolean;
  permitted: boolean;
  second_factor_required: boolean;
  readiness_checks: TaxReadinessCheck[];
  ready: boolean;
  activation_blocker: string | null;
  history: TaxSwitchChange[];
}

export interface TaxSwitchStatus {
  organization_id: number;
  organization_name: string;
  module_switches: TaxPracticeSwitch[];
}

export type TaxSwitchTransition =
  | { on: true; expected_id: number | null; checks: Record<string, string> }
  | { on: false; expected_id: number | null; reason: string };

export const TAX_SWITCH_REASON_MAX_LENGTH = 500;

export interface ComplianceClearance {
  id: number;
  organization_id: number;
  kind: 'tax_practice_counsel';
  active: boolean;
  granted_at: string | null;
  granted_by: string | null;
  reason: string;
  reference_note: string | null;
  revoked_at: string | null;
  revoked_by: string | null;
  revoke_reason: string | null;
}

export interface ComplianceClearanceList {
  organization_id: number;
  organization_name: string;
  demo: boolean;
  data: ComplianceClearance[];
}

/** The firm's branded Tax Client Portal address (#982). The base domain is the server's TAX_PORTAL_BASE_DOMAIN. */
export interface PortalHostStatus {
  organization_id: number;
  organization_name: string;
  portal_host_label: string | null;
  /** Null until the platform's portal address is set up. */
  portal_base_domain: string | null;
  portal_host: string | null;
  portal_origin: string | null;
  /** True once the client portal switch was ever turned on: the label never changes after that. */
  locked: boolean;
  client_portal_active: boolean;
}

const orgPath = (organizationId: number) => `/admin/organizations/${organizationId}`;
const orgHeaders = (organizationId: number) => ({ 'X-Organization-Id': String(organizationId) });

function isTaxPracticeSwitch(item: { key: string }): boolean {
  return (TAX_PRACTICE_SWITCH_KEYS as readonly string[]).includes(item.key);
}

/** A write the second-factor prompt can retry with a fresh token. A support view never writes. */
function sendWithToken(token: string, path: string, method: 'POST' | 'PATCH', organizationId: number, body: object): Promise<Response> {
  if (supportToken) return Promise.reject(new ApiError('This support session is view only.', 403));
  return trackedFetch(`${getApiBaseUrl()}${path}`, {
    method,
    cache: 'no-store',
    redirect: 'error',
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      'Content-Type': 'application/json',
      // The selected client, so the API's containment policy still sees a demo or practice workspace.
      ...(getActiveCompanyId() ? { 'X-Company-Id': String(getActiveCompanyId()) } : {}),
      ...orgHeaders(organizationId),
    },
    body: JSON.stringify(body),
  });
}

export const taxPracticeAdminApi = {
  /** Only the Tax switches. The server lists them only for a demo or an entitled organization. */
  switches: async (organizationId: number, signal?: AbortSignal): Promise<TaxSwitchStatus> => {
    const status = await api.get<TaxSwitchStatus>(`${orgPath(organizationId)}/module_switches`, undefined, { signal });
    return { ...status, module_switches: status.module_switches.filter(isTaxPracticeSwitch) };
  },
  /** Turning a switch off never needs a second factor. */
  turnOff: (organizationId: number, key: string, expectedId: number | null, reason: string) =>
    api.patch<TaxSwitchStatus>(`${orgPath(organizationId)}/module_switches/${encodeURIComponent(key)}`,
      { on: false, expected_id: expectedId, reason }, { headers: orgHeaders(organizationId) }),
  sendSwitchWithToken: (token: string, organizationId: number, key: string, transition: TaxSwitchTransition) =>
    sendWithToken(token, `${orgPath(organizationId)}/module_switches/${encodeURIComponent(key)}`, 'PATCH', organizationId, transition),

  grants: (organizationId: number, signal?: AbortSignal) =>
    api.get<{ data: TaxStaffAccessGrantRecord[] }>('/admin/tax_staff_access_grants', { organization_id: organizationId }, { signal })
      .then((response) => response.data),
  sendGrantCreateWithToken: (token: string, organizationId: number, input: { user_id: number; tax_role: TaxStaffRole }) =>
    sendWithToken(token, '/admin/tax_staff_access_grants', 'POST', organizationId,
      { organization_id: organizationId, tax_staff_access_grant: input }),
  sendGrantUpdateWithToken: (token: string, organizationId: number, grantId: number, input: { tax_role: TaxStaffRole; expected_updated_at?: string | null }) =>
    sendWithToken(token, `/admin/tax_staff_access_grants/${grantId}`, 'PATCH', organizationId,
      { organization_id: organizationId, tax_staff_access_grant: input }),
  sendGrantRevokeWithToken: (token: string, organizationId: number, grantId: number, reason: string) =>
    sendWithToken(token, `/admin/tax_staff_access_grants/${grantId}/revoke`, 'POST', organizationId,
      { organization_id: organizationId, revocation_reason: reason }),

  portalHost: (organizationId: number, signal?: AbortSignal) =>
    api.get<PortalHostStatus>(`${orgPath(organizationId)}/portal_host`, undefined, { signal }),
  updatePortalHost: (organizationId: number, portalHostLabel: string | null) =>
    api.patch<PortalHostStatus>(`${orgPath(organizationId)}/portal_host`, { portal_host_label: portalHostLabel }, { headers: orgHeaders(organizationId) }),

  clearances: (organizationId: number, signal?: AbortSignal) =>
    api.get<ComplianceClearanceList>(`${orgPath(organizationId)}/compliance_clearances`, undefined, { signal }),
  sendClearanceCreateWithToken: (token: string, organizationId: number, input: { reason: string; reference_note?: string }) =>
    sendWithToken(token, `${orgPath(organizationId)}/compliance_clearances`, 'POST', organizationId,
      { kind: 'tax_practice_counsel', ...input }),
  sendClearanceRevokeWithToken: (token: string, organizationId: number, clearanceId: number, reason: string) =>
    sendWithToken(token, `${orgPath(organizationId)}/compliance_clearances/${clearanceId}/revoke`, 'POST', organizationId,
      { revoke_reason: reason }),
};
