import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Copy, MailPlus, UserX } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { basisChoices, BASIS_LABELS, RELATIONSHIP_LABELS } from '@/lib/tax-portal';
import { errorCode, taxClientPath, validationMessage } from '@/lib/tax-practice';
import { safeExternalUrl } from '@/lib/safe-url';
import { formatGuamDate } from '@/lib/utils';
import type { TaxClientDetail, TaxConsent } from '@/services/tax-practice';
import { taxPracticeApi } from '@/services/tax-practice';
import {
  taxPortalAccessApi, type StaffPortalInvitation, type StaffPortalInvitationInput, type StaffPortalLink, type TaxPortalEmailHold,
  type TaxPortalShareRequest,
} from '@/services/tax-portal-access';
import { portalInvitesApi } from '@/services/tax-portal-invites';
import { TAX_PORTAL_SHARE_RELATIONSHIPS, type TaxPortalAuthorizationBasis, type TaxPortalRelationship } from '@/services/tax-portal';
import { ConfirmDialog, TaxDialog } from './TaxFormParts';
import { loadEvidence, type EvidenceOption } from './vaultDocuments';

// Staff Portal Access (#990): who can open this client in the firm's tax
// portal, invitations, and ending access. Tax admins only; the server checks
// every rule again.

const RELATIONSHIPS: TaxPortalRelationship[] = ['self', 'spouse', 'parent', 'authorized_representative', 'business_owner'];
const DOCUMENT_BASES = new Set<TaxPortalAuthorizationBasis>(['form_2848_poa', 'form_8821', 'entity_officer']);
const EXPIRY_CHOICES = [7, 14, 30];

const STAFF_RELATIONSHIP_LABELS: Record<TaxPortalRelationship, string> = {
  ...RELATIONSHIP_LABELS,
  self: 'The taxpayer',
};

function statusBadge(link: StaffPortalLink): ReactElement {
  if (link.status === 'active') return <Badge variant="success">Active</Badge>;
  if (link.status === 'revoked') return <Badge>Access ended</Badge>;
  return link.invite_expired ? <Badge variant="warning">Invitation expired</Badge> : <Badge variant="info">Invited</Badge>;
}

function inviteProblem(error: unknown): string {
  switch (errorCode(error)) {
    case 'tax_portal_disabled': return 'The tax portal is off for your firm, so no invitation was sent. An organization admin can turn it on in Tax Practice setup.';
    case 'portal_self_link_exists': return 'This client already has an active taxpayer link. End it first to invite someone else as the taxpayer.';
    case 'portal_invite_pending': return 'An invitation to this email is still waiting. End it first to send a new one.';
    case 'portal_self_invite_pending': return 'This client’s invitation to another email is still waiting. End it first to send a new one.';
    case 'authority_document_required': return 'Choose the signed authority document from this client’s documents.';
    case 'authority_document_invalid': return 'That document can’t be used. Choose a clean file from this client’s documents.';
    case 'authorization_consent_required': return 'Choose the client’s active signed consent to share access.';
    case 'tax_client_archived': return 'This client is archived. Make them active before inviting anyone.';
    default: return `${validationMessage(error, 'The invitation couldn’t be sent.')} Nothing was sent.`;
  }
}

interface InviteForm {
  relationship: TaxPortalRelationship;
  email: string;
  basis: TaxPortalAuthorizationBasis | '';
  documentId: string;
  consentId: string;
  notes: string;
  expiresInDays: string;
}

const EMPTY_FORM: InviteForm = { relationship: 'self', email: '', basis: '', documentId: '', consentId: '', notes: '', expiresInDays: '' };

/** The invitation a client's signed request already answers: who, their email, and the consent that allows it. */
function formFromRequest(request: TaxPortalShareRequest): InviteForm {
  return {
    ...EMPTY_FORM, relationship: request.link_relationship, email: request.email ?? '', basis: 'sec_7216_disclosure_consent',
    consentId: String(request.tax_return_consent_id),
  };
}

