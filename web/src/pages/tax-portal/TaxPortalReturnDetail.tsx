import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link, useParams } from 'react-router';
import { ArrowLeft, ChevronRight } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { PortalBill } from '@/components/tax-portal/PortalBill';
import { PortalDocumentRequests } from '@/components/tax-portal/PortalDocumentRequests';
import { PortalDocuments } from '@/components/tax-portal/PortalDocuments';
import { PortalSteps } from '@/components/tax-portal/PortalSteps';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { ALL_RETURNS, parseProfileId, PORTAL_CONSENTS_PATH, PORTAL_RETURNS_PATH, PORTAL_SETTINGS_PATH, PORTAL_SHARE_PATH, portalPath, type SentNews } from '@/lib/tax-portal';
import { ApiError } from '@/services/api';
import { isViewOnlyLink, taxPortalApi, type TaxPortalReturn, type TaxPortalUploadResult } from '@/services/tax-portal';

/** The return with the request the file was for as the server now has it. */
function withAnswer(taxReturn: TaxPortalReturn, { document_request: answer }: TaxPortalUploadResult): TaxPortalReturn {
  const answered = answer?.request;
  if (!answered) return taxReturn;
  return { ...taxReturn, document_requests: taxReturn.document_requests.map((item) => (item.id === answered.id ? answered : item)) };
}

function MoreLink({ to, label, detail }: { to: string; label: string; detail: string }): ReactElement {
  return (
    <li>
      <Link to={to} className="flex min-h-14 items-center gap-3 px-4 py-3 hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 sm:px-5">
        <span className="min-w-0 flex-1">
          <span className="block font-semibold text-neutral-950">{label}</span>
          <span className="block text-sm text-neutral-600">{detail}</span>
        </span>
        <ChevronRight aria-hidden="true" className="h-5 w-5 shrink-0 text-neutral-500" />
      </Link>
    </li>
  );
}

