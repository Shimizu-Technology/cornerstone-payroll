import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ChevronRight, FileText, Inbox } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { useActingLink, useTaxPortalSession } from '@/components/tax-portal/TaxPortalSession';
import { billLine, isDoneItem, JURISDICTION_LABELS, PORTAL_RETURNS_PATH, portalPath, returnTitle } from '@/lib/tax-portal';
import { isViewOnlyLink, taxPortalApi, type TaxPortalReturn } from '@/services/tax-portal';

export function TaxPortalReturns(): ReactElement {
  const link = useActingLink();
  const { branding } = useTaxPortalSession();
  const [returns, setReturns] = useState<TaxPortalReturn[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    setReturns(undefined);
    taxPortalApi.returns(link.id, controller.signal)
      .then((value) => { if (!controller.signal.aborted) setReturns(value); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [link.id, attempt]);

  const returnsWaiting = (returns ?? []).filter((item) => (item.documents_waiting_count ?? 0) > 0);
  const waiting = returnsWaiting.reduce((total, item) => total + (item.documents_waiting_count ?? 0), 0);

  return (
    <div className="space-y-5">
      <div>
        <h1 className="font-display text-2xl font-extrabold text-neutral-950 sm:text-3xl">Your returns</h1>
        <p className="mt-1 text-sm leading-6 text-neutral-600">See where each return stands and send the documents your tax preparer asks for.</p>
      </div>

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
          <p className="mx-auto mt-1 max-w-md text-sm leading-6 text-neutral-600">
            {branding?.name ?? 'Your tax preparer'} will share your return here once they start working on it. You’ll get an email when it’s ready, unless you turned emails off in Settings.
          </p>
        </section>
      ) : (
        <>
        {returnsWaiting.length > 1 && !isViewOnlyLink(link) && (
          <Alert tone="warning">{waiting} things are waiting for you to send, on {returnsWaiting.length} returns.</Alert>
        )}
        <ul className="space-y-3">
          {returns.map((item) => {
            const bill = billLine(item.bill, branding?.name ?? 'your tax preparer');
            // What they owe has its own line, so it isn't said twice.
            const actions = item.action_items.filter((action) => action.kind !== 'bill_due');
            return (
              <li key={item.id}>
                <Link
                  to={portalPath(`${PORTAL_RETURNS_PATH}/${item.id}`, link.id)}
                  className="flex min-h-11 items-center gap-3 rounded-2xl border border-neutral-200 bg-white p-4 hover:border-primary-300 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:p-5"
                >
                  <FileText aria-hidden="true" className="h-5 w-5 shrink-0 text-neutral-500" />
                  <span className="min-w-0 flex-1">
                    <span className="block font-semibold text-neutral-950">{returnTitle(item)}</span>
                    <span className="mt-0.5 block text-sm text-neutral-600">
                      {item.agency_name ?? JURISDICTION_LABELS[item.jurisdiction] ?? item.jurisdiction} · {item.current_stage?.name ?? 'Not started'}
                    </span>
                    {bill && <span className="mt-0.5 block text-sm font-semibold text-neutral-900">{bill}</span>}
                    {actions.length > 0 && (
                      <span className="mt-2 flex flex-wrap gap-1.5">
                        {actions.map((action) => <Badge key={action.kind} variant={isDoneItem(action) ? 'outline' : 'warning'} wrap>{action.message}</Badge>)}
                      </span>
                    )}
                  </span>
                  <ChevronRight aria-hidden="true" className="h-5 w-5 shrink-0 text-neutral-500" />
                </Link>
              </li>
            );
          })}
        </ul>
        </>
      )}
    </div>
  );
}
