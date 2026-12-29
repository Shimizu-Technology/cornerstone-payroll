import { useCallback, useEffect, useRef, useState } from 'react';
import { Link } from 'react-router';
import { Button } from '@/components/ui/button';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import {
  employeeAppRolloutApi, formatEmployeeAppDate, groupGone, inviteOutcomeMessage, type InviteBatch,
} from '@/services/employee-app-rollout-api';
import { UNCONFIRMED_AFTER_MS } from './useRowInvites';

const POLL_MS = 3_000;
const textLink = 'inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-2 [overflow-wrap:anywhere]';
const problem = (outcome: InviteBatch['results'][number]['outcome']) => outcome === 'error' || outcome === 'failed' || outcome === 'skipped';

// A group of email invites going out in the background. While it runs, the
// page checks its progress every few seconds; when it ends, the rollout
// reloads so everyone's status is current. If the group can't be read for
// UNCONFIRMED_AFTER_MS it stops saying "Sending", by the same rule as a row
// invite (useRowInvites), so the row and this panel never disagree.
export function InviteGroupProgress({ batch: initial, companyId, audience, recordPath, onFinished, onRead, onGone, onUnconfirmed, onHide }: {
  batch: InviteBatch;
  companyId: number;
  audience: 'admin' | 'client';
  recordPath: (employeeId: number) => string;
  onFinished: (batch: InviteBatch) => void;
  /** The group was read: the page passes it to the rows, so both show the same thing. */
  onRead?: (batch: InviteBatch) => void;
  /** The server no longer has this group. */
  onGone?: (batchId: number) => void;
  /** The group couldn't be read for a while (true), or was read again (false), so the page around it says the same. */
  onUnconfirmed?: (unconfirmed: boolean) => void;
  onHide: () => void;
}) {
  const [batch, setBatch] = useState(initial);
  const finishedRef = useRef(initial.state !== 'running');
  // The group on screen now: an answer about an earlier one is dropped.
  const shownId = useRef(initial.id);
  // When the group was last read (or shown); unconfirmed once that's too long ago.
  const [readAt, setReadAt] = useState(() => Date.now());
  const [unconfirmed, setUnconfirmed] = useState(false);
  const [checking, setChecking] = useState(false);
  useEffect(() => {
    setBatch(initial);
    finishedRef.current = initial.state !== 'running';
    shownId.current = initial.id;
    setReadAt(Date.now());
    setUnconfirmed(false);
  }, [initial]);

  const read = useCallback(async (signal?: AbortSignal) => {
    let data: InviteBatch;
    try {
      ({ data } = await employeeAppRolloutApi(companyId, audience).group(batch.id, signal));
    } catch (caught) {
      if (finishedRef.current || shownId.current !== batch.id) return;
      if (!onGone || !groupGone(caught)) throw caught;
      onGone(batch.id);
      return;
    }
    // A row read the end of this group while this answer was on its way: it's old news.
    if (finishedRef.current || shownId.current !== batch.id) return;
    setBatch(data);
    onRead?.(data);
    setReadAt(Date.now());
    setUnconfirmed(false);
    if (data.state !== 'running' && !finishedRef.current) {
      finishedRef.current = true;
      onFinished(data);
    }
  }, [audience, batch.id, companyId, onFinished, onGone, onRead]);

  useLiveRefresh({
    intervalMs: POLL_MS,
    // Like the row, it stops checking once unconfirmed; Check again reads once more.
    enabled: batch.state === 'running' && !unconfirmed,
    resetKey: batch.id,
    onRefresh: read,
  });

  useEffect(() => {
    if (batch.state !== 'running' || unconfirmed) return;
    const timer = setTimeout(() => setUnconfirmed(true), Math.max(0, readAt + UNCONFIRMED_AFTER_MS - Date.now()));
    return () => clearTimeout(timer);
  }, [batch.state, readAt, unconfirmed]);

  const checkAgain = async () => {
    setChecking(true);
    try { await read(); } catch { /* still unconfirmed */ } finally { setChecking(false); }
  };

  const resend = batch.operation === 'resend';
  const problems = batch.results.filter((row) => problem(row.outcome));
  const skipped = batch.results.filter((row) => row.outcome === 'already_sent');
  const others = batch.results.filter((row) => !problem(row.outcome) && row.outcome !== 'already_sent');
  const sentShown = others.length < batch.sent ? `${others.length} most recent shown` : null;
  const percent = batch.total ? Math.round((batch.done / batch.total) * 100) : 100;
  const stillUnread = unconfirmed && batch.state === 'running';
  useEffect(() => { onUnconfirmed?.(stillUnread); }, [onUnconfirmed, stillUnread]);
  const heading = stillUnread
    ? (resend ? 'We couldn’t confirm these resends' : 'We couldn’t confirm these invites')
    : batch.state === 'running'
    ? (resend ? 'Resending invites' : 'Sending invites')
    : batch.state === 'stopped' ? 'These invites stopped before they finished' : (resend ? 'Resends finished' : 'Invites finished');

  return (
    <section aria-label="Invite progress" className="space-y-3 rounded-xl border border-neutral-200 bg-white p-4">
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="min-w-0 space-y-1">
          <h3 className="font-semibold text-neutral-950">{heading}</h3>
          <p className="text-sm text-neutral-600">
            {batch.started_by ? `Started by ${batch.started_by}, ` : 'Started '}{formatEmployeeAppDate(batch.started_at, true)} (Guam time).
            {batch.state === 'running' && !stillUnread && ' You can leave this page. Invites keep going.'}
          </p>
        </div>
        {batch.state !== 'running' && <Button type="button" variant="ghost" size="sm" onClick={onHide}>Hide</Button>}
      </div>
      <div className="space-y-1.5">
        <div role="progressbar" aria-label={heading} aria-valuemin={0} aria-valuemax={batch.total} aria-valuenow={batch.done}
          className="h-2 overflow-hidden rounded-full bg-neutral-100">
          <div className="h-full rounded-full bg-primary-600 transition-[width] duration-300 ease-out motion-reduce:transition-none" style={{ width: `${percent}%` }} />
        </div>
        <p role="status" aria-live="polite" className="text-sm text-neutral-800">
          <span className="tabular-nums">{batch.done}</span> of <span className="tabular-nums">{batch.total}</span> done
          {' · '}<span className="tabular-nums">{batch.sent}</span> sent
          {(batch.already_sent ?? 0) > 0 && <> · <span className="tabular-nums">{batch.already_sent}</span> skipped</>}
          {batch.problems > 0 && <> · <span className="tabular-nums text-danger-700">{batch.problems}</span> need a look</>}
        </p>
        {stillUnread && (
          <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
            <p className="text-sm text-warning-800">We couldn’t confirm these were sent. Refresh the page to check.</p>
            <Button type="button" size="sm" variant="outline" loading={checking} onClick={() => void checkAgain()}>Check again</Button>
          </div>
        )}
        {batch.state === 'stopped' && (
          <p className="text-sm text-neutral-700">
            {batch.total - batch.done} {batch.total - batch.done === 1 ? 'person didn’t' : 'people didn’t'} get an invite yet.
            Use the same button again to send the rest. Anyone who got an invite in the last hour is skipped.
          </p>
        )}
      </div>
      {problems.length > 0 && (
        <div className="space-y-1">
          <h4 className="text-sm font-semibold text-neutral-900">Need a look ({problems.length})</h4>
          <ResultList rows={problems} recordPath={recordPath} tone="problem" />
        </div>
      )}
      {skipped.length > 0 && (
        <details className="rounded-xl border border-neutral-200 px-3">
          <summary className="min-h-11 cursor-pointer py-3 text-sm font-semibold text-neutral-800">Skipped ({skipped.length})</summary>
          <ResultList rows={skipped} recordPath={recordPath} tone="ok" />
        </details>
      )}
      {others.length > 0 && (
        <details className="rounded-xl border border-neutral-200 px-3">
          <summary className="min-h-11 cursor-pointer py-3 text-sm font-semibold text-neutral-800">
            {resend ? 'Resent' : 'Sent'} ({batch.sent}){sentShown && <span className="font-normal text-neutral-600">, {sentShown}</span>}
          </summary>
          <ResultList rows={others} recordPath={recordPath} tone="ok" />
        </details>
      )}
    </section>
  );
}

function ResultList({ rows, recordPath, tone }: {
  rows: InviteBatch['results'];
  recordPath: (employeeId: number) => string;
  tone: 'problem' | 'ok';
}) {
  return (
    <ul className="max-h-64 divide-y divide-neutral-100 overflow-y-auto">
      {rows.map((row) => (
        <li key={row.id} className="py-1.5 text-sm [overflow-wrap:anywhere]">
          <Link className={textLink} to={recordPath(row.id)}>{row.name}</Link>
          <p className={tone === 'problem' ? 'text-danger-700' : 'text-neutral-600'}>{inviteOutcomeMessage(row)}</p>
        </li>
      ))}
    </ul>
  );
}
