import { formatDate, shortDate } from '@/lib/display-date';
import { formatCents, guamToday } from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import type {
  TaxPortalAccountLink, TaxPortalAuthorizationBasis, TaxPortalBill, TaxPortalConsent, TaxPortalLink, TaxPortalRelationship,
  TaxPortalDocumentRequest, TaxPortalRequestOutcome, TaxPortalScanStatus, TaxPortalUploadResult,
} from '@/services/tax-portal';

// Plain-word labels and paths for the Tax Client Portal (#990). The acting
// profile rides in the URL (?profile=<link id>) so back, reload and a shared
// tab all act for the same taxpayer profile.

export const PORTAL_RETURNS_PATH = '/returns';
export const PORTAL_CONSENTS_PATH = '/consents';
/** The permission to let someone else see their taxes, read and signed on its own page. */
export const PORTAL_SHARE_PATH = `${PORTAL_CONSENTS_PATH}/sign/portal_third_party_access`;
export const PORTAL_SETTINGS_PATH = '/settings';
export const PORTAL_SIGN_IN_PATH = '/sign-in';
export const PORTAL_INVITE_PATH = '/invite';
export const PROFILE_PARAM = 'profile';
/** Asks for the whole list: /returns alone opens the one return that is still open. */
export const ALL_RETURNS = { all: '1' };

export const RELATIONSHIP_LABELS: Record<TaxPortalRelationship, string> = {
  self: 'You',
  spouse: 'Spouse',
  parent: 'Parent',
  authorized_representative: 'Authorized representative',
  business_owner: 'Business owner',
};

/** What a profile is, from the signed-in person's side. */
export const PROFILE_LABELS: Record<TaxPortalRelationship, string> = {
  self: 'Your own taxes',
  spouse: 'Your spouse’s taxes',
  parent: 'Your parent’s taxes',
  authorized_representative: 'Someone you represent',
  business_owner: 'Your business',
};

export const BASIS_LABELS: Record<TaxPortalAuthorizationBasis, string> = {
  self: 'The taxpayer',
  joint_return_spouse: 'Spouse on a joint return',
  form_2848_poa: 'Power of attorney (Form 2848)',
  form_8821: 'Tax information authorization (Form 8821)',
  entity_officer: 'Officer of the business',
  sec_7216_disclosure_consent: 'Taxpayer’s signed consent to share',
};

export const LINK_STATUS_LABELS: Record<TaxPortalAccountLink['status'], { label: string; variant: 'success' | 'warning' | 'default' }> = {
  active: { label: 'Active', variant: 'success' },
  invited: { label: 'Invited', variant: 'warning' },
  revoked: { label: 'Access ended', variant: 'default' },
};

export const CONSENT_STATUS: Record<TaxPortalConsent['status'], { label: string; variant: 'success' | 'warning' | 'default' }> = {
  active: { label: 'Active', variant: 'success' },
  expired: { label: 'Expired', variant: 'warning' },
  revoked: { label: 'Revoked', variant: 'default' },
};

/** What to say about a file that can't be opened (yet), and what the client can do about it. */
export const PORTAL_FILE_STATUS: Record<Exclude<TaxPortalScanStatus, 'clean'>, { what: string; next?: string }> = {
  pending: { what: 'We’re checking this file for viruses. It usually takes about a minute.' },
  not_scanned: { what: 'We’re checking this file for viruses. You can open it after that.' },
  infected: { what: 'This file has a virus, so nobody can open it.', next: 'Please send a clean copy.' },
  error: { what: 'We couldn’t check this file, so it can’t be opened.', next: 'Please send it again.' },
};

export const PORTAL_CATEGORY_LABELS: Record<string, string> = {
  w2: 'W-2', '1099_int': '1099-INT (interest)', '1099_div': '1099-DIV (dividends)', '1099': 'Other 1099', id: 'Photo ID', prior_return: 'Last year’s return', draft_return: 'Draft return',
  final_return: 'Final return', tax_notice: 'Letter from a tax agency', organizer: 'Tax organizer',
  supporting_statement: 'Supporting statement', other: 'Other',
};

export const CONSENT_PURPOSE_LABELS: Record<string, { title: string; detail: string }> = {
  payroll_entity_link: {
    title: 'Use your tax information for payroll services',
    detail: 'Lets your tax preparer use your business’s tax information to set up and run its payroll.',
  },
  portal_third_party_access: {
    title: 'Share your tax information with someone you choose',
    detail: 'Lets a person you name see your returns and documents in this portal.',
  },
  advisory_cross_service: {
    title: 'Use your tax information for other services',
    detail: 'Lets your tax preparer use your tax information for advice beyond preparing your return.',
  },
  third_party_disclosure: {
    title: 'Share your tax information with another party',
    detail: 'Lets your tax preparer give your tax information to the party named in the consent.',
  },
};

export function consentTitle(purposeKey: string): string {
  return CONSENT_PURPOSE_LABELS[purposeKey]?.title ?? 'Consent about your tax information';
}

