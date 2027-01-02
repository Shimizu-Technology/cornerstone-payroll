import api from '@/services/api';

// Tax Client Portal APIs (/api/v1/tax_portal). The server checks a verified
// second factor, refuses support (View-As) sessions, and answers a record the
// acting link can't see with the same 404 as a missing one. Every call names
// the acting profile link (link_id), so a reload or a second tab acts for the
// profile its URL names.

export type TaxPortalRelationship = 'self' | 'spouse' | 'parent' | 'authorized_representative' | 'business_owner';
export type TaxPortalAuthorizationBasis =
  | 'self' | 'joint_return_spouse' | 'form_2848_poa' | 'form_8821' | 'entity_officer' | 'sec_7216_disclosure_consent';
export type TaxPortalScanStatus = 'pending' | 'not_scanned' | 'clean' | 'infected' | 'error';
/** action_needed: only when there's something to do or the return is ready. */
export type TaxPortalNotificationPreference = 'email' | 'action_needed' | 'none';

/** View and download only: these links never upload, sign, revoke or change settings (TaxPortal::LinkPermissions). */
export const VIEW_ONLY_BASES: ReadonlySet<TaxPortalAuthorizationBasis> = new Set(['form_8821', 'sec_7216_disclosure_consent']);

export function isViewOnlyLink(link: Pick<TaxPortalLink, 'authorization_basis'>): boolean {
  return VIEW_ONLY_BASES.has(link.authorization_basis);
}

export interface TaxPortalLink {
  id: number;
  organization_id: number;
  organization_name: string;
  portal_host_label: string | null;
  portal_url: string | null;
  tax_client_id: number;
  relationship: TaxPortalRelationship;
  authorization_basis: TaxPortalAuthorizationBasis;
  notification_preference: TaxPortalNotificationPreference;
  accepted_at: string | null;
}

export interface TaxPortalContext {
  user: { id: number; email: string; name: string; role: string };
  organization: { id: number; name: string; portal_host_label: string | null; portal_url: string | null };
  active_link: TaxPortalLink;
  links: TaxPortalLink[];
}

export interface TaxPortalBranding {
  name: string;
  portal_host_label: string;
}

/** Where a return is, in four plain steps (TaxPortal::ReturnProgress). */
export interface TaxPortalStep {
  key: 'papers' | 'preparing' | 'signing' | 'done';
  /** not_needed: a signature nobody had to give. */
  state: 'complete' | 'current' | 'upcoming' | 'not_needed';
}

/** What the client owes, once the firm shares it. Null on a return means the firm hasn't. */
export type TaxPortalBill =
  | { status: 'waived' }
  | {
    status: 'due' | 'partially_paid' | 'paid';
    fee_cents: number;
    paid_cents: number;
    /** What credits took off the bill. */
    credit_cents: number;
    /** Money paid beyond the bill. */
    overpaid_cents: number;
    balance_cents: number;
    due_on: string | null;
    how_to_pay: string | null;
  };

/** Something the tax preparer asked for by name on a return. */
export interface TaxPortalDocumentRequest {
  id: number;
  label: string;
  category: string;
  note: string | null;
  needed_by: string | null;
  status: 'needed' | 'received';
  /** Sent back with the file, so one started before staff asked again can't answer the new ask. */
  ask_round: number;
  ask_again_reason: string | null;
  /** The last file sent for it couldn't be used. */
  file_problem: 'infected' | 'error' | null;
  received_at: string | null;
  on_paper: boolean;
  /** The file the client sent for it from here. */
  document_id: number | null;
}

/** What a sent file did for the request it named. */
export type TaxPortalRequestOutcome = 'received' | 'already_received' | 'asked_again' | 'not_needed';

export interface TaxPortalUploadResult {
  document: TaxPortalDocument;
  /** What happened to the request the file was for; its details are left out once staff no longer need it. */
  document_request?: { outcome: TaxPortalRequestOutcome; request: TaxPortalDocumentRequest | null };
}

/** A return, or a letter being answered, in the words its client reads (TaxPortal::ReturnPresenter). */
export interface TaxPortalReturn {
  id: number;
  /** "2026 tax return" */
  title: string;
  /** A letter from a tax agency, which has no return steps. */
  letter: boolean;
  headline: string;
  line: string;
  /** What the firm itself wrote about where the return is. */
  office_words: string | null;
  /** Something is needed from the client: a paper, a signature, a pickup or a payment. */
  action_needed: boolean;
  /** Closed, with nothing left for the client. */
  finished: boolean;
  steps: TaxPortalStep[] | null;
  documents_enabled: boolean;
  /** named: the papers are in document_requests. any: we need papers, but none by name. */
  papers_needed: 'named' | 'any' | null;
  document_requests: TaxPortalDocumentRequest[];
  bill: TaxPortalBill | null;
  /** What the bill is for, to follow "our fee for": "preparing your return". Null without a bill. */
  fee_for: string | null;
  /** On a letter's own page only: what it's about, who sent it and its date, as far as staff wrote them down. */
  letter_about?: string | null;
  /** On a return's own page only: how many others this person can open. */
  other_returns_count?: number;
}

