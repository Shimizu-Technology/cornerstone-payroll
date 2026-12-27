import api from '@/services/api';

// Who a firm's clients call or write to with a question (piece 2e).

/** What a client reads, for the company they have open: always that company's own firm. */
export interface FirmContact {
  firm_name: string;
  company_name: string;
  support_phone: string | null;
  support_email: string | null;
}

/** What the firm's own owner or organization admin reads and changes in settings. */
export interface FirmSupportContactSettings {
  organization_id: number;
  organization_name: string;
  support_phone: string | null;
  support_email: string | null;
}

export interface FirmSupportContactChange {
  support_phone: string | null;
  support_email: string | null;
}

const settingsPath = (organizationId: number) => `/admin/organizations/${organizationId}/support_contact`;

export const firmContactApi = {
  get: (companyId: number, signal?: AbortSignal) =>
    api.get<FirmContact>('/client/firm_contact', undefined, { companyId, signal }),
};

export const firmSupportContactApi = {
  get: (organizationId: number, signal?: AbortSignal) =>
    api.get<FirmSupportContactSettings>(settingsPath(organizationId), undefined, { signal }),
  update: (organizationId: number, change: FirmSupportContactChange) =>
    api.patch<FirmSupportContactSettings>(settingsPath(organizationId), change,
      { headers: { 'X-Organization-Id': String(organizationId) } }),
};
