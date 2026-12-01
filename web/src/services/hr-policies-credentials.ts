import api from '@/services/api';

export type HrOwnerParty = 'client' | 'cornerstone';

export interface AudienceRule {
  scope: 'all_active' | 'assigned_only' | 'employment_types' | 'departments' | 'job_roles';
  employment_types?: string[];
  department_ids?: number[];
  company_job_role_ids?: number[];
}

export interface PolicyVersionSummary {
  id: number;
  version_number: number;
  version_label: string;
  effective_on: string;
  summary?: string;
  master_copy_location?: string;
  published_at: string;
  published_by_name?: string | null;
  requires_reacknowledgment: boolean;
  acknowledged_count?: number;
  covered_count?: number;
  pending_count?: number;
}

export interface CompanyPolicyRecord {
  id: number;
  title: string;
  owner_party: HrOwnerParty;
  audience_rule: AudienceRule;
  ack_due_days: number;
  status: 'active' | 'archived';
  archived_at: string | null;
  status_only?: boolean;
  latest_version: PolicyVersionSummary | null;
  versions: PolicyVersionSummary[];
}

export interface CompanyPoliciesResponse {
  turned_off_at: string | null;
  active: boolean;
  never_activated?: boolean;
  can_manage: boolean;
  guam_today: string;
  policies: CompanyPolicyRecord[];
}

export interface PolicyComplianceRow {
  employee_id: number;
  employee_name: string;
  employee_status: string;
  in_current_audience: boolean;
  status: 'acknowledged' | 'pending';
  acknowledged_on: string | null;
  method: string | null;
  paper_location?: string | null;
  recorded_by_name?: string | null;
  note?: string | null;
}

export interface CompanyPolicyDetailResponse {
  turned_off_at: string | null;
  active: boolean;
  never_activated?: boolean;
  can_manage: boolean;
  policy: CompanyPolicyRecord;
  selected_version_id: number | null;
  status_only: boolean;
  acknowledgments_report: PolicyComplianceRow[];
}

export interface PolicyAcknowledgmentRecord {
  id: number;
  company_policy_version_id: number;
  version_label: string;
  method: 'paper_recorded';
  acknowledged_on: string;
  paper_location?: string | null;
  recorded_by_name?: string | null;
  note?: string | null;
}

export interface EmployeePolicyItem {
  id: number;
  title: string;
  owner_party: HrOwnerParty;
  status: 'active' | 'archived';
  status_only: boolean;
  writable: boolean;
  latest_version: PolicyVersionSummary | null;
  current_acknowledgment: PolicyAcknowledgmentRecord | null;
  acknowledgments: PolicyAcknowledgmentRecord[];
}

export interface EmployeePoliciesResponse {
  turned_off_at: string | null;
  active: boolean;
  guam_today: string;
  policies: EmployeePolicyItem[];
}

export type CredentialCategory = 'health_certificate' | 'license' | 'certification' | 'permit' | 'other';
export type CredentialDerivedStatus = 'current' | 'expiring_soon' | 'expired' | 'replaced' | 'waived' | 'inactive';

export interface CompanyCredentialTypeRecord {
  id: number;
  name: string;
  category: CredentialCategory;
  owner_party: HrOwnerParty;
  applies_to?: AudienceRule;
  reminder_days: number[];
  renewal_note?: string | null;
  status?: 'active' | 'archived';
  archived_at?: string | null;
  writable?: boolean;
  counts?: { current: number; expiring_soon: number; expired: number; total_active: number };
}

export interface CompanyCredentialOverviewRow {
  id: number;
  employee_id: number;
  employee_name: string;
  employee_status: string;
  company_credential_type_id: number;
  credential_type_name: string;
  owner_party: HrOwnerParty;
  issued_on: string;
  expires_on: string | null;
  days_until_expiry: number | null;
  derived_status: CredentialDerivedStatus;
  verified_at: string | null;
}

export interface CompanyCredentialsResponse {
  turned_off_at: string | null;
  active: boolean;
  never_activated?: boolean;
  can_manage: boolean;
  guam_today: string;
  summary: { current: number; expiring_soon: number; expired: number; total_active: number };
  credential_types: CompanyCredentialTypeRecord[];
  credentials: CompanyCredentialOverviewRow[];
}

export interface LinkableDocumentOption {
  id: number;
  title: string;
  file_name: string;
  category: string;
  scan_status: string;
}

export interface EmployeeCredentialRecord {
  id: number;
  company_credential_type_id: number;
  credential_type_name: string;
  category: CredentialCategory;
  owner_party: HrOwnerParty;
  renewal_note?: string | null;
  issued_on: string;
  expires_on: string | null;
  days_until_expiry: number | null;
  state: 'active' | 'replaced' | 'waived' | 'inactive';
  derived_status: CredentialDerivedStatus;
  identifier_last4?: string | null;
  verified_at: string | null;
  verified_by_name?: string | null;
  recorded_by_name?: string | null;
  replaces_credential_id?: number | null;
  replaced_by_credential_id?: number | null;
  status_only: boolean;
  writable: boolean;
  can_waive: boolean;
  paper_location?: string | null;
  state_reason?: string | null;
  state_changed_by_name?: string | null;
  state_changed_at?: string | null;
  note?: string | null;
  client_document?: { id: number; title: string; file_name: string; scan_status: string } | null;
}

