import api from '@/services/api';

// Tax Practice staff APIs (/api/v1/tax_practice). Every request is checked on
// the server for an active Tax staff grant, a verified second factor and the
// org.tax_practice.workspace switch, and is refused for a support (View-As)
// session. Dates of birth and bank numbers come back masked; only
// revealSensitive returns them, and the server logs that read.

export type TaxStaffRoleName = 'admin' | 'employee';
export type TaxClientType = 'individual' | 'business';
export type TaxArchiveFilter = 'active' | 'archived' | 'all';
export type TaxFilingStatus =
  | 'single' | 'married_filing_jointly' | 'married_filing_separately' | 'head_of_household' | 'qualifying_surviving_spouse';
export type TaxImportMode = 'onboarding' | 'sample_onboarding' | 'live_migration';

export interface TaxPracticeContext {
  organization_id: number;
  organization_name: string;
  demo: boolean;
  user_id: number;
  grant_id: number;
  tax_role: TaxStaffRoleName;
}

export interface TaxClientSummary {
  id: number;
  client_type: TaxClientType;
  display_name: string;
  first_name: string | null;
  last_name: string | null;
  business_name: string | null;
  email: string | null;
  phone: string | null;
  filing_status: TaxFilingStatus | null;
  system_kind: 'internal' | null;
  internal: boolean;
  archived: boolean;
  archived_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface TaxClientContact {
  id: number;
  tax_client_id: number;
  first_name: string;
  last_name: string;
  email: string | null;
  phone: string | null;
  role: string | null;
  is_primary: boolean;
}

export interface TaxDependent {
  id: number;
  tax_client_id: number;
  name: string;
  relationship: string | null;
  months_lived_with_client: number | null;
  is_student: boolean;
  is_disabled: boolean;
  can_be_claimed_by_other: boolean;
  /** Always masked ("****-**-**") when set. */
  date_of_birth: string | null;
  has_date_of_birth: boolean;
}

export interface TaxServiceTypeReference {
  id: number;
  name: string;
  color: string | null;
  is_active: boolean;
}

export interface TaxClientDetail extends TaxClientSummary {
  /** Masked ("****-**-**") when set. */
  date_of_birth: string | null;
  has_date_of_birth: boolean;
  spouse_name: string | null;
  spouse_dob: string | null;
  has_spouse_dob: boolean;
  mailing_address: string | null;
  notification_preference: 'email' | 'none';
  has_tax_returns: boolean;
  is_new_client: boolean;
  has_prior_year_return: boolean;
  changes_from_prior_year: string | null;
  denied_eic_actc: boolean;
  denied_eic_actc_year: number | null;
  has_crypto_transactions: boolean;
  other_income: string | null;
  comments: string | null;
  wants_direct_deposit: boolean;
  bank_account_type: 'checking' | 'savings' | null;
  /** Last four digits only ("****1234"), or "****" for a short number. */
  bank_routing_number: string | null;
  bank_account_number: string | null;
  has_bank_details: boolean;
  legacy_source_id: string | null;
  contacts: TaxClientContact[];
  dependents: TaxDependent[];
  service_types: TaxServiceTypeReference[];
}

export interface TaxClientRevealed {
  id: number;
  date_of_birth: string | null;
  spouse_dob: string | null;
  bank_routing_number: string | null;
  bank_account_number: string | null;
  dependents: { id: number; date_of_birth: string | null }[];
}

/** Fields the client form sends. Bank numbers and dates are write-only: send them only when changed. */
export interface TaxClientInput {
  client_type?: TaxClientType;
  first_name?: string | null;
  last_name?: string | null;
  business_name?: string | null;
  email?: string | null;
  phone?: string | null;
  filing_status?: TaxFilingStatus | null;
  mailing_address?: string | null;
  notification_preference?: 'email' | 'none';
  spouse_name?: string | null;
  date_of_birth?: string | null;
  spouse_dob?: string | null;
  has_tax_returns?: boolean;
  is_new_client?: boolean;
  has_prior_year_return?: boolean;
  changes_from_prior_year?: string | null;
  denied_eic_actc?: boolean;
  denied_eic_actc_year?: number | null;
  has_crypto_transactions?: boolean;
  other_income?: string | null;
  comments?: string | null;
  bank_routing_number?: string | null;
  bank_account_number?: string | null;
  bank_account_type?: 'checking' | 'savings' | null;
  wants_direct_deposit?: boolean;
}

export interface TaxClientContactInput {
  first_name: string;
  last_name: string;
  email?: string | null;
  phone?: string | null;
  role?: string | null;
  is_primary?: boolean;
}

export interface TaxDependentInput {
  name: string;
  relationship?: string | null;
  date_of_birth?: string | null;
  months_lived_with_client?: number | null;
  is_student?: boolean;
  is_disabled?: boolean;
  can_be_claimed_by_other?: boolean;
}

export interface TaxServiceType {
  id: number;
  name: string;
  description: string | null;
  color: string | null;
  position: number | null;
  is_active: boolean;
  tasks: unknown[];
}

export interface TaxServiceTypeInput {
  name?: string;
  description?: string | null;
  color?: string | null;
  is_active?: boolean;
}

export interface TaxImportRow {
  row_number: number;
  status: 'valid' | 'invalid';
  display_name?: string;
  errors: string[];
}

export interface TaxImportSummary {
  import_mode: TaxImportMode;
  total_rows: number;
  valid_rows: number;
  invalid_rows: number;
  rows: TaxImportRow[];
  dry_run: boolean;
  created_count?: number;
  created_ids?: number[];
}

export type TaxConsentStatus = 'active' | 'expired' | 'revoked';

export interface TaxConsent {
  id: number;
  tax_client_id: number;
  tax_return_id: number | null;
  tax_year: number | null;
  consent_kind: 'use' | 'disclosure';
  purpose_key: 'payroll_entity_link' | 'advisory_cross_service' | 'third_party_disclosure' | 'portal_third_party_access';
  recipient_name: string | null;
  signature_method: 'staff_offline' | 'portal_esign';
  signer_name: string;
  granted_at: string;
  expires_at: string;
  status: TaxConsentStatus;
  active: boolean;
  revoked_at: string | null;
  revocation_reason: string | null;
}

export interface TaxPayrollLink {
  tax_client_id: number;
  linked: boolean;
  display_name?: string;
  company?: { id: number; name: string } | null;
  consent?: { id: number; purpose_key: string; consent_kind: string; granted_at: string; expires_at: string };
  returns?: { id: number; tax_year: number; return_type: string; form_type: string | null; jurisdiction: string; filed_at: string | null }[];
}

export interface TaxReturnSummary {
  id: number;
  tax_client_id: number;
  tax_year: number;
  return_type: string;
  form_type: string | null;
  jurisdiction: string;
  due_on: string | null;
  stage: { id: number; name: string; color: string | null; is_terminal: boolean } | null;
  filed_at: string | null;
}

export interface Paged<T> { items: T[]; page: number; perPage: number; total: number }

const base = '/tax_practice';
const clientPath = (id: number) => `${base}/clients/${id}`;

export const taxPracticeApi = {
  context: (signal?: AbortSignal) => api.get<TaxPracticeContext>(`${base}/context`, undefined, { signal }),

  listClients: async (
    params: { q?: string; client_type?: TaxClientType; archived?: TaxArchiveFilter; page?: number; per_page?: number },
    signal?: AbortSignal,
  ): Promise<Paged<TaxClientSummary>> => {
    const response = await api.get<{ clients: TaxClientSummary[]; meta: { page: number; per_page: number; total: number } }>(
      `${base}/clients`, { q: params.q || undefined, client_type: params.client_type, archived: params.archived, page: params.page, per_page: params.per_page },
      { signal });
    return { items: response.clients, page: response.meta.page, perPage: response.meta.per_page, total: response.meta.total };
  },
  getClient: (id: number, signal?: AbortSignal) =>
    api.get<{ client: TaxClientDetail }>(clientPath(id), undefined, { signal }).then((response) => response.client),
  createClient: (input: TaxClientInput) =>
    api.post<{ client: TaxClientDetail }>(`${base}/clients`, { client: input }).then((response) => response.client),
  updateClient: (id: number, input: TaxClientInput) =>
    api.patch<{ client: TaxClientDetail }>(clientPath(id), { client: input }).then((response) => response.client),
  archiveClient: (id: number) => api.post<{ client: TaxClientSummary }>(`${clientPath(id)}/archive`).then((response) => response.client),
  unarchiveClient: (id: number) => api.post<{ client: TaxClientSummary }>(`${clientPath(id)}/unarchive`).then((response) => response.client),
  revealSensitive: (id: number) =>
    api.post<{ client: TaxClientRevealed }>(`${clientPath(id)}/reveal_sensitive`).then((response) => response.client),

  createContact: (clientId: number, input: TaxClientContactInput) =>
    api.post<{ contact: TaxClientContact }>(`${clientPath(clientId)}/contacts`, { contact: input }).then((response) => response.contact),
  updateContact: (clientId: number, id: number, input: Partial<TaxClientContactInput>) =>
    api.patch<{ contact: TaxClientContact }>(`${clientPath(clientId)}/contacts/${id}`, { contact: input }).then((response) => response.contact),
  deleteContact: (clientId: number, id: number) => api.delete<void>(`${clientPath(clientId)}/contacts/${id}`),

  createDependent: (clientId: number, input: TaxDependentInput) =>
    api.post<{ dependent: TaxDependent }>(`${clientPath(clientId)}/dependents`, { dependent: input }).then((response) => response.dependent),
  updateDependent: (clientId: number, id: number, input: Partial<TaxDependentInput>) =>
    api.patch<{ dependent: TaxDependent }>(`${clientPath(clientId)}/dependents/${id}`, { dependent: input }).then((response) => response.dependent),
  deleteDependent: (clientId: number, id: number) => api.delete<void>(`${clientPath(clientId)}/dependents/${id}`),

  assignServiceType: (clientId: number, serviceTypeId: number) =>
    api.post<{ service_type: TaxServiceTypeReference }>(`${clientPath(clientId)}/service_types`, { practice_service_type_id: serviceTypeId })
      .then((response) => response.service_type),
  removeServiceType: (clientId: number, serviceTypeId: number) =>
    api.delete<void>(`${clientPath(clientId)}/service_types/${serviceTypeId}`),

  /** The practice's service catalog (Tax admins only). */
  listServiceTypes: (signal?: AbortSignal) =>
    api.get<{ service_types: TaxServiceType[] }>(`${base}/service_types`, undefined, { signal }).then((response) => response.service_types),
  createServiceType: (input: TaxServiceTypeInput) =>
    api.post<{ service_type: TaxServiceType }>(`${base}/service_types`, { service_type: input }).then((response) => response.service_type),
  updateServiceType: (id: number, input: TaxServiceTypeInput) =>
    api.patch<{ service_type: TaxServiceType }>(`${base}/service_types/${id}`, { service_type: input }).then((response) => response.service_type),

  /** The CSV dry run: checks every row and creates nothing (Tax admins only). */
  previewImport: (file: File, mode: TaxImportMode) => {
    const form = new FormData();
    form.append('file', file);
    form.append('import_mode', mode);
    return api.postForm<TaxImportSummary>(`${base}/client_imports/preview`, form);
  },
  runImport: (file: File, mode: TaxImportMode, skipInvalidRows: boolean) => {
    const form = new FormData();
    form.append('file', file);
    form.append('import_mode', mode);
    form.append('skip_invalid_rows', String(skipInvalidRows));
    return api.postForm<TaxImportSummary>(`${base}/client_imports`, form);
  },

  listConsents: (clientId: number, signal?: AbortSignal) =>
    api.get<{ consents: TaxConsent[] }>(`${clientPath(clientId)}/consents`, { per_page: 100 }, { signal })
      .then((response) => response.consents),
  getPayrollLink: (clientId: number, signal?: AbortSignal) =>
    api.get<{ payroll_link: TaxPayrollLink }>(`${clientPath(clientId)}/payroll_link`, undefined, { signal })
      .then((response) => response.payroll_link),
  linkPayrollCompany: (clientId: number, companyId: number) =>
    api.put<{ payroll_link: TaxPayrollLink }>(`${clientPath(clientId)}/payroll_link`, { company_id: companyId })
      .then((response) => response.payroll_link),
  unlinkPayrollCompany: (clientId: number) =>
    api.delete<{ payroll_link: TaxPayrollLink }>(`${clientPath(clientId)}/payroll_link`).then((response) => response.payroll_link),

  listClientReturns: (clientId: number, signal?: AbortSignal) =>
    api.get<{ returns: TaxReturnSummary[]; meta: { total: number } }>(`${base}/returns`, { tax_client_id: clientId, per_page: 100 }, { signal }),
};
