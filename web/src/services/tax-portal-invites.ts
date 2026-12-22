import api from '@/services/api';

// Portal invites at scale (/api/v1/tax_practice/portal_invite_batches): Tax
// admins invite many clients at once; a background job sends them and the
// page follows its progress. Responses never carry an email or a token.

export type TaxPortalStatus = 'not_invited' | 'invited' | 'expired' | 'joined';

/** One client's portal status, as the Clients list shows it. */
export interface TaxClientPortalSummary {
  status: TaxPortalStatus;
  invited_at: string | null;
  invite_expires_at: string | null;
  joined_at: string | null;
}

export type PortalInviteOutcome = 'sent' | 'skipped' | 'failed';

export type PortalInviteReason =
  | 'no_email' | 'has_access' | 'invite_pending' | 'already_sent' | 'archived' | 'internal' | 'not_found'
  | 'invite_refused' | 'email_held' | 'email_skipped' | 'email_failed' | 'email_rate_limited' | 'stopped' | 'error'
  | 'link_changed';

export interface PortalInviteBatch {
  id: number;
  kind: 'bulk' | 'single';
  state: 'running' | 'finished' | 'stopped';
  total: number;
  done: number;
  sent: number;
  skipped: number;
  failed: number;
  reasons: Partial<Record<PortalInviteReason, number>>;
  resend_pending: boolean;
  started_at: string;
  finished_at: string | null;
  stopped_reason: string | null;
  started_by: string;
}

export interface PortalInviteResult {
  tax_client_id: number;
  display_name: string;
  outcome: PortalInviteOutcome;
  reason?: PortalInviteReason;
  template?: 'new' | 'carried_over';
  at: string;
}

export interface PortalInviteReadiness {
  ready: boolean;
  code?: string;
  message?: string;
}

export interface PortalInvitePreview {
  total: number;
  ready: number;
  no_email: number;
  has_access: number;
  invite_pending: number;
  archived: number;
  internal: number;
  not_found: number;
}

export interface PortalInviteFilter {
  q?: string;
  client_type?: 'individual' | 'business';
  portal_status?: TaxPortalStatus;
}

/** Either the chosen clients, or everyone matching the list's filters. */
export type PortalInviteSelection =
  | { tax_client_ids: number[]; resend_pending?: boolean }
  | { filter: PortalInviteFilter; resend_pending?: boolean };

const base = '/tax_practice/portal_invite_batches';

export const portalInvitesApi = {
  preview: (selection: PortalInviteSelection, signal?: AbortSignal) =>
    api.post<{ preview: PortalInvitePreview; readiness: PortalInviteReadiness }>(`${base}/preview`, selection, { signal }),
  start: (selection: PortalInviteSelection, requestKey: string) =>
    api.post<{ batch: PortalInviteBatch }>(base, { ...selection, request_key: requestKey }).then((response) => response.batch),
  latest: (signal?: AbortSignal) =>
    api.get<{ batch: PortalInviteBatch | null; readiness: PortalInviteReadiness }>(`${base}/latest`, undefined, { signal }),
  show: (id: number, params: { outcome?: PortalInviteOutcome; page?: number } = {}, signal?: AbortSignal) =>
    api.get<{ batch: PortalInviteBatch; results: PortalInviteResult[]; meta: { page: number; per_page: number; total: number } }>(
      `${base}/${id}`, { outcome: params.outcome, page: params.page }, { signal }),
};
