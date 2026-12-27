import { useEffect, useRef, useState, type ReactElement } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';
import { newRequestKey } from '@/services/employee-app-rollout-api';
import {
  sendStartFormsBatch,
  type FormsAudience,
  type FormsBatch,
  type FormsBatchPreview,
  type StartFormsBatchBody,
  onboardingFormsApi,
} from '@/services/onboarding-forms-api';
import { W4_ROUTE_RECHECK, w4RouteLabel, w4RouteSentence } from './w4-route';
import { useFirmName } from '@/hooks/useFirmName';

// Review and send W-4s and W-9s together from the forms tracker. Employees get
// a W-4 invite and contractors a W-9 link, each at the email on file. A company
// runs one batch at a time, so the W-9s start once the W-4s have gone out.

// 'unknown': a start request got no clear answer (a dropped connection or a server error). Try again replays it.
type Phase = 'review' | 'w4' | 'waiting' | 'w9' | 'done' | 'unknown';

const WAIT_POLL_MS = 2_000;
// Past this, the W-4s are still going out and the W-9s are left for the sender to start.
const WAIT_LIMIT_MS = 5 * 60_000;
// A failed status check is retried this many times before the dialog stops waiting.
const POLL_RETRIES = 3;

const plural = (count: number, noun: string) => `${count} ${noun}${count === 1 ? '' : 's'}`;

type Missed = { name: string; why: string };

/** People named in a message, at most five, then how many more. */
function nameList(missed: Missed[]): string {
  const names = missed.slice(0, 5).map((row) => `${row.name} (${row.why})`);
  const more = missed.length > names.length ? `, and ${missed.length - names.length} more` : '';
  return `${names.join(', ')}${more}`;
}

/**
 * People the batch left out when it started that the review didn't: the start checks everyone again and can drop
 * someone who stopped qualifying after the review, and still starts the rest.
 */
function leftOutAtStart(batch: FormsBatch, reviewed: Set<number>): Missed[] {
  return (batch.excluded ?? []).filter((row) => !reviewed.has(row.employee_id))
    .map((row) => ({ name: row.name, why: `left out: ${row.reason}` }));
}

/** Who a finished batch didn't reach: failed or skipped sends, and anyone left out at the start. */
function batchMissed(batch: FormsBatch, reviewed: Set<number>): Missed[] {
  const failed = (batch.results ?? []).filter((row) => row.status === 'failed' || row.status === 'skipped')
    .map((row) => ({ name: row.name, why: row.status === 'failed' ? 'failed' : 'skipped' }));
  return [...failed, ...leftOutAtStart(batch, reviewed)];
}

/** Why waiting on the W-4 batch stopped: it ended (finished or cancelled), took too long, or couldn't be checked. */
type Waited = { batch: FormsBatch } | { timedOut: true } | { pollError: string } | { closed: true };

/**
 * What a start request came back with. Only a clear answer from the server (a 4xx with its reason, or a cancelled
 * sign-in check) means nothing started. A dropped connection, a server error or an empty reply leaves it unknown.
 */
type Started = { batch: FormsBatch } | { refused: string; status?: number } | { unknown: string };

type Kind = 'W-4' | 'W-9';
type Notice = { tone: 'success' | 'warning'; text: string };
/** What the W-4 part did: how many went out or are going, who it missed, and one sentence for later messages. */
type W4Outcome = { sent: number; missing: Missed[]; said: string; finished: boolean };

