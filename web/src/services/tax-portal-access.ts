import api from '@/services/api';
import type { TaxPortalAuthorizationBasis, TaxPortalNotificationPreference, TaxPortalRelationship, TaxPortalShareRelationship } from '@/services/tax-portal';

// Staff Portal Access (/api/v1/tax_practice/clients/:id/portal_access, #985):
// Tax admins only. An invitation's raw link comes back once, in the create
// response; the server keeps only its digest.

export interface StaffPortalLink {
  id: number;
  tax_client_id: number;
  relationship: TaxPortalRelationship;
  authorization_basis: TaxPortalAuthorizationBasis;
  status: 'invited' | 'active' | 'revoked';
  invited_email: string | null;
  notification_preference: TaxPortalNotificationPreference;
  authority_document_id: number | null;
  tax_return_consent_id: number | null;
  authorization_notes: string | null;
  user_id: number | null;
  invited_by_id: number | null;
  invited_at: string;
  invite_expires_at: string | null;
  invite_expired: boolean;
  accepted_at: string | null;
  revoked_at: string | null;
  revoked_by_id: number | null;
  revocation_reason: string | null;
}

/**
 * The firm's Tax client-portal email hold (#1313). While held, the portal
 * emails no client; an invitation is only the link staff send themselves.
 */
export interface TaxPortalEmailHold {
  held: boolean;
  released: boolean;
  reason: 'env_unset' | 'invalid_configuration' | 'missing_organization' | 'organization_not_released' | 'released';
}

export interface StaffPortalAccess {
  links: StaffPortalLink[];
  email_hold: TaxPortalEmailHold;
}

export interface StaffPortalInvitationInput {
  relationship: TaxPortalRelationship;
  invited_email: string;
  authorization_basis?: TaxPortalAuthorizationBasis;
  authority_document_id?: number;
  tax_return_consent_id?: number;
  authorization_notes?: string;
  expires_in_days?: number;
}

export interface StaffPortalInvitation {
  link: StaffPortalLink;
  invite_token: string;
  /** Null when the firm's portal address isn't set up. */
  invite_url: string | null;
  email_hold: TaxPortalEmailHold;
  /**
   * Whether the portal is emailing the invitation (in the background, like
   * bulk invites), or why not. Absent on older responses.
   */
  email?: { status: 'queued'; batch_id: number } | { status: 'not_sent'; code: string };
}

/** A client's signed request, from the portal, that the firm invite someone to see their profile. */
export interface TaxPortalShareRequest {
  id: number;
  tax_client_id: number;
  client_name: string;
  person_name: string;
  /** Tax admins only: they send the invitation. */
  email: string | null;
  relationship: TaxPortalShareRelationship;
  /** The portal relationship the invitation starts with. */
  link_relationship: TaxPortalRelationship;
  tax_return_consent_id: number;
  tax_year: number | null;
  consent_expires_at: string;
  requested_at: string;
}

const accessPath = (clientId: number) => `/tax_practice/clients/${clientId}/portal_access`;

export const taxPortalAccessApi = {
  list: (clientId: number, signal?: AbortSignal) =>
    api.get<StaffPortalAccess>(accessPath(clientId), undefined, { signal }),
  invite: (clientId: number, invitation: StaffPortalInvitationInput) =>
    api.post<StaffPortalInvitation>(`${accessPath(clientId)}/invitations`, { invitation }),
  revoke: (clientId: number, linkId: number, reason?: string) =>
    api.post<{ link: StaffPortalLink }>(`${accessPath(clientId)}/${linkId}/revoke`, reason ? { reason } : undefined)
      .then((response) => response.link),
  /** Requests still waiting for an invitation: the whole practice's, or one client's. */
  shareRequests: (clientId?: number, signal?: AbortSignal) =>
    api.get<{ share_requests: TaxPortalShareRequest[]; can_invite: boolean }>('/tax_practice/portal_share_requests', { client_id: clientId }, { signal }),
  /** Closes a request without inviting anyone. The client's signed form stays. */
  dismissShareRequest: (id: number) =>
    api.post<{ share_request: { id: number; status: string } }>(`/tax_practice/portal_share_requests/${id}/dismiss`),
};
