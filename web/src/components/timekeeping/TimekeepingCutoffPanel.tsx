import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { useStepUpPost } from '@/lib/useStepUpPost';
import { ApiError } from '@/services/api';
import {
  formatCutoffPeriod,
  formatCutoffTime,
  newCutoffRequestId,
  timeZoneLabel,
  toZonedLocalInput,
  zonedLocalToIso,
  type CutoffAction,
  type CutoffNotice,
  type CutoffWorkspace,
  type TimekeepingCutoffApi,
} from '@/services/timekeeping-cutoff';

const STAGE_LABEL: Record<CutoffNotice['stage'], string> = {
  '48h': 'Cutoff is coming up — less than 2 days left',
  '24h': 'Cutoff is coming up — less than a day left',
  '4h': 'Cutoff is coming up — less than 4 hours left',
  locked: 'Cutoff passed — payroll review in progress',
};

const ACTION_LABEL: Record<CutoffAction, string> = {
  lock_now: 'End cutoff now',
  change: 'Move cutoff',
  reset: 'Reset to schedule',
};

function errorMessage(error: unknown): string {
  return error instanceof Error && error.message ? error.message : 'Something went wrong. Refresh and try again.';
}

/**
 * The active timekeeping cutoff, a part of the Time lock card on shift review (p3.06, #879). Everyone who reviews shifts sees
 * the cutoff, how many shifts in their scope still need approval, and the notice to acknowledge.
 * People who may lock time here also end, move or reset it. Renders nothing while the company's cutoff switch is off.
 */
