import { useEffect, useRef, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Button } from '@/components/ui/button';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { FilterChip } from '../FilterChipRow';
import { taxClientPath } from '@/lib/tax-practice';
import { PORTAL_INVITE_REASON_TEXT, PORTAL_INVITE_STOP_TEXT } from '@/lib/tax-portal-invites';
import { formatGuamDateTime } from '@/lib/utils';
import {
  portalInvitesApi, type PortalInviteBatch, type PortalInviteOutcome, type PortalInviteResult,
} from '@/services/tax-portal-invites';
import { TaxDialog } from '../TaxFormParts';

const POLL_MS = 3000;
const DISMISSED_KEY = 'tax-portal-invites:dismissed';

const OUTCOME_FILTERS: { value: PortalInviteOutcome | 'all'; label: string }[] = [
  { value: 'all', label: 'All' },
  { value: 'failed', label: 'Couldn’t send' },
  { value: 'skipped', label: 'Skipped' },
  { value: 'sent', label: 'Sent' },
];

function readDismissed(): number | null {
  try {
    const value = Number(globalThis.sessionStorage?.getItem(DISMISSED_KEY));
    return Number.isInteger(value) && value > 0 ? value : null;
  } catch {
    return null;
  }
}

function OutcomeBadge({ row }: { row: PortalInviteResult }): ReactElement {
  if (row.outcome === 'sent') return <Badge variant="success">{row.template === 'carried_over' ? 'Sent (moved portal)' : 'Sent'}</Badge>;
  if (row.outcome === 'skipped') return <Badge>Skipped</Badge>;
  return <Badge variant="danger">Couldn’t send</Badge>;
}

