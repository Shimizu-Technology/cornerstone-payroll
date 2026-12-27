import api, { ApiError } from '@/services/api';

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
  /** What the form opened with. If someone else saved since, the server answers 409 with `current`. */
  expected: { support_phone: string | null; support_email: string | null };
}

/** The 409 body when someone else saved since the form opened. */
export function changedFirmSupportContact(error: unknown): FirmSupportContactSettings | null {
  if (!(error instanceof ApiError) || error.status !== 409) return null;
  const body = error.data as { code?: unknown; current?: unknown } | undefined;
  if (body?.code !== 'support_contact_changed' || !body.current || typeof body.current !== 'object') return null;
  return body.current as FirmSupportContactSettings;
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