export interface TaxPortalDocument {
  id: number;
  tax_return_id: number;
  category: string;
  filename: string;
  content_type: string;
  byte_size: number;
  scan_status: TaxPortalScanStatus;
  downloadable: boolean;
  upload_source: string;
  uploaded_by_you: boolean;
  created_at: string;
}

export interface TaxPortalPreferences {
  link_id: number;
  notification_preference: TaxPortalNotificationPreference;
  options: TaxPortalNotificationPreference[];
  editable: boolean;
  /** The firm's client emails aren't going out yet. Absent on older responses. */
  emails_on_hold?: boolean;
}

export type TaxPortalConsentStatus = 'active' | 'expired' | 'revoked';

export interface TaxPortalConsent {
  id: number;
  consent_kind: 'use' | 'disclosure';
  purpose_key: string;
  tax_year: number | null;
  tax_return_id: number | null;
  recipient_name: string | null;
  disclosure_version: string;
  disclosure_text_sha256: string;
  signature_method: 'staff_offline' | 'portal_esign';
  signer_name: string;
  signed_by_you: boolean;
  granted_at: string;
  expires_at: string;
  copy_delivered_at: string;
  copy_delivery_channel: string;
  status: TaxPortalConsentStatus;
  revoked_at: string | null;
  can_sign: boolean;
  can_revoke: boolean;
  /** Detail only: the verbatim signed text while its SHA-256 still matches. */
  disclosure_text?: string | null;
  disclosure_text_verified?: boolean;
  signed_document_id?: number | null;
}

export interface TaxPortalConsentForm {
  id: string;
  purpose_key: string;
  consent_kind: 'use' | 'disclosure';
  title: string;
  disclosure_version: string;
  template_sha256: string;
  default_expiry_days: number | null;
  /** client: the whole profile; year: one tax year; client_or_year: either. */
  scope: 'client' | 'year' | 'client_or_year';
  recipient_required: boolean;
  /** The firm's full consent text, verbatim, with sample signature details. */
  preview_text: string | null;
  can_sign: boolean;
}

export interface TaxPortalAccountLink {
  id: number;
  relationship: TaxPortalRelationship;
  /** Can be empty on the taxpayer's own link. */
  authorization_basis: TaxPortalAuthorizationBasis | null;
  status: 'invited' | 'active' | 'revoked';
  /** Where it stands now. An active link whose consent ended, or whose login is off, is ended: that person can't open these taxes. */
  access?: 'now' | 'waiting' | 'expired' | 'ended';
  /** Masked: first and last letter of the name, then the domain. */
  email: string | null;
  current: boolean;
  invited_at: string;
  invite_expires_at: string | null;
  accepted_at: string | null;
  revoked_at: string | null;
  can_revoke: boolean;
}

/** How the person a client shares with is related to them. */
export const TAX_PORTAL_SHARE_RELATIONSHIPS = {
  spouse: 'Husband or wife', child: 'Son or daughter', parent: 'Mother or father', relative: 'Another relative', friend: 'Friend',
  advisor: 'Accountant or adviser', business_owner: 'Business partner or owner', other: 'Someone else',
} as const;
export type TaxPortalShareRelationship = keyof typeof TAX_PORTAL_SHARE_RELATIONSHIPS;

/** Someone the client signed to share with. The firm sends the invitation. */
export interface TaxPortalShareRequestStatus {
  id: number;
  person_name: string;
  email: string;
  relationship: TaxPortalShareRelationship;
  status: 'waiting' | 'dismissed' | 'invited';
  consent_id: number;
  requested_at: string;
}

export interface TaxPortalConsentSignInput {
  typed_signature_name: string;
  affirmative_consent: true;
  disclosure_version: string;
  template_sha256: string;
  tax_year?: number;
  recipient_name?: string;
  /** Only when letting someone see the profile: where to invite them. Kept beside the signed form, never in its text. */
  recipient_email?: string;
  recipient_relationship?: TaxPortalShareRelationship;
}

export interface TaxPortalDownloadLink {
  url: string;
  disposition: 'attachment' | 'inline';
  expires_in: number;
  expires_at: string;
}

/** Upload limit per file (TaxReturnDocument::MAX_BYTES). */
export const TAX_PORTAL_UPLOAD_MAX_BYTES = 50 * 1024 * 1024;

/** Categories a client may choose (the server refuses draft and final returns from the portal). */
export const TAX_PORTAL_UPLOAD_CATEGORIES = ['w2', '1099_int', '1099_div', '1099', 'id', 'prior_return', 'tax_notice', 'organizer', 'supporting_statement', 'other'] as const;

/**
 * The return, once its answer is one these pages can show. While a new version
 * goes out, an older server can still answer with the words it used to send;
 * the pages then say it couldn't be loaded and offer to try again.
 */
function readable(value: TaxPortalReturn): TaxPortalReturn {
  if (typeof value?.headline !== 'string' || typeof value.line !== 'string' || !Array.isArray(value.document_requests)) {
    throw new Error('This return came back in a form this page can’t show.');
  }
  return value;
}