export interface EmployeeCredentialsResponse {
  turned_off_at: string | null;
  active: boolean;
  guam_today: string;
  credential_types: CompanyCredentialTypeRecord[];
  linkable_documents: LinkableDocumentOption[];
  credentials: EmployeeCredentialRecord[];
}

const ns = (audience: 'staff' | 'client') => (audience === 'staff' ? 'admin' : 'client');

export const policiesApi = {
  list(audience: 'staff' | 'client', companyId: number, signal?: AbortSignal) {
    return api.get<CompanyPoliciesResponse | undefined>(`/${ns(audience)}/policies`, undefined, { companyId, signal });
  },
  show(audience: 'staff' | 'client', companyId: number, policyId: number, versionId?: number, signal?: AbortSignal) {
    return api.get<CompanyPolicyDetailResponse | undefined>(
      `/${ns(audience)}/policies/${policyId}`,
      versionId ? { version_id: versionId } : undefined,
      { companyId, signal },
    );
  },
  create(companyId: number, payload: {
    title: string;
    owner_party: HrOwnerParty;
    audience_rule: AudienceRule;
    ack_due_days: number;
    version_label: string;
    effective_on: string;
    summary: string;
    master_copy_location: string;
  }) {
    return api.post<CompanyPolicyRecord>('/admin/policies', payload, { companyId });
  },
  update(companyId: number, policyId: number, payload: Partial<{
    title: string;
    owner_party: HrOwnerParty;
    audience_rule: AudienceRule;
    ack_due_days: number;
    status: 'active' | 'archived';
  }>) {
    return api.patch<CompanyPolicyRecord>(`/admin/policies/${policyId}`, payload, { companyId });
  },
  publishVersion(companyId: number, policyId: number, payload: {
    version_label: string;
    effective_on: string;
    summary: string;
    master_copy_location: string;
    requires_reacknowledgment: boolean;
  }) {
    return api.post<CompanyPolicyRecord>(`/admin/policies/${policyId}/versions`, payload, { companyId });
  },
  employeeList(audience: 'staff' | 'client', companyId: number, employeeId: number, signal?: AbortSignal) {
    return api.get<EmployeePoliciesResponse | undefined>(
      `/${ns(audience)}/employees/${employeeId}/policies`,
      undefined,
      { companyId, signal },
    );
  },
  recordAcknowledgment(audience: 'staff' | 'client', companyId: number, employeeId: number, payload: {
    company_policy_version_id: number;
    acknowledged_on: string;
    paper_location: string;
    note?: string;
  }) {
    return api.post<PolicyAcknowledgmentRecord>(
      `/${ns(audience)}/employees/${employeeId}/policy_acknowledgments`,
      payload,
      { companyId },
    );
  },
};

export const credentialsApi = {
  listCompany(audience: 'staff' | 'client', companyId: number, signal?: AbortSignal) {
    return api.get<CompanyCredentialsResponse | undefined>(`/${ns(audience)}/credential_types`, undefined, { companyId, signal });
  },
  createType(companyId: number, payload: {
    name: string;
    category: CredentialCategory;
    owner_party: HrOwnerParty;
    applies_to: AudienceRule;
    reminder_days: number[];
    renewal_note?: string;
  }) {
    return api.post<CompanyCredentialTypeRecord>('/admin/credential_types', payload, { companyId });
  },
  updateType(companyId: number, typeId: number, payload: Partial<{
    name: string;
    category: CredentialCategory;
    owner_party: HrOwnerParty;
    applies_to: AudienceRule;
    reminder_days: number[];
    renewal_note: string;
    status: 'active' | 'archived';
  }>) {
    return api.patch<CompanyCredentialTypeRecord>(`/admin/credential_types/${typeId}`, payload, { companyId });
  },
  employeeList(audience: 'staff' | 'client', companyId: number, employeeId: number, signal?: AbortSignal) {
    return api.get<EmployeeCredentialsResponse | undefined>(
      `/${ns(audience)}/employees/${employeeId}/credentials`,
      undefined,
      { companyId, signal },
    );
  },
  createEmployeeCredential(audience: 'staff' | 'client', companyId: number, employeeId: number, payload: {
    company_credential_type_id: number;
    issued_on: string;
    expires_on?: string | null;
    identifier_last4?: string | null;
    paper_location?: string | null;
    client_document_id?: number | null;
    replaces_credential_id?: number | null;
    verify?: boolean;
    note?: string | null;
  }) {
    return api.post<EmployeeCredentialRecord>(`/${ns(audience)}/employees/${employeeId}/credentials`, payload, { companyId });
  },
  updateEmployeeCredential(audience: 'staff' | 'client', companyId: number, employeeId: number, credentialId: number, payload: Partial<{
    paper_location: string | null;
    client_document_id: number | null;
    verify: boolean;
    note: string | null;
    state: 'waived' | 'inactive';
    state_reason: string;
  }>) {
    return api.patch<EmployeeCredentialRecord>(
      `/${ns(audience)}/employees/${employeeId}/credentials/${credentialId}`,
      payload,
      { companyId },
    );
  },
};