/** What the invited person will see, from the consent that allows it. The server holds them to the same. */
function consentReach({ tax_return_id: returnId, tax_year: year }: { tax_return_id?: number | null; tax_year: number | null }, client: TaxClientDetail): string {
  if (returnId) return 'Only the one return this consent names';
  return year ? `Only the ${year} return` : `All of ${client.display_name}’s returns`;
}

function InviteDialog({ open, client, request, requests, onClose, onInvited }: {
  open: boolean;
  client: TaxClientDetail;
  /** Start from this signed request; without one the form starts empty. */
  request: TaxPortalShareRequest | null;
  /** The client's open requests. A consent one of them signed goes only to the address it names. */
  requests: TaxPortalShareRequest[];
  onClose: () => void;
  onInvited: (invitation: StaffPortalInvitation) => void;
}): ReactElement {
  const [form, setForm] = useState<InviteForm>(EMPTY_FORM);
  const [documents, setDocuments] = useState<EvidenceOption[]>();
  const [consents, setConsents] = useState<TaxConsent[]>();
  const [errors, setErrors] = useState<Partial<Record<keyof InviteForm, string>>>({});
  const [problem, setProblem] = useState<string>();
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    if (!open) return undefined;
    setForm(request ? formFromRequest(request) : EMPTY_FORM);
    setErrors({});
    setProblem(undefined);
    const controller = new AbortController();
    loadEvidence(client.id, controller.signal).then(setDocuments).catch(() => { if (!controller.signal.aborted) setDocuments([]); });
    taxPracticeApi.listConsents(client.id, controller.signal)
      .then((list) => setConsents(list.filter((consent) => consent.purpose_key === 'portal_third_party_access' && consent.consent_kind === 'disclosure' && consent.status === 'active')))
      .catch(() => { if (!controller.signal.aborted) setConsents([]); });
    return () => controller.abort();
  }, [open, client.id, request]);

  const choices = basisChoices(form.relationship, client);
  const needsDocument = form.basis !== '' && DOCUMENT_BASES.has(form.basis);
  const needsConsent = form.basis === 'sec_7216_disclosure_consent';
  const consent = needsConsent ? consents?.find((item) => String(item.id) === form.consentId) : undefined;
  const asked = needsConsent ? requests.find((item) => item.email && String(item.tax_return_consent_id) === form.consentId) : undefined;
  const reach = consent ?? asked;
  const email = asked?.email ?? form.email.trim();
  const set = <K extends keyof InviteForm>(key: K, value: InviteForm[K]) => setForm((current) => ({ ...current, [key]: value }));

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (busy) return;
    const nextErrors: Partial<Record<keyof InviteForm, string>> = {};
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) nextErrors.email = 'Enter the email address the invitation goes to.';
    if (form.relationship !== 'self' && !form.basis) nextErrors.basis = 'Choose why this person is allowed access.';
    if (needsDocument && !form.documentId) nextErrors.documentId = 'Choose the signed authority document.';
    if (needsConsent && !form.consentId) nextErrors.consentId = 'Choose the client’s signed consent to share access.';
    setErrors(nextErrors);
    if (Object.keys(nextErrors).length > 0) return;

    const input: StaffPortalInvitationInput = {
      relationship: form.relationship,
      invited_email: email,
      ...(form.relationship !== 'self' && form.basis ? { authorization_basis: form.basis } : {}),
      ...(form.documentId ? { authority_document_id: Number(form.documentId) } : {}),
      ...(needsConsent && form.consentId ? { tax_return_consent_id: Number(form.consentId) } : {}),
      ...(form.notes.trim() ? { authorization_notes: form.notes.trim() } : {}),
      ...(form.expiresInDays ? { expires_in_days: Number(form.expiresInDays) } : {}),
    };
    setBusy(true);
    setProblem(undefined);
    try {
      onInvited(await taxPortalAccessApi.invite(client.id, input));
    } catch (error) {
      setProblem(inviteProblem(error));
    } finally {
      setBusy(false);
    }
  };

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title="Invite to the tax portal"
      description={`The person gets a single-use link to see ${client.display_name}’s returns and papers that you’ve shared.`}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="portal-invite-form" loading={busy}>Create invitation</Button>
      </>}
    >
      <form id="portal-invite-form" noValidate onSubmit={(event) => { void submit(event); }} className="space-y-4">
        {request && (
          <Alert tone="info">
            Filled in from the form {client.display_name} signed on {formatGuamDate(request.requested_at)} to share with <strong className="font-semibold">{request.person_name}</strong>
            {' '}({TAX_PORTAL_SHARE_RELATIONSHIPS[request.relationship]?.toLowerCase() ?? 'someone they know'}). Check it, then create the invitation.
          </Alert>
        )}
        <Select
          label="Who is this?"
          value={form.relationship}
          onChange={(event) => setForm((current) => ({ ...current, relationship: event.target.value as TaxPortalRelationship, basis: '', documentId: '', consentId: '' }))}
        >
          {RELATIONSHIPS.map((value) => <option key={value} value={value}>{STAFF_RELATIONSHIP_LABELS[value]}</option>)}
        </Select>
        {asked ? (
          <div className="space-y-1">
            <p className={FIELD_LABEL}>Their email</p>
            <p className="break-words font-semibold text-neutral-950 [overflow-wrap:anywhere]">{asked.email}</p>
            <p className="text-sm text-neutral-600">{client.display_name} gave this address. To invite a different one, take back their consent under Consents, then ask them to sign the form again with the new address.</p>
          </div>
        ) : (
          <Input label="Their email" type="email" autoComplete="off" value={form.email} error={errors.email} onChange={(event) => set('email', event.target.value)} />
        )}
        {form.relationship !== 'self' && (
          <>
            <Select label="Why are they allowed access?" value={form.basis} error={errors.basis} onChange={(event) => setForm((current) => ({ ...current, basis: event.target.value as TaxPortalAuthorizationBasis, documentId: '', consentId: '' }))}>
              <option value="" disabled>Choose one</option>
              {choices.map((value) => <option key={value} value={value}>{BASIS_LABELS[value]}</option>)}
            </Select>
            {(form.basis === 'form_8821' || form.basis === 'sec_7216_disclosure_consent') && (
              <p className="text-sm text-neutral-600">This access is view and download only: they can’t send documents, sign, or change who has access.</p>
            )}
          </>
        )}
        {form.relationship !== 'self' && form.basis && (
          <Select
            label={needsDocument ? 'Signed authority document' : 'Supporting document (optional)'}
            value={form.documentId}
            error={errors.documentId}
            disabled={!documents}
            onChange={(event) => set('documentId', event.target.value)}
          >
            <option value="">{documents ? (documents.length ? 'Choose a document' : 'No clean documents on file') : 'Loading documents…'}</option>
            {documents?.map((option) => <option key={option.document.id} value={option.document.id}>{option.label}</option>)}
          </Select>
        )}
        {needsDocument && documents?.length === 0 && (
          <Alert tone="info">Upload the signed form to one of this client’s returns first. It can be used once the virus check finds it clean.</Alert>
        )}
        {needsConsent && (
          <>
            <Select label="Client’s signed consent to share access" value={form.consentId} error={errors.consentId} disabled={!consents} onChange={(event) => set('consentId', event.target.value)}>
              <option value="">{consents ? (consents.length ? 'Choose a consent' : 'No active consent to share access') : 'Loading consents…'}</option>
              {consents?.map((consent) => (
                <option key={consent.id} value={consent.id}>
                  {consent.recipient_name ? `Shared with ${consent.recipient_name}` : 'Consent to share access'} · signed {formatGuamDate(consent.granted_at)}
                </option>
              ))}
            </Select>
            {reach && (
              <div className="text-sm">
                <p className={FIELD_LABEL}>They will see</p>
                <p className="mt-1 text-neutral-900">{consentReach(reach, client)}</p>
              </div>
            )}
            {consents?.length === 0 && (
              <p className="text-sm text-neutral-600">
                The taxpayer signs this in the portal, or you record a signed paper copy under <Link className="font-semibold text-primary-700 underline" to={taxClientPath(client.id, 'consents')}>Consents</Link>.
              </p>
            )}
          </>
        )}
        <Select label="Link works for" value={form.expiresInDays} onChange={(event) => set('expiresInDays', event.target.value)}>
          <option value="">The usual time</option>
          {EXPIRY_CHOICES.map((days) => <option key={days} value={days}>{days} days</option>)}
        </Select>
        <div className="space-y-1.5">
          <label htmlFor="portal-invite-notes" className={FIELD_LABEL}>Notes for your team (optional)</label>
          <Textarea id="portal-invite-notes" rows={2} maxLength={1000} value={form.notes} onChange={(event) => set('notes', event.target.value)} />
        </div>
        {problem && <Alert tone="error">{problem}</Alert>}
      </form>
    </TaxDialog>
  );
}

