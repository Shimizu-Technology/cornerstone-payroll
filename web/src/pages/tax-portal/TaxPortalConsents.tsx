import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ChevronRight, FileSignature, UserPlus, UserX } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button, ButtonLink } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { ConfirmDialog } from '@/components/tax/TaxFormParts';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { ViewOnlyNotice } from '@/components/tax-portal/ViewOnlyNotice';
import {
  BASIS_LABELS, CONSENT_PURPOSE_LABELS, CONSENT_STATUS, consentTitle, PORTAL_CONSENTS_PATH, PORTAL_SHARE_PATH, PORTAL_SHARE_PURPOSE,
  portalPath, RELATIONSHIP_LABELS,
} from '@/lib/tax-portal';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  isViewOnlyLink, TAX_PORTAL_SHARE_RELATIONSHIPS, taxPortalApi, type TaxPortalAccountLink, type TaxPortalConsent, type TaxPortalConsentForm, type TaxPortalShareRequestStatus,
} from '@/services/tax-portal';

/** named: says who signed it, where that isn't always the person looking. */
function ConsentRow({ consent, named, profileId }: { consent: TaxPortalConsent; named: boolean; profileId: number }): ReactElement {
  const status = CONSENT_STATUS[consent.status];
  return (
    <li>
      <Link
        to={portalPath(`${PORTAL_CONSENTS_PATH}/${consent.id}`, profileId)}
        className="flex min-h-11 items-center gap-3 rounded-xl border border-neutral-200 bg-white p-4 hover:border-primary-300 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
      >
        <span className="min-w-0 flex-1">
          <span className="flex flex-wrap items-center gap-2">
            <span className="font-semibold text-neutral-950">{consentTitle(consent.purpose_key)}</span>
            <Badge variant={status.variant}>{status.label}</Badge>
          </span>
          <span className="mt-1 block text-sm text-neutral-600">
            {consent.tax_year ? `Tax year ${consent.tax_year}` : 'All tax years'}
            {consent.recipient_name ? ` · Shared with ${consent.recipient_name}` : ''}
            {` · Signed ${named ? `by ${consent.signed_by_you ? 'you' : consent.signer_name} ` : ''}${formatGuamDate(consent.granted_at)}`}
            {consent.status === 'active' ? ` · Ends ${formatGuamDate(consent.expires_at)}` : ''}
          </span>
        </span>
        <ChevronRight aria-hidden="true" className="h-5 w-5 shrink-0 text-neutral-500" />
      </Link>
    </li>
  );
}

function FormRow({ form, profileId }: { form: TaxPortalConsentForm; profileId: number }): ReactElement {
  const copy = CONSENT_PURPOSE_LABELS[form.purpose_key];
  return (
    <li className="flex flex-col gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:flex-row sm:items-center sm:justify-between">
      <div className="min-w-0">
        <p className="font-semibold text-neutral-950">{copy?.title ?? form.title}</p>
        <p className="mt-1 text-sm leading-6 text-neutral-600">{copy?.detail ?? 'Read the full consent before you decide.'}</p>
      </div>
      <Link
        to={portalPath(`${PORTAL_CONSENTS_PATH}/sign/${encodeURIComponent(form.id)}`, profileId)}
        className="inline-flex min-h-11 shrink-0 items-center justify-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60"
      >
        <FileSignature aria-hidden="true" className="h-4 w-4" />Read and decide
      </Link>
    </li>
  );
}

/** The signed-in person is always "You", whoever they are to the taxpayer. */
function personLabel(item: TaxPortalAccountLink): string {
  if (item.current) return 'You';
  return item.relationship === 'self' ? 'The taxpayer' : RELATIONSHIP_LABELS[item.relationship];
}

type AccessState = NonNullable<TaxPortalAccountLink['access']>;

/** What the server says; a page opened while the site is being updated goes by the link's own status. */
const accessOf = (item: TaxPortalAccountLink): AccessState =>
  item.access ?? (item.status === 'revoked' ? 'ended' : item.status === 'invited' ? 'waiting' : 'now');

function accessDates(item: TaxPortalAccountLink, firm: string): string {
  const invited = `Invited ${formatGuamDate(item.invited_at)}`;
  const ends = item.invite_expires_at ? formatGuamDate(item.invite_expires_at) : '';
  switch (accessOf(item)) {
    case 'waiting': return ends ? `${invited}. They have until ${ends} to accept.` : invited;
    case 'expired': return `${invited}${ends ? `, ran out ${ends}` : ''}. Ask ${firm} to send a new one.`;
    case 'ended': return item.revoked_at ? `Ended ${formatGuamDate(item.revoked_at)}` : 'The consent behind it ended, or their sign-in was turned off.';
    default: return item.accepted_at ? `Since ${formatGuamDate(item.accepted_at)}` : invited;
  }
}

