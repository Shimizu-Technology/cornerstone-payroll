import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { shortReturnTitle, taxClientPath, taxReturnPath } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail, type TaxReturnSummary } from '@/services/tax-practice';
import { HandOverDocumentsLink } from './HandOverDocumentsLink';
import { ReturnCard, WhenNear } from './ReturnCard';

const MOST = 6;

/** The client's other returns and letters, each with what it needs next, and the papers to hand over. */
export function TaxReturnAlsoFor({ taxReturn, name }: { taxReturn: TaxReturnDetail; name: string }): ReactElement {
  return (
    <ReturnCard part="also" title={`Also for ${name}`}>
      <WhenNear label="Show their other returns"><OtherReturns taxReturn={taxReturn} /></WhenNear>
      <div className="mt-2"><HandOverDocumentsLink clientId={taxReturn.tax_client_id} returnId={taxReturn.id} /></div>
    </ReturnCard>
  );
}

function OtherReturns({ taxReturn }: { taxReturn: TaxReturnDetail }): ReactElement {
  const [others, setOthers] = useState<TaxReturnSummary[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const { id, tax_client_id: clientId } = taxReturn;

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    taxPracticeApi.listClientReturns(clientId, controller.signal)
      .then((page) => { if (!controller.signal.aborted) setOthers(page.returns.filter((item) => item.id !== id)); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [clientId, id, attempt]);

  if (failed) {
    return (
      <Alert tone="error" className="mt-2 space-y-2">
        <p>Their other returns couldn’t be loaded.</p>
        <Button type="button" variant="outline" size="sm" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
      </Alert>
    );
  }
  if (!others) return <WorkspaceLoader label="Loading their other returns" minHeightClassName="min-h-10" />;
  if (others.length === 0) return <p className="text-sm text-neutral-600">No other returns or letters.</p>;
  return <>
    <ul aria-label="Other returns and letters" className="divide-y divide-neutral-200">
      {others.slice(0, MOST).map((item) => (
        <li key={item.id}>
          <Link to={taxReturnPath(item.id)} className="group flex min-h-11 flex-col justify-center rounded py-1.5 text-sm focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
            <span className="font-semibold text-primary-800 underline-offset-4 wrap-anywhere group-hover:underline">{shortReturnTitle(item)}</span>
            <span className="text-neutral-600 wrap-anywhere">{item.next_step?.text ?? item.stage?.name ?? 'Not in a stage yet'}</span>
          </Link>
        </li>
      ))}
    </ul>
    {others.length > MOST && (
      <Link to={taxClientPath(clientId, 'returns')} className="inline-flex min-h-11 items-center rounded text-sm font-semibold text-primary-800 underline underline-offset-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">See all {others.length}</Link>
    )}
  </>;
}
