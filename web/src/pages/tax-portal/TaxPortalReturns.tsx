import { useEffect, useState, type ReactElement } from 'react';
import { Link, Navigate, useSearchParams } from 'react-router';
import { ChevronDown, ChevronRight, Inbox } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { ALL_RETURNS, billLine, PORTAL_RETURNS_PATH, portalPath } from '@/lib/tax-portal';
import { taxPortalApi, type TaxPortalReturn } from '@/services/tax-portal';

function ReturnRow({ item, linkId, firmName }: { item: TaxPortalReturn; linkId: number; firmName: string }): ReactElement {
  const bill = billLine(item.bill, firmName);
  return (
    <li>
      <Link
        to={portalPath(`${PORTAL_RETURNS_PATH}/${item.id}`, linkId)}
        className={`flex min-h-11 items-center gap-3 rounded-2xl border bg-white p-4 hover:border-primary-300 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:p-5 ${item.action_needed ? 'border-primary-300' : 'border-neutral-200'}`}
      >
        <span className="min-w-0 flex-1 [overflow-wrap:anywhere]">
          <span className="block text-sm font-semibold text-neutral-600">{item.title}</span>
          <span className="mt-0.5 block text-lg font-bold leading-snug text-neutral-950">{item.headline}</span>
          {bill && <span className="mt-1 block text-sm text-neutral-700">{bill}</span>}
        </span>
        <ChevronRight aria-hidden="true" className="h-5 w-5 shrink-0 text-neutral-500" />
      </Link>
    </li>
  );
}

/** Each return in one line. With a single one still open there is nothing to choose, so that one opens. */
export function TaxPortalReturns(): ReactElement {
  const link = useActingLink();
  const { branding } = useTaxPortalSession();
  const [params] = useSearchParams();
  const [returns, setReturns] = useState<TaxPortalReturn[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const firmName = branding?.name ?? 'our office';

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    setReturns(undefined);
    taxPortalApi.returns(link.id, controller.signal)
      .then((value) => { if (!controller.signal.aborted) setReturns(value); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [link.id, attempt]);

  const open = (returns ?? []).filter((item) => !item.finished).sort((a, b) => Number(b.action_needed) - Number(a.action_needed));
  const finished = (returns ?? []).filter((item) => item.finished);
  if (open.length === 1 && params.get('all') !== ALL_RETURNS.all) {
    return <Navigate to={portalPath(`${PORTAL_RETURNS_PATH}/${open[0].id}`, link.id)} replace />;
  }

  return (
    <div className="mx-auto max-w-2xl space-y-5">
      <h1 className="font-display text-2xl font-extrabold text-neutral-950 sm:text-3xl">Your returns</h1>

      {failed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Your returns couldn’t be loaded. Check your internet connection and try again.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !returns ? (
        <LoadingRegion label="Loading your returns" className="space-y-3">
          <Skeleton className="h-20 w-full" />
          <Skeleton className="h-20 w-full" />
        </LoadingRegion>
      ) : returns.length === 0 ? (
        <section aria-labelledby="no-returns-title" className="rounded-2xl border border-dashed border-neutral-300 bg-white p-6 text-center">
          <Inbox aria-hidden="true" className="mx-auto h-8 w-8 text-neutral-500" />
          <h2 id="no-returns-title" className="mt-3 text-lg font-bold text-neutral-950">No returns to show yet</h2>
          <p className="mx-auto mt-1 max-w-md text-base leading-7 text-neutral-600">
            {branding?.name ?? 'Our office'} will share your return here once we start working on it. If you have questions, call us.
          </p>
        </section>
      ) : (
        <>
          {open.length > 0
            ? <ul aria-label="Returns we’re working on" className="space-y-3">{open.map((item) => <ReturnRow key={item.id} item={item} linkId={link.id} firmName={firmName} />)}</ul>
            : <p className="text-base leading-7 text-neutral-700">Nothing for you to do right now.</p>}
          {finished.length > 0 && (
            <details className="group" open={open.length === 0}>
              <summary className="flex min-h-11 cursor-pointer list-none items-center gap-2 rounded-xl font-semibold text-neutral-800 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 [&::-webkit-details-marker]:hidden">
                <ChevronDown aria-hidden="true" className="h-5 w-5 shrink-0 -rotate-90 transition-transform group-open:rotate-0 motion-reduce:transition-none" />
                Finished ({finished.length})
              </summary>
              <ul aria-label="Finished returns" className="mt-2 space-y-3">
                {finished.map((item) => <ReturnRow key={item.id} item={item} linkId={link.id} firmName={firmName} />)}
              </ul>
            </details>
          )}
        </>
      )}
    </div>
  );
}