function AccessRow({ item, firm, viewOnly, onRevoke }: { item: TaxPortalAccountLink; firm: string; viewOnly: boolean; onRevoke: (item: TaxPortalAccountLink) => void }): ReactElement {
  const basis = item.authorization_basis && item.authorization_basis !== 'self' ? BASIS_LABELS[item.authorization_basis] : undefined;
  return (
    <li className="flex flex-col gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:flex-row sm:items-center sm:justify-between">
      <div className="min-w-0">
        <p className="font-semibold text-neutral-950">{personLabel(item)}</p>
        <p className="mt-1 break-words text-sm text-neutral-600 [overflow-wrap:anywhere]">
          {item.email ?? 'No email on file'}{basis ? ` · Allowed as: ${basis}` : ''}
        </p>
        <p className="mt-0.5 text-sm text-neutral-600">{accessDates(item, firm)}</p>
      </div>
      {/* The server decides can_revoke; a view-only link, your own link and a taxpayer's link never show it either way. */}
      {item.can_revoke && !viewOnly && !item.current && item.relationship !== 'self' && (
        <Button type="button" variant="outline" className="w-full sm:w-auto" onClick={() => onRevoke(item)}>
          <UserX aria-hidden="true" className="mr-2 h-4 w-4" />{accessOf(item) === 'ended' ? 'End it for good' : 'End access'}
        </Button>
      )}
    </li>
  );
}

/** Someone the client signed to share with, until the firm's invitation takes over as a normal access row. */
function ShareRequestRow({ item, firm }: { item: TaxPortalShareRequestStatus; firm: string }): ReactElement {
  return (
    <li className="rounded-xl border border-neutral-200 bg-white p-4">
      <p className="font-semibold text-neutral-950">{item.person_name}</p>
      <p className="mt-1 break-words text-sm text-neutral-600 [overflow-wrap:anywhere]">
        {item.email} · {TAX_PORTAL_SHARE_RELATIONSHIPS[item.relationship]} · Asked on {formatGuamDate(item.requested_at)}
      </p>
      <p className="mt-0.5 text-sm text-neutral-600">
        {item.status === 'waiting' ? `Waiting for ${firm} to invite them.` : `Ask ${firm} if you have questions.`}
      </p>
    </li>
  );
}

function AccessGroup({ id, title, children }: { id: string; title: string; children: ReactElement[] }): ReactElement | null {
  if (children.length === 0) return null;
  return (
    <section aria-labelledby={id} className="space-y-3">
      <h2 id={id} className="text-lg font-bold text-neutral-950">{title}</h2>
      <ul className="space-y-2" aria-labelledby={id}>{children}</ul>
    </section>
  );
}