type EmailState = 'sending' | 'sent' | 'not_sent' | 'unknown';

/** Follows a queued invitation email until the job reports it. */
function useInvitationEmail(invitation: StaffPortalInvitation | null): EmailState | null {
  const [state, setState] = useState<EmailState | null>(null);
  const email = invitation?.email;
  const batchId = email?.status === 'queued' ? email.batch_id : null;
  useEffect(() => {
    if (!email) { setState(null); return undefined; }
    if (batchId === null) { setState('not_sent'); return undefined; }
    setState('sending');
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let tries = 0;
    const check = () => {
      portalInvitesApi.show(batchId, {}, controller.signal)
        .then(({ batch }) => {
          if (controller.signal.aborted) return;
          if (batch.done > 0) setState(batch.sent > 0 ? 'sent' : 'not_sent');
          else if ((tries += 1) < 20) timer = setTimeout(check, 1500);
          else setState('unknown');
        })
        .catch(() => { if (!controller.signal.aborted) setState('unknown'); });
    };
    check();
    return () => { controller.abort(); if (timer) clearTimeout(timer); };
  }, [email, batchId]);
  return state;
}

function InvitationReady({ invitation, onClose }: { invitation: StaffPortalInvitation | null; onClose: () => void }): ReactElement {
  const emailState = useInvitationEmail(invitation);
  const [copied, setCopied] = useState<'copied' | 'failed' | null>(null);
  const url = invitation ? safeExternalUrl(invitation.invite_url) : null;
  useEffect(() => { setCopied(null); }, [invitation]);
  const copy = async () => {
    if (!url) return;
    try {
      await navigator.clipboard.writeText(url);
      setCopied('copied');
    } catch {
      setCopied('failed');
    }
  };
  return (
    <TaxDialog
      open={invitation !== null}
      onOpenChange={(next) => { if (!next) onClose(); }}
      title="Invitation ready"
      footer={<Button type="button" onClick={onClose}>Done</Button>}
    >
      {invitation && (
        <div className="space-y-3 text-sm leading-6 text-neutral-800">
          {invitation.email_hold?.held ? (
            <p className="font-semibold text-neutral-950">Client emails are on hold for this firm, so the portal didn’t email this invitation.</p>
          ) : emailState === 'sending' ? (
            <p role="status" className="font-semibold text-neutral-950">Emailing the invitation now…</p>
          ) : emailState === 'sent' ? (
            <p role="status" className="font-semibold text-success-800">The portal emailed this invitation. You can also send the link below.</p>
          ) : emailState === 'not_sent' || emailState === 'unknown' ? (
            <p role="status" className="font-semibold text-neutral-950">
              {emailState === 'unknown' ? 'We couldn’t confirm the email went out.' : 'The portal didn’t email this invitation.'} Send the link below yourself.
            </p>
          ) : null}
          {url ? (
            <>
              <p>
                Send this link to <span className="break-words font-semibold [overflow-wrap:anywhere]">{invitation.link.invited_email}</span>. It works once
                {invitation.link.invite_expires_at ? ` and expires ${formatGuamDate(invitation.link.invite_expires_at)}` : ''}. It won’t be shown again.
              </p>
              <label htmlFor="portal-invite-url" className={FIELD_LABEL}>Invitation link</label>
              <input id="portal-invite-url" readOnly value={url} onFocus={(event) => event.currentTarget.select()} className="min-h-11 w-full rounded-xl border border-neutral-300 bg-neutral-50 px-3 text-sm" />
              <Button type="button" variant="outline" onClick={() => { void copy(); }}>
                <Copy aria-hidden="true" className="mr-2 h-4 w-4" />Copy link
              </Button>
              {copied === 'copied' && <p role="status" className="text-success-800">Copied.</p>}
              {copied === 'failed' && <p role="status" className="text-neutral-700">Couldn’t copy. Select the link and copy it yourself.</p>}
            </>
          ) : (
            <Alert tone="warning">The invitation was saved, but your firm’s portal address isn’t set up, so there’s no link to send. End this invitation, set the address in Tax Practice setup, then invite again.</Alert>
          )}
        </div>
      )}
    </TaxDialog>
  );
}

