import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link, useParams } from 'react-router';
import { ArrowLeft, CircleAlert, CircleCheck } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { PortalBill } from '@/components/tax-portal/PortalBill';
import { PortalDocumentRequests } from '@/components/tax-portal/PortalDocumentRequests';
import { PortalDocuments } from '@/components/tax-portal/PortalDocuments';
import { PortalReturnStepper } from '@/components/tax-portal/PortalReturnStepper';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { formatDate } from '@/lib/display-date';
import { isDoneItem, JURISDICTION_LABELS, PORTAL_RETURNS_PATH, parseProfileId, portalPath, returnTitle } from '@/lib/tax-portal';
import { ApiError } from '@/services/api';
import { taxPortalApi, type TaxPortalActionItem, type TaxPortalReturn, type TaxPortalUploadResult } from '@/services/tax-portal';

function isRequestItem(item: TaxPortalActionItem): boolean {
  return item.kind === 'document_requests' || item.kind === 'all_documents_received';
}

/** The return with the request the file was for as the server now has it. */
function withAnswer(taxReturn: TaxPortalReturn, { document_request: answer }: TaxPortalUploadResult): TaxPortalReturn {
  const answered = answer?.request;
  if (!answered) return taxReturn;
  return { ...taxReturn, document_requests: taxReturn.document_requests?.map((item) => (item.id === answered.id ? answered : item)) };
}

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

  const back = (
    <Link to={portalPath(PORTAL_RETURNS_PATH, link.id)} className="inline-flex min-h-11 items-center gap-1.5 text-sm font-semibold text-neutral-700 hover:text-neutral-950">
      <ArrowLeft aria-hidden="true" className="h-4 w-4" />All returns
    </Link>
  );

  if (!returnId || problem?.missing) {
    return (
      <div className="space-y-4">
        {back}
        <Alert tone="warning">This return isn’t available. It may not be shared with you yet, or the link is out of date.</Alert>
      </div>
    );
  }
  if (problem && !taxReturn) {
    return (
      <div className="space-y-4">
        {back}
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>This return couldn’t be loaded. Check your internet connection and try again.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      </div>
    );
  }
  if (!taxReturn) {
    return (
      <LoadingRegion label="Loading your return" className="space-y-4">
        <Skeleton className="h-8 w-2/3" />
        <Skeleton className="h-16 w-full" />
        <Skeleton className="h-32 w-full" />
      </LoadingRegion>
    );
  }

  const requests = taxReturn.document_requests ?? [];
  // The line about the requests sits on their own list, so it isn't said twice.
  const actions = taxReturn.action_items.filter((item) => requests.length === 0 || !isRequestItem(item));

  return (
    <div className="space-y-6">
      {back}
      <div>
        <h1 className="font-display text-2xl font-extrabold text-neutral-950 sm:text-3xl">{returnTitle(taxReturn)}</h1>
        <p className="mt-1 text-sm text-neutral-600">
          {taxReturn.agency_name ?? JURISDICTION_LABELS[taxReturn.jurisdiction] ?? taxReturn.jurisdiction}
          {taxReturn.current_stage ? ` · ${taxReturn.current_stage.name}` : ''}
        </p>
        {taxReturn.letter_printed_on && <p className="mt-1 text-sm text-neutral-600">Date on the letter: {formatDate(taxReturn.letter_printed_on)}</p>}
        {taxReturn.current_stage?.description && <p className="mt-2 text-sm leading-6 text-neutral-700">{taxReturn.current_stage.description}</p>}
      </div>

      <section aria-labelledby="portal-progress-title" className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
        <h2 id="portal-progress-title" className="text-lg font-bold text-neutral-950">Progress</h2>
        <PortalReturnStepper steps={taxReturn.progress} />
      </section>

      {actions.length > 0 && (
        <section aria-labelledby="portal-actions-title" className="space-y-2">
          <h2 id="portal-actions-title" className="text-lg font-bold text-neutral-950">
            {actions.every(isDoneItem) ? 'Documents update' : 'What you need to do'}
          </h2>
          <ul className="space-y-2">
            {actions.map((item) => {
              const received = isDoneItem(item);
              const Icon = received ? CircleCheck : CircleAlert;
              return (
                <li key={item.kind} className={`flex gap-3 rounded-xl border p-4 text-sm leading-6 ${received ? 'border-neutral-200 bg-white text-neutral-800' : 'border-warning-200 bg-warning-50 text-warning-950'}`}>
                  <Icon aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0" />
                  <span>
                    {item.message}
                    {item.kind === 'documents_needed' && item.upload_allowed && <span className="block">Use Send a document below.</span>}
                    {item.kind === 'bill_due' && <span className="block">See Your bill below.</span>}
                  </span>
                </li>
              );
            })}
          </ul>
        </section>
      )}

      <PortalDocumentRequests
        link={link}
        taxReturn={taxReturn}
        requests={requests}
        status={taxReturn.action_items.find(isRequestItem)}
        onUploaded={(result) => {
          setSent(result);
          // The row says so at once; the refresh brings the rest of the page along.
          setLoaded((current) => current && withAnswer(current, result));
          refreshReturn();
        }}
      />

      {taxReturn.bill && <PortalBill bill={taxReturn.bill} firmName={branding?.name ?? 'your tax preparer'} />}

      <PortalDocuments link={link} taxReturn={taxReturn} sent={sent} onDocumentsChanged={refreshReturn} />
    </div>
  );
}