export function SendFormsDialog({
  w4Ids, w9Ids, api, companyId, audience, formYear, onClose, onFinished, onRefresh, pollMs = WAIT_POLL_MS, waitLimitMs = WAIT_LIMIT_MS,
}: {
  w4Ids: number[]; w9Ids: number[]; api: ReturnType<typeof onboardingFormsApi>; companyId: number; audience: FormsAudience;
  formYear: number | null; onClose: () => void; onFinished: (notice: { tone: 'success' | 'warning'; text: string }) => void;
  /** Reload the tracker behind the dialog, so it shows whatever did start. */
  onRefresh?: () => void;
  pollMs?: number; waitLimitMs?: number;
}): ReactElement {
  const firm = useFirmName();
  const [snapshot] = useState(() => ({ w4: [...w4Ids], w9: [...w9Ids] }));
  const [w4Preview, setW4Preview] = useState<FormsBatchPreview | null>(null);
  const [w9Preview, setW9Preview] = useState<FormsBatchPreview | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [confirmed, setConfirmed] = useState(false);
  const [phase, setPhase] = useState<Phase>('review');
  const w4Key = useRef(newRequestKey());
  const w9Key = useRef(newRequestKey());
  const mounted = useRef(true);
  // Set before the first await, so a second click can't start a second send.
  const inFlight = useRef(false);
  // A W-4 batch that finished: kept across Try again, so a retry only starts the W-9s.
  const w4Done = useRef<W4Outcome | null>(null);
  // Which kinds had a start with no clear answer: a later refusal of the same request can't prove nothing started.
  const hadUnknown = useRef<Record<Kind, boolean>>({ 'W-4': false, 'W-9': false });
  // The status check in flight, aborted when the dialog closes.
  const pollAbort = useRef<AbortController | null>(null);
  const [w9Reload, setW9Reload] = useState(0);
  const [reloadingW9, setReloadingW9] = useState(false);
  const sendWithStepUp = useOptionalStepUpRequest(
    (token: string, body: StartFormsBatchBody) => sendStartFormsBatch(token, companyId, audience, body),
    { notifyMfaRequired: false },
  );

  useEffect(() => {
    mounted.current = true;
    let current = true;
    Promise.all([api.preview(snapshot.w4), api.previewW9(snapshot.w9)]).then(([w4, w9]) => {
      if (!current) return;
      setW4Preview(w4.data);
      setW9Preview(w9.data);
    }, (caught: unknown) => {
      if (current) setError(caught instanceof Error ? caught.message : 'Could not prepare the review.');
    });
    return () => { current = false; mounted.current = false; pollAbort.current?.abort(); };
  }, [api, snapshot]);

  // After a W-9 start is refused because the list changed or the review expired: a fresh list needs a fresh check.
  useEffect(() => {
    if (w9Reload === 0) return undefined;
    let current = true;
    api.previewW9(snapshot.w9).then(({ data }) => {
      if (!current) return;
      setConfirmed(false);
      setW9Preview(data);
      setReloadingW9(false);
    }, (caught: unknown) => {
      if (!current) return;
      setError(caught instanceof Error ? caught.message : 'Could not prepare the review.');
      setReloadingW9(false);
    });
    return () => { current = false; };
  }, [api, snapshot, w9Reload]);

  const w4Count = w4Preview?.recipients.length ?? 0;
  const w9Count = w9Preview?.recipients.length ?? 0;
  const total = w4Count + w9Count;
  const busy = phase === 'w4' || phase === 'waiting' || phase === 'w9';
  const both = w4Count > 0 && w9Count > 0;
  const ready = Boolean(w4Preview && w9Preview);
  // Each kind has its own daily limit. Refuse before anything is sent rather than let the second half fail.
  const overLimit = [
    w4Preview && w4Count > w4Preview.daily_remaining
      ? `Only ${plural(w4Preview.daily_remaining, 'more W-4 invite')} can go out today, and this review has ${w4Count}.` : null,
    w9Preview && w9Count > w9Preview.daily_remaining
      ? `Only ${plural(w9Preview.daily_remaining, 'more W-9 invite')} can go out today, and this review has ${w9Count}.` : null,
  ].filter((line): line is string => Boolean(line));
  const canSend = ready && total > 0 && (w9Count === 0 || confirmed) && (phase === 'review' || phase === 'unknown')
    && overLimit.length === 0;
  const routeSentence = w4Preview ? w4RouteSentence(w4Preview.recipients.map((row) => row.route)) : null;

  async function start(body: StartFormsBatchBody): Promise<Started> {
    let response: Response;
    try {
      response = await sendWithStepUp(body);
    } catch (caught) {
      if (isReverificationCancelledError(caught)) return { refused: 'Sign-in check cancelled.' };
      return { unknown: caughtMessage(caught, 'The connection was interrupted.') };
    }
    const payload: unknown = await response.json().catch(() => null);
    if (response.ok) {
      const batch = (payload as { data?: FormsBatch } | null)?.data;
      return batch ? { batch } : { unknown: 'The server sent back an empty reply.' };
    }
    // A refusal always says why. Anything else may have started before it failed.
    const reason = stepUpErrorMessage(payload, '');
    if (response.status >= 400 && response.status < 500 && reason) return { refused: reason, status: response.status };
    return { unknown: `The server answered with an error (${response.status}).` };
  }

  async function waitForBatch(batchId: number): Promise<Waited> {
    const until = Date.now() + waitLimitMs;
    let failures = 0;
    for (;;) {
      const left = until - Date.now();
      if (left <= 0) return { timedOut: true };
      await new Promise((resolve) => { setTimeout(resolve, Math.min(pollMs, left)); });
      if (!mounted.current) return { closed: true };
      const remaining = until - Date.now();
      if (remaining <= 0) return { timedOut: true };
      // A check that hangs is cut off at the wait limit and counts as taking too long, not as a failed check.
      const controller = new AbortController();
      pollAbort.current = controller;
      const timer = setTimeout(() => controller.abort(), remaining);
      try {
        const { data } = await api.batch(batchId, controller.signal);
        failures = 0;
        if (data.status !== 'running') return { batch: data };
      } catch (caught) {
        if (!mounted.current) return { closed: true };
        if (controller.signal.aborted) return { timedOut: true };
        failures += 1;
        if (failures > POLL_RETRIES) return { pollError: caughtMessage(caught, 'Could not check on the W-4 invites.') };
      } finally {
        clearTimeout(timer);
        if (pollAbort.current === controller) pollAbort.current = null;
      }
    }
  }

  function caughtMessage(caught: unknown, fallback: string): string {
    if (isReverificationCancelledError(caught)) return 'Sign-in check cancelled.';
    return caught instanceof ApiError || caught instanceof Error ? caught.message : fallback;
  }

  /** Reload the tracker behind the dialog. A failure there must not turn into a second, different message here. */
  function refreshTracker() {
    try {
      onRefresh?.();
    } catch {
      // The tracker reloads on its own when the dialog closes.
    }
  }

  /** A start with no clear answer: say so, offer the same request again, and refresh the tracker. */
  function unclear(kind: Kind, why: string, before = '') {
    hadUnknown.current[kind] = true;
    setError(`${before}We couldn't tell whether the ${kind} invites started: ${why} `
      + 'Try again sends the same request, so nobody gets a second invite. Or close this and check the tracker.');
    setPhase('unknown');
    refreshTracker();
  }

  /**
   * A retry refused after an earlier start of the same kind had no clear answer. The sign-in and permission checks run
   * before the server looks the request up, so the refusal says nothing about the first attempt: it stays unknown.
   */
  function stillUnclear(kind: Kind, why: string, before = '') {
    setError(`${before}We still can't confirm whether the ${kind} invites started. Trying again was refused: ${why} `
      + 'Check the tracker before sending these again. Try again is safe: it sends the same request, so nobody gets a second invite.');
    setPhase('unknown');
    refreshTracker();
  }

  /** What an ended W-4 batch means for the rest of the send. */
  function w4Ended(batch: FormsBatch, reviewed: Set<number>): { outcome: W4Outcome } | { notice: Notice } | { error: string } {
    if (batch.status === 'cancelled') {
      const went = `The W-4 invites were cancelled after ${plural(batch.counts?.sent ?? 0, 'W-4 invite')} went out`;
      return { notice: { tone: 'warning', text: w9Count > 0
        ? `${went}, so the W-9 invites did not start. Send the W-9s when you are ready.` : `${went}.` } };
    }
    if (batch.status !== 'finished') {
      return { error: w9Count > 0
        ? 'The W-4 invites stopped without finishing, so the W-9 invites did not start. '
          + 'Close this and check the tracker to see what went out, then send the W-9s.'
        : 'The W-4 invites stopped without finishing. Close this and check the tracker to see what went out.' };
    }
    const missing = batchMissed(batch, reviewed);
    const sent = batch.counts?.sent ?? (w4Count - missing.length);
    return { outcome: { sent, missing, finished: true, said: missing.length > 0
      ? `${plural(sent, 'W-4 invite')} went out. Not sent: ${nameList(missing)}.` : `${plural(sent, 'W-4 invite')} went out.` } };
  }

  async function send() {
    if (!w4Preview || !w9Preview || !canSend || inFlight.current) return;
    inFlight.current = true;
    setError(null);
    // The notice for the tracker, built here and shown after the send's own error handling: a failure while
    // showing it must not be reported as a failed send.
    let notice: Notice | null = null;
    // A W-4 batch that already finished on an earlier attempt is kept: Try again only retries the W-9s.
    let w4: W4Outcome | null = w4Done.current;
    const reviewedOut = new Set(w4Preview.excluded.map((row) => row.employee_id));
    // Which start is in progress, so an unexpected failure is reported against the right kind.
    let activeKind: Kind = 'W-4';
    // How many W-9 invites are going out: the batch's own count once it has started.
    let w9Sending = w9Count;
    try {
      if (w4Count > 0 && !w4) {
        setPhase('w4');
        const result = await start({ employee_ids: w4Preview.recipients.map((row) => row.employee_id), request_key: w4Key.current });
        if (!mounted.current) return;
        if ('unknown' in result) {
          unclear('W-4', result.unknown);
          return;
        }
        if ('refused' in result) {
          if (hadUnknown.current['W-4']) {
            stillUnclear('W-4', result.refused);
          } else {
            setError(`${result.refused} Nothing was sent.`);
            setPhase('review');
          }
          return;
        }
        // A replayed request can come back already ended: that is the result, with nothing to wait for.
        let ended: FormsBatch | null = result.batch.status === 'running' ? null : result.batch;
        if (!ended && w9Count > 0) {
          setPhase('waiting');
          const waited = await waitForBatch(result.batch.id);
          if (!mounted.current || 'closed' in waited) return;
          if ('pollError' in waited) {
            setError(`The W-4 invites were started and may still be going out, but checking on them failed: ${waited.pollError} `
              + 'The W-9 invites did not start. Close this, check the tracker, then send the W-9s.');
            setPhase('done');
            return;
          }
          if ('timedOut' in waited) {
            const missing = leftOutAtStart(result.batch, reviewedOut);
            const sending = result.batch.counts?.selected ?? (w4Count - missing.length);
            notice = { tone: 'warning', text: `Sending ${plural(sending, 'W-4 invite')}. `
              + `${missing.length > 0 ? `Not sent: ${nameList(missing)}. ` : ''}`
              + 'They are taking a while, so the W-9 invites have not started. Send the W-9s once the W-4s finish.' };
          } else {
            ended = waited.batch;
          }
        }
        if (ended) {
          const what = w4Ended(ended, reviewedOut);
          if ('error' in what) {
            setError(what.error);
            setPhase('done');
            return;
          }
          if ('notice' in what) notice = what.notice;
          else w4 = what.outcome;
        } else if (!notice) {
          // Still running, with no W-9s to wait for.
          const missing = leftOutAtStart(result.batch, reviewedOut);
          const sent = result.batch.counts?.selected ?? (w4Count - missing.length);
          w4 = { sent, missing, finished: false, said: missing.length > 0
            ? `${plural(sent, 'W-4 invite')} started. Not sent: ${nameList(missing)}.` : `${plural(sent, 'W-4 invite')} started.` };
        }
        if (w4?.finished) w4Done.current = w4;
      }
      const before = w4 ? `${w4.said} ` : '';
      if (!notice && w9Count > 0) {
        activeKind = 'W-9';
        setPhase('w9');
        const result = await start({
          employee_ids: w9Preview.recipients.map((row) => row.employee_id),
          request_key: w9Key.current,
          form_kind: 'w9',
          email_binding_confirmed: true,
          confirmation_key: w9Preview.confirmation_key,
        });
        if (!mounted.current) return;
        if ('unknown' in result) {
          unclear('W-9', result.unknown, before);
          return;
        }
        if ('refused' in result) {
          const why = result.refused;
          if (hadUnknown.current['W-9']) {
            stillUnclear('W-9', why, before);
          } else if (w4) {
            setError(`${before}The W-9 invites did not start: ${why} Close this and send the W-9s again.`);
            setPhase('done');
          } else {
            setError(`${why} Nothing was sent.`);
            setPhase('review');
            // The list changed or the review expired: check the new list and its addresses again. The next send is a
            // new request for a new list, so it gets a new key.
            if (result.status === 422) {
              w9Key.current = newRequestKey();
              hadUnknown.current['W-9'] = false;
              setConfirmed(false);
              setW9Preview(null);
              setReloadingW9(true);
              setW9Reload((value) => value + 1);
            }
          }
          return;
        }
        // A replayed request can come back already ended: say what the W-9 batch did, not that it is sending.
        const w9Batch = result.batch;
        if (w9Batch.status === 'cancelled') {
          notice = { tone: 'warning',
            text: `${before}The W-9 invites were cancelled after ${plural(w9Batch.counts?.sent ?? 0, 'W-9 invite')} went out.` };
        } else if (w9Batch.status === 'finished') {
          const missing = batchMissed(w9Batch, new Set(w9Preview.excluded.map((row) => row.employee_id)));
          const sent = w9Batch.counts?.sent ?? (w9Count - missing.length);
          const said = missing.length > 0
            ? `${plural(sent, 'W-9 invite')} went out. Not sent: ${nameList(missing)}.` : `${plural(sent, 'W-9 invite')} went out.`;
          notice = { tone: missing.length > 0 || (w4?.missing.length ?? 0) > 0 ? 'warning' : 'success', text: `${before}${said}` };
        } else if (w9Batch.status !== 'running') {
          setError(`${before}The W-9 invites stopped without finishing. Close this and check the tracker to see what went out.`);
          setPhase('done');
          return;
        } else {
          w9Sending = w9Batch.counts?.selected ?? w9Count;
        }
      }
      if (!notice) {
        const w9Part = w9Count > 0 ? plural(w9Sending, 'W-9 invite') : null;
        if (w4 && (w4.missing.length > 0 || (w4.finished && !w9Part))) {
          notice = { tone: w4.missing.length > 0 ? 'warning' : 'success',
            text: `${w9Part ? `Sending ${w9Part}. ` : ''}${w4.said}${w9Part || !w4.finished ? ' This page updates as they go out.' : ''}` };
        } else {
          const parts = [w4 ? plural(w4.sent, 'W-4 invite') : null, w9Part].filter(Boolean);
          notice = { tone: 'success', text: `Sending ${parts.join(' and ')}. This page updates as they go out.` };
        }
      }
      // Everything that was going to start has started: nothing here can be sent again.
      setPhase('done');
    } catch (caught) {
      if (!mounted.current) return;
      unclear(activeKind, caughtMessage(caught, 'Something went wrong.'), activeKind === 'W-9' && w4 ? `${w4.said} ` : '');
      return;
    } finally {
      inFlight.current = false;
    }
    if (!notice || !mounted.current) return;
    try {
      onFinished(notice);
    } catch {
      // The invites already started; only showing the result failed.
      setError(`${notice.text} Close this and check the tracker.`);
    }
  }

  const progress = phase === 'w4' ? 'Starting the W-4 invites…'
    : phase === 'waiting' ? 'Sending the W-4 invites. The W-9 invites start when they finish…'
      : phase === 'w9' ? 'Starting the W-9 invites…' : null;

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }}>
      <DialogContent className="max-h-[85vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Review W-4 and W-9 invites</DialogTitle>
          <DialogDescription>
            Employees get the {formYear ? `${formYear} ` : ''}Form W-4 and contractors get Form W-9, each at the email on file.
            You'll confirm it's you before they go out.
          </DialogDescription>
        </DialogHeader>
        {!ready && !error && <p className="text-sm text-neutral-600" role="status">Checking who can get an invite…</p>}
        {w4Preview && w9Preview && (
          <div className="space-y-5 text-sm">
            <section className="space-y-1">
              <h3 className="font-semibold text-neutral-900">W-4 for employees ({w4Count})</h3>
              {routeSentence && <p className="text-neutral-600">{routeSentence} {W4_ROUTE_RECHECK}</p>}
              {w4Count === 0 ? <p className="text-neutral-600">No employee in this selection can get a W-4 invite now.</p> : (
                <ul className="divide-y divide-neutral-100" aria-label="W-4 invite recipients">
                  {w4Preview.recipients.map((row) => (
                    <li key={row.employee_id} className="flex flex-wrap justify-between gap-x-2 gap-y-0.5 py-1.5">
                      <span className="min-w-0 break-words font-medium">{row.name}</span>
                      <span className="min-w-0 break-all text-neutral-600">
                        {row.masked_email}{w4RouteLabel(row.route) ? ` · ${w4RouteLabel(row.route)}` : ''}
                      </span>
                    </li>
                  ))}
                </ul>
              )}
            </section>
            <section className="space-y-1">
              <h3 className="font-semibold text-neutral-900">W-9 for contractors ({w9Count})</h3>
              {w9Count === 0 ? <p className="text-neutral-600">No contractor in this selection can get a W-9 invite now.</p> : (
                <>
                  <p className="text-neutral-600">Each gets an emailed one-time link to sign Form W-9.</p>
                  <ul className="divide-y divide-neutral-100" aria-label="W-9 invite recipients">
                    {w9Preview.recipients.map((row) => (
                      <li key={row.employee_id} className="flex flex-wrap justify-between gap-x-2 gap-y-0.5 py-1.5">
                        <span className="min-w-0 break-words font-medium">{row.name}</span>
                        <span className="min-w-0 break-all text-neutral-600">{row.masked_email}</span>
                      </li>
                    ))}
                  </ul>
                </>
              )}
            </section>
            {(w4Preview.excluded.length + w9Preview.excluded.length) > 0 && (
              <section className="space-y-1">
                <h3 className="font-semibold text-neutral-900">Left out ({w4Preview.excluded.length + w9Preview.excluded.length})</h3>
                <ul className="divide-y divide-neutral-100" aria-label="Left out of the invites">
                  {[...w4Preview.excluded, ...w9Preview.excluded].map((row) => (
                    <li key={row.employee_id} className="flex flex-wrap justify-between gap-x-2 gap-y-0.5 py-1.5">
                      <span className="min-w-0 break-words font-medium">{row.name}</span>
                      <span className="min-w-0 text-neutral-600">{row.reason}</span>
                    </li>
                  ))}
                </ul>
              </section>
            )}
            {w9Count > 0 && (
              <label className="flex items-start gap-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                <input type="checkbox" className="mt-0.5 h-5 w-5 shrink-0 rounded border-neutral-300" checked={confirmed}
                  disabled={busy || phase === 'done'} onChange={(event) => setConfirmed(event.target.checked)} />
                <span className="text-neutral-800">
                  I checked with each contractor listed, outside this app (in person, by phone, or from their signed
                  agreement), that the email shown is theirs.
                </span>
              </label>
            )}
            {both && (
              <p className="font-medium text-neutral-800" data-testid="keep-open">
                The W-4s go out first, then the W-9s. Keep this window open until both have started. If it closes
                before the W-9s start, send the W-9s again from the tracker.
              </p>
            )}
            <p className="text-neutral-600">Approving the forms that come back stays with staff at {firm}.</p>
            {total > 0 && <p className="text-neutral-600" data-testid="daily-remaining">
              Left to send today: {w4Count > 0 ? plural(w4Preview.daily_remaining, 'W-4 invite') : null}
              {w4Count > 0 && w9Count > 0 ? ' and ' : null}
              {w9Count > 0 ? plural(w9Preview.daily_remaining, 'W-9 invite') : null}.
            </p>}
            {overLimit.length > 0 && (
              <Alert tone="warning">{overLimit.join(' ')} To send, close this and take some people out of the selection. The rest can go tomorrow.</Alert>
            )}
          </div>
        )}
        {progress && <p className="text-sm font-medium text-neutral-800" role="status">{progress}</p>}
        {reloadingW9 && <p className="text-sm text-neutral-600" role="status">Checking the contractor list and addresses again…</p>}
        {error && <Alert tone="error">{error}</Alert>}
        <DialogFooter>
          <Button variant="ghost" disabled={busy} onClick={onClose}>{phase === 'done' ? 'Close' : 'Cancel'}</Button>
          {phase !== 'done' && (
            <Button disabled={!canSend} onClick={() => { void send(); }}>
              {busy ? 'Sending…' : phase === 'unknown' ? 'Try again' : `Send ${total || ''} ${total === 1 ? 'invite' : 'invites'}`}
            </Button>
          )}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