export function TaxPortalAccessPanel({ client, portalActive }: { client: TaxClientDetail; portalActive: boolean }): ReactElement {
  const [links, setLinks] = useState<StaffPortalLink[]>();
  const [emailHold, setEmailHold] = useState<TaxPortalEmailHold>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [inviting, setInviting] = useState(false);
  const [requests, setRequests] = useState<TaxPortalShareRequest[]>([]);
  const [requestsFailed, setRequestsFailed] = useState(false);
  const [answering, setAnswering] = useState<TaxPortalShareRequest | null>(null);
  const [dismissing, setDismissing] = useState<TaxPortalShareRequest | null>(null);
  const [invitation, setInvitation] = useState<StaffPortalInvitation | null>(null);
  const [ending, setEnding] = useState<StaffPortalLink | null>(null);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [endError, setEndError] = useState<string>();
  const [notice, setNotice] = useState<string>();

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    taxPortalAccessApi.list(client.id, controller.signal)
      .then((value) => {
        if (controller.signal.aborted) return;
        setLinks(value.links);
        setEmailHold(value.email_hold);
      })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [client.id, attempt]);

  useEffect(() => {
    const controller = new AbortController();
    setRequestsFailed(false);
    taxPortalAccessApi.shareRequests(client.id, controller.signal)
      .then((value) => { if (!controller.signal.aborted) setRequests(value.share_requests ?? []); })
      .catch(() => { if (!controller.signal.aborted) setRequestsFailed(true); });
    return () => controller.abort();
  }, [client.id, attempt]);

  const dismiss = async () => {
    if (!dismissing || busy) return;
    setBusy(true);
    setEndError(undefined);
    try {
      await taxPortalAccessApi.dismissShareRequest(dismissing.id);
      setRequests((current) => current.filter((item) => item.id !== dismissing.id));
      setNotice(`${dismissing.person_name} won’t be invited. The client’s signed form stays under Consents.`);
      setDismissing(null);
    } catch (error) {
      setEndError(errorCode(error) === 'share_request_closed' ? 'This request was already answered.' : `${validationMessage(error, 'The request couldn’t be closed.')} Nothing was changed.`);
      if (errorCode(error) === 'share_request_closed') setAttempt((value) => value + 1);
    } finally {
      setBusy(false);
    }
  };

  const canInvite = portalActive && !client.archived && !client.internal;

  const endAccess = async () => {
    if (!ending || busy) return;
    setBusy(true);
    setEndError(undefined);
    try {
      const updated = await taxPortalAccessApi.revoke(client.id, ending.id, reason.trim() || undefined);
      setLinks((current) => current?.map((item) => (item.id === updated.id ? updated : item)));
      setNotice(`Access ended for ${updated.invited_email ?? 'that person'}. It stops working right away.`);
      setEnding(null);
      setReason('');
    } catch (error) {
      setEndError(errorCode(error) === 'portal_link_already_revoked' ? 'This access already ended.' : `${validationMessage(error, 'Access couldn’t be ended.')} Nothing was changed.`);
    } finally {
      setBusy(false);
    }
  };

  return (
    <section aria-labelledby="tax-portal-access-title" className="space-y-4">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <h2 id="tax-portal-access-title" className="text-lg font-bold text-neutral-950">Portal access</h2>
          <p className="mt-1 max-w-2xl text-sm leading-6 text-neutral-600">
            Who can see the returns and papers you’ve shared with this client online. Anyone else needs the taxpayer’s signed OK first.
          </p>
        </div>
        {canInvite && (
          <Button type="button" onClick={() => { setNotice(undefined); setAnswering(null); setInviting(true); }}>
            <MailPlus aria-hidden="true" className="mr-2 h-4 w-4" />Invite someone
          </Button>
        )}
      </div>

      {emailHold?.held && (
        <Alert tone="warning">
          <strong className="font-semibold">Client emails are on hold for this firm.</strong>{' '}
          The tax portal isn’t emailing any client, including invitations. An invitation you create here is a link you send yourself.
        </Alert>
      )}
      {!portalActive && <Alert tone="info">The tax portal is off for your firm. You can still see and end access here; new invitations wait until it’s on.</Alert>}
      {notice && <Alert tone="success">{notice}</Alert>}

      {requestsFailed && <Alert tone="warning">We couldn’t check whether this client asked to share with someone. Reload the page to check again.</Alert>}
      {requests.length > 0 && (
        <section aria-labelledby="tax-share-requests-title" className="space-y-3 rounded-2xl border border-warning-200 bg-warning-50 p-4">
          <div>
            <h3 id="tax-share-requests-title" className="font-bold text-neutral-950">Waiting for you to invite</h3>
            <p className="mt-0.5 text-sm text-neutral-700">The client signed a form asking you to let {requests.length === 1 ? 'this person' : 'these people'} see their returns.</p>
          </div>
          <ul className="space-y-2">
            {requests.map((request) => (
              <li key={request.id} className="flex flex-col gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:flex-row sm:items-center sm:justify-between">
                <div className="min-w-0 text-sm">
                  <p className="break-words font-semibold text-neutral-950">{request.person_name} <span className="font-normal text-neutral-700">· {TAX_PORTAL_SHARE_RELATIONSHIPS[request.relationship] ?? 'Someone else'}</span></p>
                  {request.email && <p className="break-words text-neutral-700 [overflow-wrap:anywhere]">{request.email}</p>}
                  <p className="text-neutral-600">Signed {formatGuamDate(request.requested_at)} · {request.tax_year ? `tax year ${request.tax_year}` : 'all their returns'}</p>
                </div>
                <div className="flex flex-col gap-2 sm:flex-row">
                  <Button type="button" disabled={!canInvite} onClick={() => { setNotice(undefined); setAnswering(request); setInviting(true); }}>
                    <MailPlus aria-hidden="true" className="mr-2 h-4 w-4" />Invite {request.person_name.split(' ')[0]}
                  </Button>
                  <Button type="button" variant="ghost" onClick={() => { setNotice(undefined); setEndError(undefined); setDismissing(request); }}>Don’t invite</Button>
                </div>
              </li>
            ))}
          </ul>
        </section>
      )}

      {failed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Portal access couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !links ? (
        <WorkspaceLoader label="Loading portal access" minHeightClassName="min-h-32" />
      ) : links.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 bg-white p-4 text-sm text-neutral-600">Nobody has portal access to this client yet.</p>
      ) : (
        <ul className="space-y-2">
          {links.map((link) => (
            <li key={link.id} className="flex flex-col gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:flex-row sm:items-start sm:justify-between">
              <div className="min-w-0 space-y-1">
                <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                  {link.relationship === 'self' ? client.display_name : STAFF_RELATIONSHIP_LABELS[link.relationship]}{statusBadge(link)}
                </p>
                <p className="break-words text-sm text-neutral-700 [overflow-wrap:anywhere]">{link.invited_email ?? 'No email on file'}</p>
                <p className="text-sm text-neutral-600">{link.relationship === 'self' ? 'The taxpayer' : `Why they’re allowed: ${BASIS_LABELS[link.authorization_basis]}`}</p>
                {link.authority_document_id && <p className="text-sm text-neutral-600">Authority document on file</p>}
                {link.tax_return_consent_id && (
                  <p className="text-sm text-neutral-600">
                    Backed by the client’s <Link className="font-semibold text-primary-700 underline" to={taxClientPath(client.id, 'consents')}>signed consent</Link>
                  </p>
                )}
                <p className="text-xs text-neutral-600">
                  {link.status === 'revoked' && link.revoked_at ? `Ended ${formatGuamDate(link.revoked_at)}${link.revocation_reason ? ` · ${link.revocation_reason}` : ''}`
                    : link.accepted_at ? `Accepted ${formatGuamDate(link.accepted_at)}`
                      : `Invited ${formatGuamDate(link.invited_at)}${link.invite_expires_at ? ` · link ${link.invite_expired ? 'expired' : 'expires'} ${formatGuamDate(link.invite_expires_at)}` : ''}`}
                </p>
              </div>
              {link.status !== 'revoked' && (
                <Button type="button" variant="outline" className="w-full sm:w-auto" onClick={() => { setEndError(undefined); setEnding(link); }}>
                  <UserX aria-hidden="true" className="mr-2 h-4 w-4" />{link.status === 'invited' ? 'Cancel invitation' : 'End access'}
                </Button>
              )}
            </li>
          ))}
        </ul>
      )}

      <InviteDialog
        open={inviting}
        client={client}
        request={answering}
        requests={requests}
        onClose={() => setInviting(false)}
        onInvited={(result) => {
          setInviting(false);
          // A self invitation can replace an expired one in place, so reload the list too.
          setLinks((current) => [...(current ?? []).filter((item) => item.id !== result.link.id), result.link]);
          setAttempt((value) => value + 1);
          if (result.email_hold) setEmailHold(result.email_hold);
          setInvitation(result);
        }}
      />
      <InvitationReady invitation={invitation} onClose={() => setInvitation(null)} />
      <ConfirmDialog
        open={dismissing !== null}
        title={`Don’t invite ${dismissing?.person_name ?? 'this person'}?`}
        description="The request goes away here, and the client sees that you haven’t invited them. Their signed form stays on file, so you can still invite this person at the same address later."
        confirmLabel="Don’t invite"
        busy={busy}
        error={dismissing ? endError : undefined}
        onCancel={() => setDismissing(null)}
        onConfirm={() => { void dismiss(); }}
      />
      <ConfirmDialog
        open={ending !== null}
        title={ending?.status === 'invited' ? 'Cancel this invitation?' : 'End this person’s portal access?'}
        description={ending ? `${ending.invited_email ?? 'This person'} won’t be able to see ${client.display_name}’s returns and papers online any more, starting right away. Nothing is deleted, and you can invite them again.` : ''}
        confirmLabel={ending?.status === 'invited' ? 'Cancel invitation' : 'End access'}
        danger
        busy={busy}
        error={endError}
        onCancel={() => { setEnding(null); setReason(''); }}
        onConfirm={() => { void endAccess(); }}
      >
        <div className="space-y-1.5">
          <label htmlFor="portal-end-reason" className={FIELD_LABEL}>Reason (optional, kept in the history)</label>
          <Textarea id="portal-end-reason" rows={2} maxLength={500} value={reason} onChange={(event) => setReason(event.target.value)} />
        </div>
      </ConfirmDialog>
    </section>
  );
}
