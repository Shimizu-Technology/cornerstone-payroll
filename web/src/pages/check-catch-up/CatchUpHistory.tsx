import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { Link } from 'react-router';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { formatCurrency, formatDate, formatGuamDate } from '@/lib/utils';
import { catchUps, confirmedByLabel, failure, paidDateWords, paymentLink, type Receipt } from './catchUps';

export function CatchUpHistory({ companyId, results, resultsHeading }: { companyId: number; results: Receipt[]; resultsHeading: ReactNode }) {
  const [history, setHistory] = useState<Receipt[]>();
  const [problem, setProblem] = useState<ReturnType<typeof failure>>();
  const [reload, setReload] = useState(0);
  const [reversed, setReversed] = useState<Record<number, Receipt>>({});

  useEffect(() => {
    const request = new AbortController();
    catchUps.history(companyId, request.signal).then(records => {
      if (!request.signal.aborted) setHistory(records);
    }).catch(error => {
      if (!request.signal.aborted) setProblem(failure(error));
    });
    return () => request.abort();
  }, [companyId, reload]);

  // The history lists reversed catch-ups too; a reversal made here shows
  // at once, without reloading. Never persist payment data in browser storage.
  const created = new Set(results.map(record => record.id));
  const earlier = history?.filter(record => !created.has(record.id));
  const list = (records: Receipt[]) => (
    <ul className="divide-y divide-neutral-200">
      {records.map(record => (
        <HistoryItem key={record.id} companyId={companyId} record={reversed[record.id] ?? record}
          onReversed={receipt => setReversed(previous => ({ ...previous, [receipt.id]: receipt }))} />
      ))}
    </ul>
  );
  return <>
    {results.length > 0 && <Card className="p-4 sm:p-5">
      {resultsHeading}
      {list(results)}
    </Card>}
    <Card className="p-4 sm:p-5">
      <h2 className="text-lg font-bold">{results.length ? 'Earlier catch-ups' : 'Catch-up history'}</h2>
      <p className="mt-1 text-sm text-neutral-600">Every catch-up for this company, newest first. Reversed catch-ups stay listed, marked Reversed.</p>
      {problem ? <div role="alert" className="mt-3 text-sm text-danger-700">
        <p>{problem.message}</p>
        <Button variant="outline" onClick={() => {
          if (problem.action === 'refresh') window.location.reload();
          else { setProblem(undefined); setReload(reload + 1); }
        }}>{problem.action === 'refresh' ? 'Refresh and retry' : 'Retry history'}</Button>
      </div> : !earlier ? <p role="status">Loading history…</p> : earlier.length ? list(earlier)
        : <p className="mt-4 text-sm">No {results.length ? 'earlier ' : ''}catch-ups yet.</p>}
    </Card>
  </>;
}

function HistoryItem({ companyId, record, onReversed }: {
  companyId: number; record: Receipt; onReversed: (receipt: Receipt) => void;
}) {
  const [reason, setReason] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<ReturnType<typeof failure>>();
  const { payment, non_employee_check_id: paymentId } = record;
  const reverseButton = useRef<HTMLButtonElement>(null);
  const open = reason !== null;
  const wasOpen = useRef(false);

  useLayoutEffect(() => {
    if (wasOpen.current && !open) reverseButton.current?.focus({ preventScroll: true });
    wasOpen.current = open;
  }, [open]);

  async function reverse() {
    if (!reason?.trim() || busy) return;
    setProblem(undefined);
    setBusy(true);
    try {
      const receipt = await catchUps.reverse(companyId, record.id, reason.trim());
      onReversed({ ...record, ...receipt });
    } catch (error) {
      setProblem(failure(error));
    } finally {
      setBusy(false);
    }
  }

  return (
    <li className="space-y-2 py-3 text-sm [overflow-wrap:anywhere]">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
        <div className="min-w-0">
          <div className="flex flex-wrap items-center gap-x-2">
            <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2"
              to={paymentLink(paymentId)}>
              {payment.check_number ? '#' + payment.check_number : 'Payment ' + paymentId} · {payment.payable_to} · {formatCurrency(payment.amount)}
            </Link>
            {record.reversed_at && <Badge variant="warning">Reversed</Badge>}
          </div>
          <p>{paidDateWords(record.assumed_date, record.default_date)} · Recorded {formatGuamDate(record.created_at)}</p>
          <p className="text-neutral-600">Confirmed by {confirmedByLabel(record.confirmed_by)} · {record.note}</p>
        </div>
        {!record.reversed_at && reason === null && <Button ref={reverseButton} variant="outline" onClick={() => setReason('')}>Reverse catch-up</Button>}
      </div>
      <div role="status" className={record.reversed_at ? undefined : 'sr-only'}>
        {record.reversed_at && <p className="font-semibold text-neutral-700">Reversed {formatGuamDate(record.reversed_at)} · {record.reversal_reason}</p>}
      </div>
      {!record.reversed_at && reason !== null && (
        <div className="space-y-3 rounded-xl border border-danger-200 bg-danger-50 p-4">
          <p>This returns the check to unpaid{record.original_date ? ' with its original date of ' + formatDate(record.original_date) : ' with no payment date'} and removes any FIT link created by this catch-up. No money moves.</p>
          <Input autoFocus label="Reversal reason (required)" value={reason} disabled={busy} onChange={event => setReason(event.target.value)} />
          <div className="flex flex-col gap-2 sm:flex-row">
            {problem?.action === 'refresh' ? <Button onClick={() => window.location.reload()}>Refresh and retry</Button> :
              <Button variant="danger" loading={busy} loadingLabel="Reversing…" disabled={!reason.trim()} onClick={reverse}>Confirm reversal</Button>}
            <Button variant="secondary" disabled={busy} onClick={() => { setReason(null); setProblem(undefined); }}>Cancel</Button>
          </div>
          {problem && <p role="alert" className="text-danger-800">{problem.message}</p>}
        </div>
      )}
    </li>
  );
}
