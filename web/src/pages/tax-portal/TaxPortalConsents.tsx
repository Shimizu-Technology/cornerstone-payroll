import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ChevronRight, FileSignature, UserX } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { ConfirmDialog } from '@/components/tax/TaxFormParts';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { ViewOnlyNotice } from '@/components/tax-portal/ViewOnlyNotice';
import {
  BASIS_LABELS, CONSENT_PURPOSE_LABELS, CONSENT_STATUS, consentTitle, LINK_STATUS_LABELS, PORTAL_CONSENTS_PATH, portalPath, RELATIONSHIP_LABELS,
} from '@/lib/tax-portal';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  isViewOnlyLink, TAX_PORTAL_SHARE_RELATIONSHIPS, taxPortalApi, type TaxPortalAccountLink, type TaxPortalConsent, type TaxPortalConsentForm, type TaxPortalShareRequestStatus,
} from '@/services/tax-portal';

function ConsentRow({ consent, profileId }: { consent: TaxPortalConsent; profileId: number }): ReactElement {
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
            {` · Signed ${formatGuamDate(consent.granted_at)}`}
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

function AccessRow({ item, viewOnly, onRevoke }: { item: TaxPortalAccountLink; viewOnly: boolean; onRevoke: (item: TaxPortalAccountLink) => void }): ReactElement {
  const status = LINK_STATUS_LABELS[item.status];
  return (
    <li className="flex flex-col gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:flex-row sm:items-center sm:justify-between">
      <div className="min-w-0">
        <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
          {RELATIONSHIP_LABELS[item.relationship]}{item.current ? ' (you)' : ''}
          <Badge variant={status.variant}>{status.label}</Badge>
        </p>
        <p className="mt-1 break-words text-sm text-neutral-600 [overflow-wrap:anywhere]">
          {item.email ?? 'No email on file'} · Allowed as: {BASIS_LABELS[item.authorization_basis]}
        </p>
        <p className="mt-0.5 text-xs text-neutral-600">
          {item.status === 'revoked' && item.revoked_at ? `Ended ${formatGuamDate(item.revoked_at)}`
            : item.accepted_at ? `Since ${formatGuamDate(item.accepted_at)}` : `Invited ${formatGuamDate(item.invited_at)}`}
        </p>
      </div>
      {/* The server decides can_revoke; a view-only link, your own link and a taxpayer's link never show it either way. */}
      {item.can_revoke && !viewOnly && !item.current && item.relationship !== 'self' && (
        <Button type="button" variant="outline" className="w-full sm:w-auto" onClick={() => onRevoke(item)}>
          <UserX aria-hidden="true" className="mr-2 h-4 w-4" />End access
        </Button>
      )}
    </li>
  );
}

/** Someone the client signed to share with, until the firm's invitation takes over as a normal access row. */
function ShareRequestRow({ item, firm }: { item: TaxPortalShareRequestStatus; firm: string }): ReactElement {
  return (
    <li className="rounded-xl border border-warning-200 bg-warning-50 p-4">
      <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
        {item.status === 'waiting' ? `Waiting for ${firm} to invite ${item.person_name}` : `${firm} didn’t invite ${item.person_name}`}
      </p>
      <p className="mt-1 break-words text-sm text-neutral-700 [overflow-wrap:anywhere]">
        {item.email} · {TAX_PORTAL_SHARE_RELATIONSHIPS[item.relationship]} · You asked on {formatGuamDate(item.requested_at)}
      </p>
      <p className="mt-1 text-sm text-neutral-700">
        {item.status === 'waiting' ? 'They can’t see anything yet.' : `They can’t see your profile. Ask ${firm} if you have questions.`}
      </p>
    </li>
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

  return (
    <div className="space-y-8">
      <div>
        <h1 className="font-display text-2xl font-extrabold text-neutral-950 sm:text-3xl">Consents & sharing</h1>
        <p className="mt-1 text-sm leading-6 text-neutral-600">
          Your tax preparer can only use or share your tax information beyond preparing your return with your written consent. Review, download or revoke your consents here, and choose who can see this profile.
        </p>
      </div>

      {viewOnly && <ViewOnlyNotice />}
      {notice && <Alert tone="success">{notice}</Alert>}

      {failed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Your consents couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !consents || !access ? (
        <LoadingRegion label="Loading consents" className="space-y-3"><Skeleton className="h-16 w-full" /><Skeleton className="h-16 w-full" /></LoadingRegion>
      ) : (
        <>
          <section aria-labelledby="portal-consents-title" className="space-y-3">
            <h2 id="portal-consents-title" className="text-lg font-bold text-neutral-950">Your consents</h2>
            {consents.consents.length === 0
              ? <p className="rounded-xl border border-dashed border-neutral-300 bg-white p-4 text-sm text-neutral-600">No consents on file. Your tax preparer only prepares your return.</p>
              : <ul className="space-y-2">{consents.consents.map((consent) => <ConsentRow key={consent.id} consent={consent} profileId={link.id} />)}</ul>}
          </section>

          {signable.length > 0 && (
            <section aria-labelledby="portal-forms-title" className="space-y-3">
              <h2 id="portal-forms-title" className="text-lg font-bold text-neutral-950">Consents you can give</h2>
              <p className="text-sm text-neutral-600">You never have to sign one. Your return is prepared the same either way.</p>
              <ul className="space-y-2">{signable.map((form) => <FormRow key={form.id} form={form} profileId={link.id} />)}</ul>
            </section>
          )}

          <section aria-labelledby="portal-access-title" className="space-y-3">
            <h2 id="portal-access-title" className="text-lg font-bold text-neutral-950">Who can see this profile</h2>
            {!access.can_manage_links && !viewOnly && (
              <p className="text-sm text-neutral-600">Only the taxpayer can change who has access. Ask your tax preparer if something looks wrong.</p>
            )}
            <ul className="space-y-2">
              {(access.share_requests ?? []).filter((item) => item.status !== 'invited').map((item) => <ShareRequestRow key={`request-${item.id}`} item={item} firm={branding?.name ?? 'your tax preparer'} />)}
              {access.links.map((item) => <AccessRow key={item.id} item={item} viewOnly={viewOnly} onRevoke={(target) => { setRevokeError(undefined); setRevoking(target); }} />)}
            </ul>
          </section>
        </>
      )}

      <ConfirmDialog
        open={revoking !== null}
        title="End this person’s access?"
        description={revoking ? `${RELATIONSHIP_LABELS[revoking.relationship]} (${revoking.email ?? 'no email'}) won’t be able to open this profile anymore. This takes effect right away. Your tax preparer can invite them again later.` : ''}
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
