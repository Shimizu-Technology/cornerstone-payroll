import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { ApiError } from '@/services/api';
import {
  formatCutoffPeriod,
  formatCutoffTime,
  newCutoffRequestId,
  type CutoffAction,
  type CutoffNotice,
  type CutoffWorkspace,
  type TimekeepingCutoffApi,
} from '@/services/timekeeping-cutoff';

const STAGE_LABEL: Record<CutoffNotice['stage'], string> = {
  '24h': 'Less than a day left',
  '4h': 'Less than 4 hours left',
  locked: 'Time for this period is locked',
};

const ACTION_LABEL: Record<CutoffAction, string> = {
  lock_now: 'Lock now',
  change: 'Move cutoff',
  reset: 'Reset to schedule',
};

function errorMessage(error: unknown): string {
  return error instanceof Error && error.message ? error.message : 'Something went wrong. Refresh and try again.';
}

/** "2026-12-18T09:00:00+10:00" -> "2026-12-18T09:00" for a datetime-local input. */
function toLocalInput(iso: string): string {
  return iso.slice(0, 16);
}

/**
 * The active timekeeping cutoff on shift review (p3.06, #879). Everyone who reviews shifts sees
 * the cutoff, how many shifts in their scope still need approval, and the notice to acknowledge.
 * Operators also lock, move or reset it. Renders nothing while the company's cutoff switch is off.
 */