export function TaxPortalConsents(): ReactElement {
  const link = useActingLink();
  const { branding } = useTaxPortalSession();
  const viewOnly = isViewOnlyLink(link);
  const [consents, setConsents] = useState<{ consents: TaxPortalConsent[]; consent_forms: TaxPortalConsentForm[] }>();
  const [access, setAccess] = useState<{ can_manage_links: boolean; links: TaxPortalAccountLink[]; share_requests?: TaxPortalShareRequestStatus[] }>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [revoking, setRevoking] = useState<TaxPortalAccountLink | null>(null);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [revokeError, setRevokeError] = useState<string>();
  const [notice, setNotice] = useState<string>();

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    Promise.all([taxPortalApi.consents(link.id, controller.signal), taxPortalApi.accountLinks(link.id, controller.signal)])
      .then(([nextConsents, nextAccess]) => {
        if (controller.signal.aborted) return;
        setConsents(nextConsents);
        setAccess(nextAccess);
      })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [link.id, attempt]);

  const confirmRevoke = async () => {
    if (!revoking || busy) return;
    setBusy(true);
    setRevokeError(undefined);
    try {
      const updated = await taxPortalApi.revokeAccountLink(link.id, revoking.id, reason.trim() || undefined);
      setAccess((current) => current && { ...current, links: current.links.map((item) => (item.id === updated.id ? updated : item)) });
      setNotice(`Access ended for ${RELATIONSHIP_LABELS[updated.relationship].toLowerCase()} (${updated.email ?? 'no email'}). It stops working right away.`);
      setRevoking(null);
      setReason('');
    } catch (error) {
      setRevokeError(error instanceof ApiError && error.status === 409 ? 'This access already ended.' : 'Access couldn’t be ended. Nothing was changed; try again.');
    } finally {
      setBusy(false);
    }
  };

  const signable = viewOnly ? [] : (consents?.consent_forms ?? []).filter((form) => form.can_sign);
  const canShare = signable.some((form) => form.purpose_key === PORTAL_SHARE_PURPOSE);
  const otherForms = signable.filter((form) => form.purpose_key !== PORTAL_SHARE_PURPOSE);
  const firm = branding?.name ?? 'your tax preparer';
  const whose = link.relationship === 'self' ? 'your' : 'these';
  // A husband or wife can sign for a joint return on the taxpayer's profile. One signed on paper is the taxpayer's own.
  const ownSignatures = link.relationship === 'self'
    && (consents?.consents ?? []).every((consent) => consent.signed_by_you || consent.signature_method === 'staff_offline');
  const asked = (status: TaxPortalShareRequestStatus['status']) => (access?.share_requests ?? []).filter((item) => item.status === status)
    .map((item) => <ShareRequestRow key={`request-${item.id}`} item={item} firm={firm} />);
  const rows = (state: AccessState) => (access?.links ?? []).filter((item) => accessOf(item) === state).map((item) => (
    <AccessRow key={item.id} item={item} firm={firm} viewOnly={viewOnly} onRevoke={(target) => { setRevokeError(undefined); setRevoking(target); }} />
  ));

  return (
    <div className="space-y-8">
      <div>
        <h1 className="font-display text-2xl font-extrabold text-neutral-950 sm:text-3xl">Sharing</h1>
        {!viewOnly && (
          <p className="mt-1 text-base leading-7 text-neutral-700">
            {canShare ? `To let someone else see ${whose} taxes here, you sign for it first. You can stop it any time.` : access?.can_manage_links ? 'Who can see these taxes here, and what was signed.' : 'Your own access to these taxes, and what was signed for them.'}
          </p>
        )}
      </div>

      {viewOnly && <ViewOnlyNotice />}
      {notice && <Alert tone="success">{notice}</Alert>}

      {failed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>This page couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !consents || !access ? (
        <LoadingRegion label="Loading sharing" className="space-y-3"><Skeleton className="h-16 w-full" /><Skeleton className="h-16 w-full" /></LoadingRegion>
      ) : (
        <>
          <section aria-labelledby="portal-access-title" className="space-y-3">
            <h2 id="portal-access-title" className="text-lg font-bold text-neutral-950">{access.can_manage_links ? `Who can see ${whose} taxes` : 'Your own access'}</h2>
            {!access.can_manage_links && (
              <p className="text-sm text-neutral-600">This shows only you. Other people may see these taxes too; the taxpayer has the full list. Ask {firm} if something looks wrong.</p>
            )}
            <ul className="space-y-2" aria-labelledby="portal-access-title">{rows('now')}</ul>
            {canShare && (
              <ButtonLink size="lg" to={portalPath(PORTAL_SHARE_PATH, link.id)} className="w-full sm:w-auto">
                <UserPlus aria-hidden="true" className="mr-2 h-5 w-5" />Share with someone
              </ButtonLink>
            )}
          </section>

          <AccessGroup id="portal-waiting-title" title="Waiting. They can’t see anything yet">{[...asked('waiting'), ...rows('waiting')]}</AccessGroup>
          <AccessGroup id="portal-expired-title" title="Invitations that ran out">{rows('expired')}</AccessGroup>
          <AccessGroup id="portal-dismissed-title" title="Not invited">{asked('dismissed')}</AccessGroup>
          <AccessGroup id="portal-ended-title" title="Access that ended">{rows('ended')}</AccessGroup>

          <section aria-labelledby="portal-consents-title" className="space-y-3">
            <h2 id="portal-consents-title" className="text-lg font-bold text-neutral-950">{ownSignatures ? 'What you’ve signed' : `What was signed for ${whose} taxes`}</h2>
            {consents.consents.length === 0
              ? <p className="rounded-xl border border-dashed border-neutral-300 bg-white p-4 text-sm text-neutral-600">Nothing yet.</p>
              : <ul className="space-y-2">{consents.consents.map((consent) => <ConsentRow key={consent.id} consent={consent} named={!ownSignatures} profileId={link.id} />)}</ul>}
          </section>

          {otherForms.length > 0 && (
            <section aria-labelledby="portal-forms-title" className="space-y-3">
              <h2 id="portal-forms-title" className="text-lg font-bold text-neutral-950">Other forms you can sign</h2>
              <p className="text-sm text-neutral-600">You never have to sign one. Your return is prepared the same either way.</p>
              <ul className="space-y-2">{otherForms.map((form) => <FormRow key={form.id} form={form} profileId={link.id} />)}</ul>
            </section>
          )}
        </>
      )}

      <ConfirmDialog
        open={revoking !== null}
        title="End this person’s access?"
        description={revoking ? `${RELATIONSHIP_LABELS[revoking.relationship]} (${revoking.email ?? 'no email'}) won’t be able to see these taxes any more. This takes effect right away. Your tax preparer can invite them again later.` : ''}
        confirmLabel="End access"
        danger
        busy={busy}
        error={revokeError}
        onCancel={() => { setRevoking(null); setReason(''); }}
        onConfirm={() => { void confirmRevoke(); }}
      >
        <div className="space-y-1.5">
          <label htmlFor="portal-revoke-reason" className={FIELD_LABEL}>Reason (optional)</label>
          <Textarea id="portal-revoke-reason" rows={2} maxLength={500} value={reason} onChange={(event) => setReason(event.target.value)} />
        </div>
      </ConfirmDialog>
    </div>
  );
}