/** One return on a phone: what we need from them, or that there's nothing to do, before anything else. */
export function TaxPortalReturnDetail(): ReactElement {
  const link = useActingLink();
  const { branding } = useTaxPortalSession();
  const { returnId: rawId } = useParams();
  const returnId = parseProfileId(rawId ?? null);
  const [loaded, setLoaded] = useState<TaxPortalReturn>();
  const [problem, setProblem] = useState<{ missing: boolean } | null>(null);
  const [attempt, setAttempt] = useState(0);
  const refreshReturn = useCallback(() => setAttempt((value) => value + 1), []);
  const taxReturn = loaded?.id === returnId ? loaded : undefined;
  const [sent, setSent] = useState<TaxPortalUploadResult>();
  // One thing said at a time, beside the button the file was sent from.
  const [lastSaid, setSaid] = useState<{ returnId: number | null; from: 'asked' | 'more'; news: SentNews }>();
  const said = lastSaid?.returnId === returnId ? lastSaid : undefined;
  const hush = useCallback(() => setSaid(undefined), []);

  const uploadedFrom = (from: 'asked' | 'more') => (result: TaxPortalUploadResult, news: SentNews) => {
    setSaid({ returnId, from, news });
    setSent(result);
    // The page says so at once; the refresh brings the rest of it along.
    setLoaded((current) => current && withAnswer(current, result));
    refreshReturn();
  };
  // "Thanks" ends once the same thing is needed again.
  const neededAgain = said?.news.tone === 'success'
    && taxReturn?.document_requests.some((request) => request.id === said.news.requestId && request.status === 'needed');
  useEffect(() => { if (neededAgain) hush(); }, [neededAgain, hush]);

  useEffect(() => {
    if (!returnId) return undefined;
    const controller = new AbortController();
    setProblem(null);
    taxPortalApi.getReturn(link.id, returnId, controller.signal)
      .then((value) => { if (!controller.signal.aborted) setLoaded(value); })
      .catch((error: unknown) => {
        if (!controller.signal.aborted) setProblem({ missing: error instanceof ApiError && error.status === 404 });
      });
    return () => controller.abort();
  }, [link.id, returnId, attempt]);

  // Coming back to the page (from the camera, or another day) shows what is needed now.
  useEffect(() => {
    const onVisible = () => { if (document.visibilityState === 'visible') refreshReturn(); };
    document.addEventListener('visibilitychange', onVisible);
    return () => document.removeEventListener('visibilitychange', onVisible);
  }, [refreshReturn]);

  const others = (label: string) => (
    <Link to={portalPath(PORTAL_RETURNS_PATH, link.id, ALL_RETURNS)} className="inline-flex min-h-11 items-center gap-1.5 text-sm font-semibold text-neutral-700 hover:text-neutral-950">
      <ArrowLeft aria-hidden="true" className="h-4 w-4 shrink-0" />{label}
    </Link>
  );

  if (!returnId || problem?.missing) {
    return (
      <div className="mx-auto max-w-2xl space-y-4">
        {others('Your returns')}
        <Alert tone="warning">This return isn’t available. It may not be shared with you yet, or the link is out of date.</Alert>
      </div>
    );
  }
  if (problem && !taxReturn) {
    return (
      <div className="mx-auto max-w-2xl space-y-4">
        {others('Your returns')}
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>This return couldn’t be loaded. Check your internet connection and try again.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      </div>
    );
  }
  if (!taxReturn) {
    return (
      <LoadingRegion label="Loading your return" className="mx-auto max-w-2xl space-y-4">
        <Skeleton className="h-8 w-2/3" />
        <Skeleton className="h-16 w-full" />
        <Skeleton className="h-32 w-full" />
      </LoadingRegion>
    );
  }

  const firmName = branding?.name ?? 'our office';
  const viewOnly = isViewOnlyLink(link);
  const canSend = !viewOnly && taxReturn.documents_enabled;

  return (
    <div className="mx-auto max-w-2xl space-y-4">
      {(taxReturn.other_returns_count ?? 0) > 0 && others('Your other returns')}
      <div className="pb-1 [overflow-wrap:anywhere]">
        <p className="text-sm font-semibold text-neutral-600">{taxReturn.title}</p>
        <h1 className="mt-0.5 font-display text-2xl font-extrabold leading-tight text-neutral-950 sm:text-3xl">{taxReturn.headline}</h1>
        <p className="mt-2 text-base leading-7 text-neutral-700">{taxReturn.line}</p>
        {taxReturn.office_words && <p className="mt-2 whitespace-pre-line text-base leading-7 text-neutral-700">{taxReturn.office_words}</p>}
        {viewOnly && <p className="mt-2 text-base leading-7 text-neutral-700">You can look at this and download its papers. Only the taxpayer can send papers, sign or share.</p>}
        {!viewOnly && !taxReturn.documents_enabled && taxReturn.papers_needed === 'named' && (
          <p className="mt-2 text-base leading-7 text-neutral-700">You can’t send papers here right now. Bring them to our office, or call us.</p>
        )}
      </div>

      <PortalDocumentRequests
        link={link}
        taxReturn={taxReturn}
        canSend={canSend}
        news={said?.from === 'asked' ? said.news : undefined}
        onPick={hush}
        onUploaded={uploadedFrom('asked')}
      />

      {taxReturn.steps && <PortalSteps steps={taxReturn.steps} />}

      {taxReturn.bill && <PortalBill bill={taxReturn.bill} firmName={firmName} feeFor={taxReturn.fee_for} />}

      <PortalDocuments
        link={link}
        taxReturn={taxReturn}
        firmName={firmName}
        canSend={canSend}
        sent={sent}
        waitingOn={said?.news.documentId}
        news={said?.from === 'more' ? said.news : undefined}
        onPick={hush}
        onUploaded={uploadedFrom('more')}
        onRefused={hush}
        onDocumentsChanged={refreshReturn}
      />

      <ul aria-label="More" className="divide-y divide-neutral-200 overflow-hidden rounded-2xl border border-neutral-200 bg-white">
        {!viewOnly && <MoreLink to={portalPath(PORTAL_SHARE_PATH, link.id)} label="Share with someone" detail="Like your husband or wife" />}
        <MoreLink to={portalPath(PORTAL_CONSENTS_PATH, link.id)} label="Permissions" detail="What you’ve agreed to, and who can see your taxes" />
        <MoreLink to={portalPath(PORTAL_SETTINGS_PATH, link.id)} label="Settings" detail="Choose which emails you get" />
      </ul>
    </div>
  );
}