export function TimekeepingCutoffPanel({ cutoffApi }: { cutoffApi: TimekeepingCutoffApi }) {
  const [workspace, setWorkspace] = useState<CutoffWorkspace | null>(null);
  const [error, setError] = useState('');
  const [acknowledging, setAcknowledging] = useState(false);
  const [action, setAction] = useState<CutoffAction | null>(null);
  const [cutoffAt, setCutoffAt] = useState('');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [saved, setSaved] = useState('');

  const load = useCallback(async () => {
    try {
      setWorkspace(await cutoffApi.get());
    } catch (err) {
      // Switched off or not visible to this viewer: show nothing.
      if (err instanceof ApiError && (err.status === 404 || err.status === 403)) setWorkspace(null);
      else setError(errorMessage(err));
    }
  }, [cutoffApi]);

  useEffect(() => { void load(); }, [load]);

  if (!workspace?.enabled) return error ? <Alert tone="error">{error}</Alert> : null;

  const { cutoff, notice } = workspace;

  const acknowledge = async () => {
    if (!notice) return;
    setAcknowledging(true);
    setError('');
    try {
      const response = await cutoffApi.acknowledge(notice);
      setWorkspace((current) => (current ? { ...current, notice: response.notice } : current));
    } catch (err) {
      if (err instanceof ApiError && err.status === 409) await load();
      setError(errorMessage(err));
    } finally {
      setAcknowledging(false);
    }
  };

  const openAction = (next: CutoffAction) => {
    setAction(next);
    setReason('');
    setSaved('');
    setError('');
    setCutoffAt(cutoff ? toLocalInput(cutoff.cutoff_at) : '');
  };

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (!cutoff || !action) return;
    setSaving(true);
    setError('');
    try {
      const offset = cutoff.cutoff_at.slice(-6);
      const next = await cutoffApi.change({
        pay_period_id: cutoff.period.id,
        lock_action: action,
        cutoff_at: action === 'change' ? `${cutoffAt}:00${offset}` : undefined,
        reason: reason.trim(),
        request_id: newCutoffRequestId(),
        expected_notice_version: cutoff.notice_version,
      });
      setWorkspace(next);
      setSaved(`${ACTION_LABEL[action]} saved. Workers and managers will see the new cutoff.`);
      setAction(null);
    } catch (err) {
      if (err instanceof ApiError && err.status === 409) await load();
      setError(errorMessage(err));
    } finally {
      setSaving(false);
    }
  };

  return (
    <Card aria-labelledby="tk-cutoff-heading" data-testid="timekeeping-cutoff-panel">
      <CardContent className="space-y-4 pt-4">
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div className="min-w-0 space-y-1">
            <h2 id="tk-cutoff-heading" className="text-base font-semibold">Time cutoff</h2>
            {cutoff ? (
              <p className="text-sm text-neutral-700">
                {formatCutoffPeriod(cutoff.period)} {cutoff.state === 'locked' ? 'locked' : 'locks'}{' '}
                <span className="font-medium">{formatCutoffTime(cutoff.cutoff_at, cutoff.time_zone)}</span>{' '}
                <span className="text-neutral-500">({cutoff.time_zone})</span>
              </p>
            ) : (
              <p className="text-sm text-neutral-700">No open pay period has a cutoff yet. Check the pay schedule.</p>
            )}
          </div>
          {cutoff && (
            <div className="flex gap-2">
              <Badge variant={cutoff.state === 'locked' ? 'danger' : 'info'}>{cutoff.state === 'locked' ? 'Locked' : 'Scheduled'}</Badge>
              {cutoff.source === 'override' && <Badge variant="outline">Moved by an admin</Badge>}
            </div>
          )}
        </div>

        {cutoff && (
          <p className="text-sm text-neutral-700" data-testid="cutoff-pending">
            {cutoff.pending_approval_count === 0
              ? 'No shifts in your review scope are waiting for approval.'
              : `${cutoff.pending_approval_count} ${cutoff.pending_approval_count === 1 ? 'shift' : 'shifts'} in your review scope still ${cutoff.pending_approval_count === 1 ? 'needs' : 'need'} approval.`}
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

        {error && <Alert tone="error">{error}</Alert>}
        {saved && <Alert tone="success">{saved}</Alert>}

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
            {cutoff.unavailable_reason && <p className="text-sm text-neutral-600">{cutoff.unavailable_reason}.</p>}
            {!cutoff.unavailable_reason && !cutoff.can_lock_now && cutoff.window && (
              <p className="text-sm text-neutral-600">
                Lock now opens {formatCutoffTime(cutoff.window.lock_now_available_at, cutoff.time_zone)}, after the period ends.
              </p>
            )}

            {action && (
              <form className="max-w-xl space-y-3 rounded-lg border border-neutral-200 p-3" aria-label={ACTION_LABEL[action]} onSubmit={(event) => void submit(event)}>
                <fieldset disabled={saving} className="space-y-3">
                  {action === 'change' && cutoff.window && (
                    <Input
                      type="datetime-local"
                      label={`New cutoff (${cutoff.time_zone})`}
                      required
                      value={cutoffAt}
                      min={toLocalInput(cutoff.window.earliest_at)}
                      max={toLocalInput(cutoff.window.latest_at)}
                      onChange={(event) => setCutoffAt(event.target.value)}
                      helperText={`Between ${formatCutoffTime(cutoff.window.earliest_at, cutoff.time_zone)} and ${formatCutoffTime(cutoff.window.latest_at, cutoff.time_zone)}.`}
                    />
                  )}
                  {action === 'lock_now' && <p className="text-sm text-neutral-700">Time for {formatCutoffPeriod(cutoff.period)} locks as soon as you save. This can&apos;t be undone.</p>}
                  {action === 'reset' && cutoff.policy_cutoff_at && (
                    <p className="text-sm text-neutral-700">Back to the schedule&apos;s cutoff: {formatCutoffTime(cutoff.policy_cutoff_at, cutoff.time_zone)}.</p>
                  )}
                  <div className="space-y-1.5">
                    <label htmlFor="tk-cutoff-reason" className="text-sm font-medium text-neutral-800">Reason</label>
                    <Textarea id="tk-cutoff-reason" required maxLength={500} value={reason} onChange={(event) => setReason(event.target.value)} />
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
                <h3 className="text-sm font-medium">Recent changes</h3>
                <ul className="space-y-1 text-sm text-neutral-700">
                  {cutoff.history.map((item) => (
                    <li key={`${item.created_at}-${item.action}`}>
                      {ACTION_LABEL[item.action]}: {formatCutoffTime(item.cutoff_at, cutoff.time_zone)} by {item.actor_name || 'an admin'}. {item.reason}
                    </li>
                  ))}
                </ul>
              </div>
            )}
          </div>
        )}
      </CardContent>
    </Card>
  );
}