export function parseProfileId(value: string | null): number | null {
  if (!value || !/^[1-9]\d{0,17}$/.test(value)) return null;
  const id = Number(value);
  return Number.isSafeInteger(id) ? id : null;
}

/** A portal path that keeps the acting profile, with any extra query values. */
export function portalPath(path: string, profileId: number | null, extra: Record<string, string> = {}): string {
  const params = new URLSearchParams(extra);
  if (profileId) params.set(PROFILE_PARAM, String(profileId));
  const query = params.toString();
  return query ? `${path}?${query}` : path;
}

/** One line per profile, numbered when two look the same, so the switcher never shows a duplicate. */
export function profileLabels(links: Pick<TaxPortalLink, 'id' | 'relationship'>[]): Map<number, string> {
  const counts = new Map<string, number>();
  for (const link of links) counts.set(link.relationship, (counts.get(link.relationship) ?? 0) + 1);
  const seen = new Map<string, number>();
  return new Map(links.map((link) => {
    const base = PROFILE_LABELS[link.relationship] ?? 'Tax profile';
    if ((counts.get(link.relationship) ?? 0) < 2) return [link.id, base];
    const position = (seen.get(link.relationship) ?? 0) + 1;
    seen.set(link.relationship, position);
    return [link.id, `${base} (${position})`];
  }));
}

/**
 * What the portal's upload accepts (ClientDocumentFileValidator::TYPES). The
 * picture types are spelled out so a phone offers its camera beside its files,
 * and an iPhone hands over a JPEG instead of a HEIC, which the server refuses.
 */
export const PORTAL_UPLOAD_ACCEPT = 'image/jpeg,image/png,image/webp,.pdf,.png,.jpg,.jpeg,.webp,.txt,.csv,.doc,.docx,.xls,.xlsx';

/** The bases a relationship can have for a client (TaxPortal::StaffPortalAccessService). */
export function basisChoices(
  relationship: TaxPortalRelationship,
  client: { client_type: 'individual' | 'business'; filing_status: string | null },
): TaxPortalAuthorizationBasis[] {
  if (relationship === 'self') return [];
  const choices: TaxPortalAuthorizationBasis[] = [];
  if (relationship === 'spouse' && client.client_type === 'individual' && client.filing_status === 'married_filing_jointly') choices.push('joint_return_spouse');
  if ((relationship === 'business_owner' || relationship === 'authorized_representative') && client.client_type === 'business') choices.push('entity_officer');
  return [...choices, 'form_2848_poa', 'form_8821', 'sec_7216_disclosure_consent'];
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} bytes`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

/**
 * The bill in a few words for the returns list, or undefined when there is nothing to say.
 * It names the firm, so its fee isn't read as tax owed to the government.
 */
export function billLine(bill: TaxPortalBill | null | undefined, firmName: string): string | undefined {
  if (!bill) return undefined;
  if (bill.status === 'waived') return 'Nothing owed';
  if (bill.balance_cents > 0) return `You owe ${firmName} ${formatCents(bill.balance_cents)}`;
  return 'Paid in full';
}

/** The server's code for a refused portal request, if it gave one. */
export function portalApiCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError) || !error.data || typeof error.data !== 'object') return undefined;
  const code = (error.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : undefined;
}

const isThisYear = (day: string) => day.slice(0, 4) === guamToday().slice(0, 4);

/** "Mar 10", with its year whenever that isn't this year in Guam, so an overdue day never reads as one to come. */
export function plainDay(day: string): string {
  return isThisYear(day) ? shortDate(day) : formatDate(day);
}

/** When something happened, on Guam's calendar: "Feb 18", with its year when that isn't this one. */
export function plainMoment(timestamp: string): string {
  return formatGuamDate(timestamp, isThisYear(guamToday(new Date(timestamp))) ? { year: undefined } : undefined);
}

/** What the file did for the paper it was sent for, when that isn't simply "we got it". */
const OUTCOME_TEXT: Record<Exclude<TaxPortalRequestOutcome, 'received'>, (label: string) => string> = {
  already_received: (label) => `Your file was sent. We already had “${label}”, so now we have both.`,
  asked_again: (label) => `Your file was sent, but we asked for “${label}” again while you were sending it. Check what we need now.`,
  not_needed: (label) => `Your file was sent. We don’t need “${label}” any more, so there’s nothing else to do for it.`,
};

/** What a sent file came to: whose file it was, the paper it was for, and whether that is now in. */
export interface SentNews { documentId: number; requestId?: number; tone: 'success' | 'warning'; text: string }

/** What to tell the client once a file is in. `request` is what they sent it for, if we asked for it by name. */
export function sentNews(result: TaxPortalUploadResult, request?: Pick<TaxPortalDocumentRequest, 'id' | 'label'>): SentNews {
  const outcome = result.document_request?.outcome;
  const about = { documentId: result.document.id, requestId: request?.id };
  if (outcome && outcome !== 'received') return { ...about, tone: 'warning', text: OUTCOME_TEXT[outcome](request?.label ?? '') };
  return { ...about, tone: 'success', text: `Thanks, we got “${(outcome && request?.label) || result.document.filename}”. If there’s a problem with the file, it will say so here.` };
}