function ResultsDialog({ batch, open, onClose }: { batch: PortalInviteBatch; open: boolean; onClose: () => void }): ReactElement {
  const [tab, setTab] = useState<PortalInviteOutcome | 'all'>('all');
  const [page, setPage] = useState(1);
  const [rows, setRows] = useState<PortalInviteResult[]>();
  const [total, setTotal] = useState(0);
  const [perPage, setPerPage] = useState(100);
  const [failed, setFailed] = useState(false);

  useEffect(() => { setPage(1); }, [tab]);
  useEffect(() => {
    if (!open) return undefined;
    const controller = new AbortController();
    setRows(undefined);
    setFailed(false);
    portalInvitesApi.show(batch.id, { outcome: tab === 'all' ? undefined : tab, page }, controller.signal)
      .then((result) => {
        if (controller.signal.aborted) return;
        setRows(result.results);
        setTotal(result.meta.total);
        setPerPage(result.meta.per_page);
      })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [open, batch.id, batch.done, tab, page]);

  const pages = Math.max(1, Math.ceil(total / perPage));
  return (
    <TaxDialog open={open} onOpenChange={(next) => { if (!next) onClose(); }} wide title="Portal invite results"
      description={`Started ${formatGuamDateTime(batch.started_at)} by ${batch.started_by}. Problems are listed first.`}
      footer={<Button type="button" onClick={onClose}>Done</Button>}>
      <div className="space-y-3">
        <div role="group" aria-label="Show results" className="flex gap-2 overflow-x-auto pb-1">
          {OUTCOME_FILTERS.map((option) => (
            <FilterChip key={option.value} label={option.label} active={tab === option.value} onClick={() => setTab(option.value)} />
          ))}
        </div>
        {failed ? <Alert tone="error">Results couldn’t be loaded. Try again in a moment.</Alert>
          : !rows ? <p role="status" className="text-sm text-neutral-600">Loading results…</p>
            : rows.length === 0 ? <p className="text-sm text-neutral-600">Nothing here yet.</p> : (
              <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
                {rows.map((row) => (
                  <li key={row.tax_client_id} className="flex flex-col gap-1 px-3 py-2.5 sm:flex-row sm:items-center sm:justify-between">
                    <Link to={taxClientPath(row.tax_client_id)} className="min-w-0 truncate font-semibold text-primary-800 underline-offset-4 hover:underline">{row.display_name}</Link>
                    <span className="flex flex-wrap items-center gap-2 text-sm text-neutral-600">
                      {row.reason && <span>{PORTAL_INVITE_REASON_TEXT[row.reason] ?? row.reason}</span>}
                      <OutcomeBadge row={row} />
                    </span>
                  </li>
                ))}
              </ul>
            )}
        {pages > 1 && (
          <div className="flex items-center justify-between gap-2 text-sm text-neutral-600">
            <span>Page {page} of {pages}</span>
            <span className="flex gap-2">
              <Button type="button" variant="outline" disabled={page <= 1} onClick={() => setPage(page - 1)}>Previous</Button>
              <Button type="button" variant="outline" disabled={page >= pages} onClick={() => setPage(page + 1)}>Next</Button>
            </span>
          </div>
        )}
      </div>
    </TaxDialog>
  );
}

/**
 * The newest group of portal invites (from the last day): progress while it
 * sends, then a summary. Polls while it runs; onChanged fires as results
 * arrive, so the list can refresh its portal statuses.
 */
export function PortalInviteProgress({ started, onChanged }: {
  /** A batch this page just started; shown at once. */
  started?: PortalInviteBatch | null;
  onChanged?: () => void;
}): ReactElement | null {
  const [batch, setBatch] = useState<PortalInviteBatch | null>(null);
  const [dismissed, setDismissed] = useState<number | null>(readDismissed);
  const [showResults, setShowResults] = useState(false);
  // The batch and progress the list last refreshed for. A batch this page
  // just started is seeded with done -1, so its first poll always refreshes
  // the list: even one that finished before that poll, or a replayed start
  // that had already made progress.
  const seen = useRef<{ id: number; done: number } | null>(null);
  const onChangedRef = useRef(onChanged);
  useEffect(() => { onChangedRef.current = onChanged; });

  useEffect(() => { if (started) setBatch(started); }, [started]);

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const controller = new AbortController();
    if (started) seen.current = { id: started.id, done: -1 };
    const load = () => {
      portalInvitesApi.latest(controller.signal)
        .then((result) => {
          if (controller.signal.aborted) return;
          const next = result.batch;
          setBatch(next);
          const before = seen.current;
          if (next && before && (next.id !== before.id || next.done !== before.done)) onChangedRef.current?.();
          seen.current = next ? { id: next.id, done: next.done } : null;
          if (result.batch?.state === 'running') timer = setTimeout(load, POLL_MS);
        })
        .catch(() => { if (!controller.signal.aborted) timer = setTimeout(load, POLL_MS * 3); });
    };
    load();
    return () => { controller.abort(); if (timer) clearTimeout(timer); };
    // Restarts only for a newly started batch, not a re-render of the same one.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [started?.id]);

  if (!batch || batch.id === dismissed) return null;

  const running = batch.state === 'running';
  const percent = batch.total > 0 ? Math.round((batch.done / batch.total) * 100) : 0;
  const dismiss = () => {
    setDismissed(batch.id);
    try { globalThis.sessionStorage?.setItem(DISMISSED_KEY, String(batch.id)); } catch { /* the card just comes back */ }
  };

  return (
    <section aria-labelledby="portal-invite-progress-title" className="rounded-2xl border border-neutral-200 bg-white p-4">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0 space-y-1">
          <h2 id="portal-invite-progress-title" className="text-base font-bold text-neutral-950">
            {running ? 'Sending portal invites' : batch.state === 'stopped' ? 'Portal invites stopped' : 'Portal invites sent'}
          </h2>
          <p className="text-sm text-neutral-600" aria-live="polite">
            {running ? `${batch.done.toLocaleString()} of ${batch.total.toLocaleString()} done` : `${batch.done.toLocaleString()} of ${batch.total.toLocaleString()} handled`}
            {' · '}{batch.sent.toLocaleString()} sent · {batch.skipped.toLocaleString()} skipped · {batch.failed.toLocaleString()} couldn’t send
          </p>
        </div>
        <div className="flex shrink-0 flex-col gap-2 sm:flex-row">
          <Button type="button" variant="outline" onClick={() => setShowResults(true)}>See results</Button>
          {!running && <Button type="button" variant="ghost" onClick={dismiss}>Dismiss</Button>}
        </div>
      </div>
      {running && (
        <div className="mt-3 h-2 overflow-hidden rounded-full bg-neutral-100" role="progressbar" aria-label="Portal invites sent"
          aria-valuemin={0} aria-valuemax={100} aria-valuenow={percent}>
          <div className="h-full rounded-full bg-primary-600 transition-[width] duration-500 motion-reduce:transition-none" style={{ width: `${percent}%` }} />
        </div>
      )}
      {batch.state === 'stopped' && (
        <p className="mt-2 text-sm text-neutral-700">
          {(batch.stopped_reason && PORTAL_INVITE_STOP_TEXT[batch.stopped_reason]) || 'It stopped before every client was handled.'} You can start again; clients who already got an invite are skipped.
        </p>
      )}
      <ResultsDialog batch={batch} open={showResults} onClose={() => setShowResults(false)} />
    </section>
  );
}