const link = (linkId: number | null | undefined) => (linkId ? { link_id: linkId } : undefined);

export const taxPortalApi = {
  /** Public: the firm's name for this portal host, without signing in. Null when the host isn't an open portal. */
  branding: (host: string, signal?: AbortSignal): Promise<TaxPortalBranding | null> => api.getTaxPortalBranding(host, signal),
  context: (linkId: number | null, signal?: AbortSignal) =>
    api.get<TaxPortalContext>('/tax_portal/context', link(linkId), { signal, notifyMfa: false }),
  returns: (linkId: number, signal?: AbortSignal) =>
    api.get<{ returns: TaxPortalReturn[] }>('/tax_portal/returns', link(linkId), { signal }).then((response) => response.returns.map(readable)),
  getReturn: (linkId: number, id: number, signal?: AbortSignal) =>
    api.get<{ return: TaxPortalReturn }>(`/tax_portal/returns/${id}`, link(linkId), { signal }).then((response) => readable(response.return)),
  documents: (linkId: number, returnId: number, signal?: AbortSignal) =>
    api.get<{ documents: TaxPortalDocument[]; meta: { truncated: boolean } }>(`/tax_portal/returns/${returnId}/documents`, link(linkId), { signal }),
  upload: (linkId: number, returnId: number, input: {
    file: File; category: string; description?: string; request?: Pick<TaxPortalDocumentRequest, 'id' | 'ask_round'>;
  }) => {
    const form = new FormData();
    form.append('link_id', String(linkId));
    form.append('file', input.file);
    form.append('category', input.category);
    if (input.description) form.append('description', input.description);
    if (input.request) {
      form.append('document_request_id', String(input.request.id));
      form.append('ask_round', String(input.request.ask_round));
    }
    return api.postForm<TaxPortalUploadResult>(`/tax_portal/returns/${returnId}/documents`, form, { companyId: null });
  },
  downloadLink: (linkId: number, returnId: number, id: number, disposition: 'attachment' | 'inline' = 'attachment') =>
    api.get<TaxPortalDownloadLink>(`/tax_portal/returns/${returnId}/documents/${id}/download`, { link_id: linkId, disposition }),
  preferences: (linkId: number, signal?: AbortSignal) =>
    api.get<{ preferences: TaxPortalPreferences }>('/tax_portal/preferences', link(linkId), { signal }).then((response) => response.preferences),
  updatePreferences: (linkId: number, notification_preference: TaxPortalNotificationPreference) =>
    api.patch<{ preferences: TaxPortalPreferences }>('/tax_portal/preferences', { link_id: linkId, notification_preference })
      .then((response) => response.preferences),
  consents: (linkId: number, signal?: AbortSignal) =>
    api.get<{ consents: TaxPortalConsent[]; consent_forms: TaxPortalConsentForm[] }>('/tax_portal/consents', link(linkId), { signal }),
  consent: (linkId: number, id: number, signal?: AbortSignal) =>
    api.get<{ consent: TaxPortalConsent }>(`/tax_portal/consents/${id}`, link(linkId), { signal }).then((response) => response.consent),
  signConsent: (linkId: number, formId: string, input: TaxPortalConsentSignInput) =>
    api.post<{ consent: TaxPortalConsent }>(`/tax_portal/consents/${encodeURIComponent(formId)}/sign`, { link_id: linkId, ...input })
      .then((response) => response.consent),
  revokeConsent: (linkId: number, id: number, reason?: string) =>
    api.post<{ consent: TaxPortalConsent; revoked_link_ids: number[] }>(`/tax_portal/consents/${id}/revoke`, { link_id: linkId, ...(reason ? { reason } : {}) }),
  /** A portal-signed consent comes back as a text file; a staff consent's signed copy as a short-lived link. */
  downloadConsent: async (linkId: number, id: number): Promise<{ file: Blob; filename: string } | { url: string }> => {
    const { blob, filename } = await api.getBlobWithParams(`/tax_portal/consents/${id}/download`, { link_id: linkId }, { companyId: null });
    if (blob.type.includes('json')) {
      const body = JSON.parse(await blob.text()) as Partial<TaxPortalDownloadLink>;
      if (typeof body.url === 'string') return { url: body.url };
    }
    return { file: blob, filename: filename || `section-7216-consent-${id}.txt` };
  },
  accountLinks: (linkId: number, signal?: AbortSignal) =>
    api.get<{ can_manage_links: boolean; links: TaxPortalAccountLink[]; share_requests?: TaxPortalShareRequestStatus[] }>('/tax_portal/account_links', link(linkId), { signal }),
  revokeAccountLink: (linkId: number, id: number, reason?: string) =>
    api.post<{ link: TaxPortalAccountLink }>(`/tax_portal/account_links/${id}/revoke`, { link_id: linkId, ...(reason ? { reason } : {}) })
      .then((response) => response.link),
  redeemInvite: (token: string) =>
    api.post<Record<string, unknown>>('/tax_portal/invitations/redeem', { token }),
};