export function TimekeepingCutoffPanel({ cutoffApi, enabled, refreshToken = 0, onPeriodChange }: {
  cutoffApi: TimekeepingCutoffApi;
  /** False skips fetching; true fetches and surfaces real 404s; omitted falls back for older APIs during web-first deploys. */
  enabled?: boolean;
  /** Changes after a saved review decision, edit or undo: reloads the card in place. */
  refreshToken?: number;
  /** The cutoff's pay period, or null without one. Pass a stable function. */
  onPeriodChange?: (period: { start_date: string; end_date: string } | null) => void;
}) {
  const postWithStepUp = useStepUpPost();
  const isEnabled = enabled !== false;
  const flagKnown = enabled === true;
  const [workspace, setWorkspace] = useState<CutoffWorkspace | null>(null);
  const [error, setError] = useState('');
  const [acknowledging, setAcknowledging] = useState(false);
  const [action, setAction] = useState<CutoffAction | null>(null);
  const [cutoffAt, setCutoffAt] = useState('');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [saved, setSaved] = useState('');

  // The newest load wins: a slower, older answer (or one that lands after unmount) never overwrites it.
  const loadSeq = useRef(0);
  const isMounted = useRef(false);
  useEffect(() => {
    isMounted.current = true;
    return () => { isMounted.current = false; };
  }, []);
  const mounted = () => isMounted.current;

  // One id per attempt. A manual retry of the same draft resends it, so the server replays the
  // first result instead of making a second change; editing the draft or a success starts a new one.
  const requestId = useRef<string | null>(null);

  const loading = useRef(false);
  const enabledRef = useRef(isEnabled);
  enabledRef.current = isEnabled;
  const flagKnownRef = useRef(flagKnown);
  flagKnownRef.current = flagKnown;

  // Publish the period in the same render that shows the cutoff.
  const applyWorkspace = useCallback((next: CutoffWorkspace | null) => {
    setWorkspace(next);
    const period = next?.cutoff?.period;
    onPeriodChange?.(period ? { start_date: period.start_date, end_date: period.end_date } : null);
  }, [onPeriodChange]);

  useEffect(() => () => onPeriodChange?.(null), [onPeriodChange]);

  const load = useCallback(async (silent = false) => {
    if (!enabledRef.current) return;
    const seq = ++loadSeq.current;
    loading.current = true;
    try {
      const next = await cutoffApi.get();
      if (isMounted.current && enabledRef.current && loadSeq.current === seq) {
        applyWorkspace(next);
        if (!silent) setError('');
      }
    } catch (err) {
      if (!isMounted.current || !enabledRef.current || loadSeq.current !== seq) return;
      // Not visible to this viewer: show nothing.
      if (err instanceof ApiError && err.status === 403) {
        applyWorkspace(null);
      } else if (err instanceof ApiError && err.status === 404) {
        // Clear stale controls; surface the error only when the API explicitly reported cutoff enabled.
        // Older API responses omit the flag during a web-first deploy, so keep legacy dark-gate 404 silent.
        applyWorkspace(null);
        setAction(null);
        if (flagKnownRef.current) setError(errorMessage(err));
        else setError('');
      } else if (!silent) {
        // The review itself was saved, so a failed background refresh keeps the last card.
        setError(errorMessage(err));
      }
    } finally {
      if (loadSeq.current === seq) loading.current = false;
    }
  }, [applyWorkspace, cutoffApi]);

  useEffect(() => {
    enabledRef.current = isEnabled;
    flagKnownRef.current = flagKnown;
    if (!isEnabled) {
      loadSeq.current += 1;
      loading.current = false;
      applyWorkspace(null);
      setAction(null);
      setError('');
      return;
    }
    void load();
  }, [applyWorkspace, isEnabled, flagKnown, load]);

  // An open cutoff form keeps the cutoff it was based on; the refresh runs once the form closes.
  const seenRefresh = useRef(refreshToken);
  useEffect(() => {
    if (!isEnabled) {
      seenRefresh.current = refreshToken;
      return;
    }
    if (action !== null || seenRefresh.current === refreshToken) return;
    seenRefresh.current = refreshToken;
    void load(true);
  }, [action, isEnabled, load, refreshToken]);

  // A refresh that started before a save here may carry the old notice or cutoff: ask again instead.
  const restartLoad = () => { if (loading.current) void load(true); };

  if (!isEnabled) return null;
  if (!workspace?.enabled) return error ? <div data-time-lock-part="cutoff"><Alert tone="error">{error}</Alert></div> : null;

  const { cutoff, notice } = workspace;
  const scopeLabel = cutoff?.pending_approval_scope === 'company' ? 'in this company' : 'in your review scope';
  // Messages sit in space held for them, below the buttons, so a tap never moves the buttons it was on.
  const status = (
    <div className="min-h-12 space-y-2" data-testid="cutoff-status">
      {error && <Alert tone="error">{error}</Alert>}
      {saved && <Alert tone="success">{saved}</Alert>}
    </div>
  );

  const acknowledge = async () => {
    if (!notice) return;
    setAcknowledging(true);
    setError('');
    try {
      const response = await cutoffApi.acknowledge(notice);
      if (!mounted() || !enabledRef.current) return;
      // A refresh may have brought a newer notice meanwhile: keep it rather than this older answer.
      setWorkspace((current) => (
        current && current.notice?.notice_id === notice.notice_id && current.notice?.stage === notice.stage
          ? { ...current, notice: response.notice } : current
      ));
      restartLoad();
    } catch (err) {
      if (!mounted() || !enabledRef.current) return;
      if (err instanceof ApiError && err.status === 409) await load();
      if (!mounted() || !enabledRef.current) return;
      setError(errorMessage(err));
    } finally {
      if (mounted()) setAcknowledging(false);
    }
  };

  const openAction = (next: CutoffAction) => {
    requestId.current = null;
    setAction(next);
    setReason('');
    setSaved('');
    setError('');
    setCutoffAt(cutoff ? toZonedLocalInput(cutoff.cutoff_at, cutoff.time_zone) : '');
  };

  const editCutoffAt = (value: string) => {
    requestId.current = null;
    setCutoffAt(value);
  };

  const editReason = (value: string) => {
    requestId.current = null;
    setReason(value);
  };

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (!cutoff || !action) return;
    // The chosen wall time in the cutoff's own zone, with that date's offset (DST included).
    const cutoffIso = action === 'change' ? zonedLocalToIso(cutoffAt, cutoff.time_zone) : undefined;
    if (action === 'change' && !cutoffIso) {
      setError(`Choose a time that exists in ${timeZoneLabel(cutoff.time_zone)}.`);
      return;
    }
    setSaving(true);
    setError('');
    requestId.current ??= newCutoffRequestId();
    try {
      const next = await cutoffApi.change({
        pay_period_id: cutoff.period.id,
        lock_action: action,
        cutoff_at: cutoffIso ?? undefined,
        reason: reason.trim(),
        request_id: requestId.current,
        expected_notice_version: cutoff.notice_version,
      }, postWithStepUp);
      if (!mounted() || !enabledRef.current) return;
      requestId.current = null;
      applyWorkspace(next);
      restartLoad();
      setSaved(`${ACTION_LABEL[action]} saved. Workers and managers will see the new cutoff.`);
      setAction(null);
    } catch (err) {
      if (!mounted() || !enabledRef.current) return;
      if (err instanceof ApiError && err.status === 409) await load();
      if (!mounted() || !enabledRef.current) return;
      setError(errorMessage(err));
    } finally {
      if (mounted()) setSaving(false);
    }
  };

  return (
    <section aria-labelledby="tk-cutoff-heading" data-testid="timekeeping-cutoff-panel" data-time-lock-part="cutoff" className="min-w-0 space-y-4">
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div className="min-w-0 space-y-1">
            <h3 id="tk-cutoff-heading" className="text-base font-semibold">Time cutoff</h3>
            {cutoff ? (
              <p className="text-sm text-neutral-700">
                {formatCutoffPeriod(cutoff.period)} {cutoff.state === 'locked' ? 'cutoff passed' : 'cutoff is'}{' '}
                <span className="font-medium">{formatCutoffTime(cutoff.cutoff_at, cutoff.time_zone)}</span>{' '}
                <span className="text-neutral-500">{timeZoneLabel(cutoff.time_zone, cutoff.cutoff_at)}</span>
              </p>
            ) : (
              <p className="text-sm text-neutral-700">No open pay period has a cutoff yet. Check the pay schedule.</p>
            )}
          </div>
          {cutoff && (
            <div className="flex gap-2">
              <Badge variant={cutoff.state === 'locked' ? 'warning' : 'info'}>
                {cutoff.state === 'locked' ? 'Cutoff passed' : 'Scheduled'}
              </Badge>
              {cutoff.source === 'override' && <Badge variant="outline">Moved</Badge>}
            </div>
          )}
        </div>

        {cutoff?.state === 'locked' && (
          <p className="text-sm text-neutral-600" data-testid="cutoff-review-note">
            Supervisors can still review, edit, and approve shifts until payroll locks this period.
          </p>
        )}

        {cutoff && (
          <p className="text-sm text-neutral-700" data-testid="cutoff-pending">
            {cutoff.pending_approval_count === 0
              ? `No shifts ${scopeLabel} are waiting for approval.`
              : `${cutoff.pending_approval_count} ${cutoff.pending_approval_count === 1 ? 'shift' : 'shifts'} ${scopeLabel} still ${cutoff.pending_approval_count === 1 ? 'needs' : 'need'} approval.`}
          </p>
        )}

        {notice && (
          <div className="flex min-h-11 flex-wrap items-center justify-between gap-3 rounded-lg bg-neutral-50 px-3 py-2" data-testid="cutoff-notice">
            <p className="text-sm font-medium">{STAGE_LABEL[notice.stage]}</p>
            {notice.acknowledged ? (
              <p className="flex min-h-10 items-center text-sm text-success-800" role="status">Acknowledged on all your devices</p>
            ) : (
              <Button type="button" size="sm" variant="outline" onClick={() => void acknowledge()} loading={acknowledging} loadingLabel="Saving">
                Acknowledge
              </Button>
            )}
          </div>
        )}

        {!(workspace.can_manage && cutoff) && status}

        {workspace.can_manage && cutoff && (
          <div className="space-y-3 border-t border-neutral-200 pt-4">
            <div className="flex flex-col gap-2 sm:flex-row">
              {(['lock_now', 'change', 'reset'] as const).map((item) => {
                const allowed = item === 'lock_now' ? cutoff.can_lock_now : item === 'change' ? cutoff.can_change : cutoff.can_reset;
                return (
                  <Button
                    key={item}
                    type="button"
                    size="sm"
                    variant={item === 'lock_now' ? 'secondary' : 'outline'}
                    disabled={!allowed || saving}
                    aria-expanded={action === item}
                    onClick={() => (action === item ? setAction(null) : openAction(item))}
                  >
                    {ACTION_LABEL[item]}
                  </Button>
                );
              })}
            </div>
            {status}
            {cutoff.unavailable_reason && <p className="text-sm text-neutral-600">{cutoff.unavailable_reason}.</p>}
            {!cutoff.unavailable_reason && !cutoff.can_lock_now && cutoff.window && (
              <p className="text-sm text-neutral-600">
                End cutoff now opens {formatCutoffTime(cutoff.window.lock_now_available_at, cutoff.time_zone)}, after the period ends.
              </p>
            )}

            {action && (
              <form className="max-w-xl space-y-3 rounded-lg border border-neutral-200 p-3" aria-label={ACTION_LABEL[action]} onSubmit={(event) => void submit(event)}>
                <fieldset disabled={saving} className="space-y-3">
                  {action === 'change' && cutoff.window && (
                    <Input
                      type="datetime-local"
                      label={`New cutoff · ${timeZoneLabel(cutoff.time_zone)}`}
                      required
                      value={cutoffAt}
                      min={toZonedLocalInput(cutoff.window.earliest_at, cutoff.time_zone)}
                      max={toZonedLocalInput(cutoff.window.latest_at, cutoff.time_zone)}
                      onChange={(event) => editCutoffAt(event.target.value)}
                      helperText={`Between ${formatCutoffTime(cutoff.window.earliest_at, cutoff.time_zone)} and ${formatCutoffTime(cutoff.window.latest_at, cutoff.time_zone)}.`}
                    />
                  )}
                  {action === 'lock_now' && (
                    <p className="text-sm text-neutral-700">
                      Ends the cutoff for {formatCutoffPeriod(cutoff.period)} as soon as you save. Supervisors can still review shifts until payroll locks this period. This can&apos;t be undone.
                    </p>
                  )}
                  {action === 'reset' && cutoff.policy_cutoff_at && (
                    <p className="text-sm text-neutral-700">Back to the schedule&apos;s cutoff: {formatCutoffTime(cutoff.policy_cutoff_at, cutoff.time_zone)}.</p>
                  )}
                  <div className="space-y-1.5">
                    <label htmlFor="tk-cutoff-reason" className="text-sm font-medium text-neutral-800">Reason</label>
                    <Textarea id="tk-cutoff-reason" required maxLength={500} value={reason} onChange={(event) => editReason(event.target.value)} />
                  </div>
                  <div className="flex gap-2">
                    <Button type="submit" size="sm" loading={saving} loadingLabel="Saving">Save</Button>
                    <Button type="button" size="sm" variant="ghost" onClick={() => setAction(null)}>Cancel</Button>
                  </div>
                </fieldset>
              </form>
            )}

            {cutoff.history && cutoff.history.length > 0 && (
              <div className="space-y-1">
                <h4 className="text-sm font-medium">Recent changes</h4>
                <ul className="space-y-1 text-sm text-neutral-700">
                  {cutoff.history.map((item, index) => (
                    <li key={item.id ?? `${item.created_at}:${index}`}>
                      {ACTION_LABEL[item.action]}: {formatCutoffTime(item.cutoff_at, cutoff.time_zone)}
                      {item.actor_name
                        ? ` by ${item.actor_name}. ${item.reason ?? ''}`
                        : `, changed ${formatCutoffTime(item.created_at, cutoff.time_zone)}${item.actor_kind === 'cornerstone' ? ' by Cornerstone' : ''}.`}
                    </li>
                  ))}
                </ul>
              </div>
            )}
          </div>
        )}
    </section>
  );
}
