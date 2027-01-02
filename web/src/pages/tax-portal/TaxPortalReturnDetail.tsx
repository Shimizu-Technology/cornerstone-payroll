import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link, useParams } from 'react-router';
import { ArrowLeft, ChevronRight } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { PortalBill } from '@/components/tax-portal/PortalBill';
import { PortalDocumentRequests } from '@/components/tax-portal/PortalDocumentRequests';
import { PortalDocuments } from '@/components/tax-portal/PortalDocuments';
import { PortalNews } from '@/components/tax-portal/PortalNews';
import { PortalSteps } from '@/components/tax-portal/PortalSteps';
import { PortalUploadForm, type PortalUploads } from '@/components/tax-portal/PortalUploadForm';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { ALL_RETURNS, parseProfileId, PORTAL_CONSENTS_PATH, PORTAL_RETURNS_PATH, PORTAL_SETTINGS_PATH, PORTAL_SHARE_PATH, portalPath, type PortalSaid } from '@/lib/tax-portal';
import { ApiError } from '@/services/api';
import { isViewOnlyLink, taxPortalApi, type TaxPortalDocumentRequest, type TaxPortalReturn, type TaxPortalUploadResult } from '@/services/tax-portal';

/** What is said about the last file, for which return and form, and where that form was. */
type Said = PortalSaid & { returnId: number | null; request?: TaxPortalDocumentRequest; onTop: boolean; next?: string };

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
  // One file is sent at a time, and one thing is said at a time: what became of the last one.
  // `request` is the paper whose own form it is about; without one, it's the form for any paper.
  const [sending, setSending] = useState<{ request?: TaxPortalDocumentRequest }>();
  const [lastSaid, setSaid] = useState<Said>();
  const said = lastSaid?.returnId === returnId ? lastSaid : undefined;
  const hush = useCallback(() => setSaid(undefined), []);
  // "Thanks" ends once the same thing is needed again.
  const neededAgain = said?.tone === 'success'
    && taxReturn?.document_requests.some((request) => request.id === said.requestId && request.status === 'needed');
  useEffect(() => { if (neededAgain) hush(); }, [neededAgain, hush]);

  // The form for any paper is at the top when that is what we need, and under their papers otherwise.
  // It moves only when it has no file in it.
  const [holding, setHolding] = useState(false);
  const wantedOnTop = taxReturn?.papers_needed === 'any';
  const [onTop, setOnTop] = useState(wantedOnTop);
  if (!holding && onTop !== wantedOnTop) setOnTop(wantedOnTop);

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
  const requests = taxReturn.document_requests;
  const needed = requests.filter((request) => request.status === 'needed');

  // A file that wasn't sent says so on its own form, or in place of that form once it has gone.
  const failed = said?.tone === 'error' ? said : undefined;
  const onItsForm = failed && canSend && (!failed.request || needed.some((request) => request.id === failed.request?.id));
  const news = onItsForm ? undefined : said;
  const inNow = requests.some((request) => request.id === failed?.request?.id);
  const newsNext = failed?.request && canSend ? (inNow ? `We already have “${failed.request.label}”.` : `We don’t need “${failed.request.label}” any more.`) : undefined;

  const uploads = (request?: TaxPortalDocumentRequest): PortalUploads => {
    const from = { returnId, request, onTop: onTop || request !== undefined };
    return {
      link, taxReturn,
      locked: sending !== undefined && sending.request?.id !== request?.id,
      failure: failed && failed.request?.id === request?.id ? [failed.text, failed.next].filter(Boolean).join(' ') : undefined,
      onPick: hush,
      onBusyChange: (busy) => {
        setSending(busy ? { request } : undefined);
        if (busy) hush();
      },
      onUploaded: (result, sentNow) => {
        setSaid({ ...from, ...sentNow });
        setSent(result);
        // The page says so at once; the refresh brings the rest of it along.
        setLoaded((current) => current && withAnswer(current, result));
        refreshReturn();
      },
      onFailed: ({ what, next }) => setSaid({ ...from, tone: 'error', text: what, next }),
    };
  };
  const anyPaper = (canSend || (sending && !sending.request)) && (
    <PortalUploadForm {...uploads()} requests={needed} startLabel={onTop ? 'Send a paper' : 'Send another paper'} primary={onTop} onHoldChange={setHolding} />
  );

  // Said once, beside the first place to send from. The client can't take a file back; the office can.
  const wrongPaper = canSend && <p className="px-1 text-base leading-7 text-neutral-700">Sent the wrong one? Send the right one too, then call us and we’ll take the wrong one out.</p>;

  return (
    <div className="mx-auto max-w-2xl space-y-4">
      {(taxReturn.other_returns_count ?? 0) > 0 && others('Your other returns')}
      <div className="pb-1 [overflow-wrap:anywhere]">
        <p className="text-sm font-semibold text-neutral-600">{taxReturn.title}</p>
        {taxReturn.letter_about && <p className="text-sm text-neutral-600">{taxReturn.letter_about}</p>}
        <h1 className="mt-0.5 font-display text-2xl font-extrabold leading-tight text-neutral-950 sm:text-3xl">{taxReturn.headline}</h1>
        <p className="mt-2 text-base leading-7 text-neutral-700">{taxReturn.line}</p>
        {taxReturn.office_words && <p className="mt-2 whitespace-pre-line text-base leading-7 text-neutral-700">{taxReturn.office_words}</p>}
        {viewOnly && <p className="mt-2 text-base leading-7 text-neutral-700">You can look at this and download its papers. Only the taxpayer can send papers, sign or share.</p>}
        {!viewOnly && !taxReturn.documents_enabled && (
          <p className="mt-2 text-base leading-7 text-neutral-700">You can’t send papers here right now.{taxReturn.papers_needed === 'named' && ' Bring them to our office, or call us.'}</p>
        )}
      </div>

      <PortalNews news={news?.onTop ? news : undefined} next={newsNext} />
      <PortalDocumentRequests requests={requests} canSend={canSend} sending={sending?.request} uploads={uploads} />
      {onTop && anyPaper && <div className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">{anyPaper}</div>}

      {(onTop || needed.length > 0) && wrongPaper}

      {taxReturn.steps && <PortalSteps steps={taxReturn.steps} />}

      {taxReturn.bill && <PortalBill bill={taxReturn.bill} firmName={firmName} feeFor={taxReturn.fee_for} />}

      <PortalDocuments
        link={link}
        taxReturn={taxReturn}
        firmName={firmName}
        canSend={canSend}
        sent={sent}
        waitingOn={said?.documentId}
        onRefused={hush}
        onDocumentsChanged={refreshReturn}
      >
        {!onTop && anyPaper}
        {!onTop && needed.length === 0 && wrongPaper}
        <PortalNews news={news?.onTop ? undefined : news} next={newsNext} />
      </PortalDocuments>

      <ul aria-label="More" className="divide-y divide-neutral-200 overflow-hidden rounded-2xl border border-neutral-200 bg-white">
        {!viewOnly && <MoreLink to={portalPath(PORTAL_SHARE_PATH, link.id)} label="Share with someone" detail="Like your husband or wife" />}
        <MoreLink to={portalPath(PORTAL_CONSENTS_PATH, link.id)} label="Sharing" detail="Who can see your taxes, and what you’ve signed" />
        <MoreLink to={portalPath(PORTAL_SETTINGS_PATH, link.id)} label="Settings" detail="Choose which emails you get" />
      </ul>
    </div>
  );
}
