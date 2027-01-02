import { useEffect, useState, type ReactElement } from 'react';
import { Link, useParams, useSearchParams } from 'react-router';
import { ArrowLeft, Download, Undo2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { ConfirmDialog, DetailItem } from '@/components/tax/TaxFormParts';
import { ConsentText } from '@/components/tax-portal/ConsentText';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { ViewOnlyNotice } from '@/components/tax-portal/ViewOnlyNotice';
import { CONSENT_STATUS, consentTitle, parseProfileId, PORTAL_CONSENTS_PATH, PORTAL_SHARE_PURPOSE, portalPath } from '@/lib/tax-portal';
import { safeExternalUrl } from '@/lib/safe-url';
import { saveBlob } from '@/lib/save-blob';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { isViewOnlyLink, taxPortalApi, type TaxPortalConsent } from '@/services/tax-portal';

export function TaxPortalConsentDetail(): ReactElement {
  const link = useActingLink();
  const { branding } = useTaxPortalSession();
  const viewOnly = isViewOnlyLink(link);
  const { consentId: rawId } = useParams();
  const [params] = useSearchParams();
  const consentId = parseProfileId(rawId ?? null);
  const [consent, setConsent] = useState<TaxPortalConsent>();
  const [problem, setProblem] = useState<{ missing: boolean } | null>(null);
  const [attempt, setAttempt] = useState(0);
  const [downloading, setDownloading] = useState(false);
  const [downloadProblem, setDownloadProblem] = useState<string>();
  const [revoking, setRevoking] = useState(false);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [revokeError, setRevokeError] = useState<string>();
  const [notice, setNotice] = useState<string | undefined>(() => {
    if (params.get('signed') === '1') return 'Signed. A copy is saved here; download it for your records.';
    if (params.get('signed') === 'share') return `Signed. ${branding?.name ?? 'Your tax preparer'} will invite the person you named. Until then they can’t see anything. A copy is saved here for your records.`;
    return undefined;
  });

  useEffect(() => {
    if (!consentId) return undefined;
    const controller = new AbortController();
    setProblem(null);
    taxPortalApi.consent(link.id, consentId, controller.signal)
      .then((value) => { if (!controller.signal.aborted) setConsent(value); })
      .catch((error: unknown) => { if (!controller.signal.aborted) setProblem({ missing: error instanceof ApiError && error.status === 404 }); });
    return () => controller.abort();
  }, [link.id, consentId, attempt]);

  const back = (
    <Link to={portalPath(PORTAL_CONSENTS_PATH, link.id)} className="inline-flex min-h-11 items-center gap-1.5 text-sm font-semibold text-neutral-700 hover:text-neutral-950">
      <ArrowLeft aria-hidden="true" className="h-4 w-4" />Sharing
    </Link>
  );

  if (!consentId || problem?.missing) return <div className="space-y-4">{back}<Alert tone="warning">This consent isn’t available on this profile.</Alert></div>;
  if (problem) {
    return (
      <div className="space-y-4">
        {back}
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>This consent couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      </div>
    );
  }
  if (consent?.id !== consentId) return <LoadingRegion label="Loading the consent" className="space-y-3"><Skeleton className="h-8 w-2/3" /><Skeleton className="h-64 w-full" /></LoadingRegion>;

  const status = CONSENT_STATUS[consent.status];
  const sharing = consent.purpose_key === PORTAL_SHARE_PURPOSE;
  const stopLabel = sharing ? 'Stop sharing' : 'Take it back';

  const download = async () => {
    setDownloading(true);
    setDownloadProblem(undefined);
    try {
      const result = await taxPortalApi.downloadConsent(link.id, consent.id);
      if ('url' in result) {
        const url = safeExternalUrl(result.url);
        if (!url) throw new Error('unsafe link');
        window.location.assign(url);
      } else {
        saveBlob(result.file, result.filename);
      }
    } catch {
      setDownloadProblem('A copy couldn’t be downloaded. Try again, or ask your tax preparer for one.');
    } finally {
      setDownloading(false);
    }
  };

  const revoke = async () => {
    if (busy) return;
    setBusy(true);
    setRevokeError(undefined);
    try {
      const response = await taxPortalApi.revokeConsent(link.id, consent.id, reason.trim() || undefined);
      setConsent((current) => (current ? { ...current, ...response.consent } : current));
      setNotice(response.revoked_link_ids.length > 0
        ? 'Sharing stopped. They can’t see your taxes any more.'
        : 'Done. Your tax preparer can no longer rely on it.');
      setRevoking(false);
      setReason('');
    } catch (error) {
      setRevokeError(error instanceof ApiError && error.status === 409 ? 'This was already stopped.' : 'That didn’t work. Nothing was changed; try again.');
    } finally {
      setBusy(false);
    }
  };

  // A spouse or a view-only person reads the taxpayer's consents here too, so "you" is only for whoever they're about.
  const mine = link.relationship === 'self';
  const signedOnPaper = mine ? 'You signed this consent on paper.' : `${consent.signer_name} signed this consent on paper.`;
  const text = consent.disclosure_text_verified ? consent.disclosure_text : null;
  // A copy exists as the verified signed text or a staff consent's signed document.
  const downloadable = Boolean(text) || Boolean(consent.signed_document_id);

  return (
    <div className="space-y-6">
      {back}
      <div className="space-y-2">
        <h1 className="font-display text-2xl font-extrabold text-neutral-950 sm:text-3xl">{consentTitle(consent.purpose_key)}</h1>
        <Badge variant={status.variant}>{status.label}</Badge>
      </div>
      {viewOnly && <ViewOnlyNotice />}
      {notice && <Alert tone="success">{notice}</Alert>}

      <dl className="grid gap-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:grid-cols-2 sm:p-5">
        <DetailItem label="Kind" value={`${consent.consent_kind === 'use' ? 'Use' : 'Sharing'} of ${mine ? 'your' : 'the taxpayer’s'} tax information`} />
        <DetailItem label="Covers" value={consent.tax_year ? `Tax year ${consent.tax_year}` : 'All tax years'} />
        {consent.recipient_name && <DetailItem label="Shared with" value={consent.recipient_name} />}
        <DetailItem label="Signed by" value={`${consent.signer_name}${consent.signed_by_you ? ' (you)' : ''}`} />
        <DetailItem label="Signed on" value={formatGuamDate(consent.granted_at)} />
        <DetailItem label={consent.status === 'revoked' ? 'Stopped on' : 'Ends on'} value={formatGuamDate(consent.status === 'revoked' && consent.revoked_at ? consent.revoked_at : consent.expires_at)} />
      </dl>

      {text ? (
        <ConsentText text={text} label={consent.signed_by_you ? 'Full text you signed' : 'Full text that was signed'} />
      ) : (
        <Alert tone="info">
          {consent.signature_method === 'staff_offline'
            ? `${signedOnPaper} ${downloadable ? 'Download the signed copy below.' : 'Ask your tax preparer for a copy.'}`
            : 'The full text of this consent can’t be shown right now. Ask your tax preparer for a copy.'}
        </Alert>
      )}

      {downloadProblem && <Alert tone="error">{downloadProblem}</Alert>}
      <div className="flex flex-col gap-2 sm:flex-row">
        {downloadable && (
          <Button type="button" variant="outline" loading={downloading} onClick={() => { void download(); }}>
            <Download aria-hidden="true" className="mr-2 h-4 w-4" />Download a copy
          </Button>
        )}
        {consent.can_revoke && !viewOnly && consent.status !== 'revoked' && (
          <Button type="button" variant="outline" onClick={() => { setRevokeError(undefined); setRevoking(true); }}>
            <Undo2 aria-hidden="true" className="mr-2 h-4 w-4" />{stopLabel}
          </Button>
        )}
      </div>

      <ConfirmDialog
        open={revoking}
        title={sharing ? 'Stop sharing?' : 'Take back this consent?'}
        description={sharing
          ? `${consent.recipient_name ?? 'The person you named'} can’t see your taxes here from now on. What they already saw or downloaded can’t be taken back.`
          : 'Your tax preparer can no longer rely on it from now on. Anything already used or shared under it can’t be taken back.'}
        confirmLabel={stopLabel}
        danger
        busy={busy}
        error={revokeError}
        onCancel={() => { setRevoking(false); setReason(''); }}
        onConfirm={() => { void revoke(); }}
      >
        <div className="space-y-1.5">
          <label htmlFor="portal-consent-revoke-reason" className={FIELD_LABEL}>Reason (optional)</label>
          <Textarea id="portal-consent-revoke-reason" rows={2} maxLength={500} value={reason} onChange={(event) => setReason(event.target.value)} />
        </div>
      </ConfirmDialog>
    </div>
  );
}
