import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { controlClassName } from '@/components/ui/field-styles';
import { ApiError } from '@/services/api';
import { timekeepingClockRulesApi, type TimekeepingClockRules } from '@/services/timekeeping-clock-rules';

const CONFLICT_CODE = 'clock_rules_changed';

function errorText(err: unknown, fallback: string): string {
  if (err instanceof ApiError) {
    const message = (err.data as { error?: string } | undefined)?.error;
    return message || err.message || fallback;
  }
  return err instanceof Error ? err.message : fallback;
}

function errorCode(err: unknown): string | null {
  return err instanceof ApiError ? ((err.data as { code?: string } | undefined)?.code ?? null) : null;
}

/** "8" or "37.5" from minutes, for an hours field. */
function hoursText(minutes: number | null): string {
  if (minutes === null) return '';
  return String(Math.round((minutes / 60) * 100) / 100);
}

/** Minutes from an hours field: blank is no alert, anything else must be a positive number. */
function parseHours(value: string): number | null | 'invalid' {
  const text = value.trim();
  if (text === '') return null;
  if (!/^\d{1,3}(\.\d{1,2})?$/.test(text)) return 'invalid';
  const minutes = Math.round(Number(text) * 60);
  return minutes > 0 ? minutes : 'invalid';
}

function parseMinutes(value: string): number | null | 'invalid' {
  const text = value.trim();
  if (text === '') return null;
  return /^\d{1,3}$/.test(text) ? Number(text) : 'invalid';
}

function RulesForm({ rules, onSaved, onConflict }: { rules: TimekeepingClockRules; onSaved: (next: TimekeepingClockRules) => void; onConflict: () => void }) {
  const [early, setEarly] = useState(rules.early_clock_in_minutes === null ? '' : String(rules.early_clock_in_minutes));
  const [scheduleRequired, setScheduleRequired] = useState(rules.schedule_required);
  const [daily, setDaily] = useState(hoursText(rules.daily_alert_minutes));
  const [weekly, setWeekly] = useState(hoursText(rules.weekly_alert_minutes));
  const [autoApprove, setAutoApprove] = useState(rules.auto_approve_ordinary_shifts);
  const [autoMax, setAutoMax] = useState(hoursText(rules.auto_approve_max_minutes));
  const [grace, setGrace] = useState(rules.auto_approve_clock_out_grace_minutes == null ? '' : String(rules.auto_approve_clock_out_grace_minutes));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');

  const maxAutoMinutes = rules.limits.max_auto_approve_minutes ?? 1440;
  const defaultAutoMinutes = rules.limits.default_auto_approve_minutes ?? 480;
  const maxGraceMinutes = rules.limits.max_clock_out_grace_minutes ?? 30;

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const earlyMinutes = parseMinutes(early);
    const dailyMinutes = parseHours(daily);
    const weeklyMinutes = parseHours(weekly);
    const autoMaxMinutes = parseHours(autoMax);
    if (earlyMinutes === 'invalid' || (earlyMinutes !== null && earlyMinutes > rules.limits.max_early_clock_in_minutes)) {
      setError(`Enter an early clock-in window from 0 to ${rules.limits.max_early_clock_in_minutes} minutes, or leave it blank.`);
      return;
    }
    if (dailyMinutes === 'invalid' || (dailyMinutes !== null && dailyMinutes > rules.limits.max_daily_alert_minutes)) {
      setError('Enter a daily hours alert above 0 and up to 24 hours, or leave it blank.');
      return;
    }
    if (weeklyMinutes === 'invalid' || (weeklyMinutes !== null && weeklyMinutes > rules.limits.max_weekly_alert_minutes)) {
      setError('Enter a weekly hours alert above 0 and up to 168 hours, or leave it blank.');
      return;
    }
    const autoMaxInvalid = autoMaxMinutes === 'invalid' || (autoMaxMinutes !== null && autoMaxMinutes > maxAutoMinutes);
    // Turning auto-approval off never needs a valid maximum; the last saved one is kept.
    if (autoApprove && autoMaxInvalid) {
      setError('Enter a maximum shift length above 0 and up to 24 hours.');
      return;
    }
    if (autoApprove && autoMaxMinutes === null) {
      setError('Enter a maximum shift length above 0 and up to 24 hours when auto-approval is on.');
      return;
    }
    const graceMinutes = parseMinutes(grace);
    if (graceMinutes === 'invalid' || (graceMinutes !== null && graceMinutes > maxGraceMinutes)) {
      setError(`Enter a clock-out grace from 0 to ${maxGraceMinutes} minutes, or leave it blank.`);
      return;
    }
    const autoMaxToSave = autoMaxInvalid ? rules.auto_approve_max_minutes : autoMaxMinutes;
    setSaving(true);
    setError('');
    try {
      onSaved(await timekeepingClockRulesApi.update({
        early_clock_in_minutes: earlyMinutes,
        schedule_required: scheduleRequired,
        daily_alert_minutes: dailyMinutes,
        weekly_alert_minutes: weeklyMinutes,
        auto_approve_ordinary_shifts: autoApprove,
        auto_approve_max_minutes: autoMaxToSave,
        auto_approve_clock_out_grace_minutes: graceMinutes,
        expected_lock_version: rules.lock_version,
      }));
    } catch (err) {
      setError(errorText(err, 'Could not save the clock rules.'));
      if (errorCode(err) === CONFLICT_CODE) onConflict();
    } finally {
      setSaving(false);
    }
  }

  return (
    <form className="space-y-5 text-sm" onSubmit={(event) => { void save(event); }}>
      <section className="space-y-2" aria-labelledby="clock-rules-schedule">
        <h2 id="clock-rules-schedule" className="text-base font-semibold text-neutral-900">Scheduled clocking</h2>
        <label className="block max-w-xs font-medium text-neutral-800">
          Early clock-in window (minutes)
          <input
            className={controlClassName('mt-1')}
            inputMode="numeric"
            placeholder="Each shift's own window"
            value={early}
            onChange={(event) => setEarly(event.target.value)}
          />
        </label>
        <p className="text-neutral-600">
          How many minutes before a scheduled shift someone can clock in. Clocking in up to this many minutes after the start still counts as on time.
          Leave it blank to use each shift's own window from the schedule. People with no shift that day aren't affected.
        </p>
        <label className="flex min-h-11 items-center gap-2">
          <input type="checkbox" className="size-4" checked={scheduleRequired} onChange={(event) => setScheduleRequired(event.target.checked)} />
          Require a scheduled shift to clock in
        </label>
        <p className="text-neutral-600">
          When on, someone with no shift on the schedule that day can't clock in, unless their assignment has Flexible hours.
          A reviewer can still clock them in from Who's working, with a reason. The shared kiosk follows these rules once either is set.
        </p>
      </section>

      <section className="space-y-2" aria-labelledby="clock-rules-alerts">
        <h2 id="clock-rules-alerts" className="text-base font-semibold text-neutral-900">Hours alerts</h2>
        <div className="grid max-w-md grid-cols-1 gap-3 sm:grid-cols-2">
          <label className="block font-medium text-neutral-800">
            Daily alert (hours)
            <input className={controlClassName('mt-1')} inputMode="decimal" placeholder="No alert" value={daily} onChange={(event) => setDaily(event.target.value)} />
          </label>
          <label className="block font-medium text-neutral-800">
            Weekly alert (hours)
            <input className={controlClassName('mt-1')} inputMode="decimal" placeholder="No alert" value={weekly} onChange={(event) => setWeekly(event.target.value)} />
          </label>
        </div>
        <p className="text-neutral-600">
          Shows an alert on a worker's clock and on their shifts in review once their time passes this many hours in a day, or in the company workweek.
          It's a heads-up only: it doesn't change pay or overtime, though shifts with an alert wait for a person when auto-approval is on.
          Leave a field blank for no alert.
        </p>
      </section>

      <section className="space-y-2" aria-labelledby="clock-rules-auto-approve">
        <h2 id="clock-rules-auto-approve" className="text-base font-semibold text-neutral-900">Ordinary-shift auto-approval</h2>
        <label className="flex min-h-11 items-center gap-2">
          <input
            type="checkbox"
            className="size-4"
            checked={autoApprove}
            disabled={saving}
            onChange={(event) => {
              const checked = event.target.checked;
              setAutoApprove(checked);
              if (checked && autoMax.trim() === '') {
                setAutoMax(hoursText(defaultAutoMinutes));
              }
            }}
          />
          Automatically approve ordinary shifts
        </label>
        <label className="block max-w-xs font-medium text-neutral-800">
          Maximum shift length (hours)
          <input
            className={controlClassName('mt-1')}
            inputMode="decimal"
            placeholder="8"
            disabled={saving}
            value={autoMax}
            onChange={(event) => setAutoMax(event.target.value)}
          />
        </label>
        <p className="text-neutral-600">
          Off by default. When on, a shift clocked in and out on the kiosk or in the employee app is approved automatically at clock-out if it is no longer than this
          from clock-in to clock-out, counting every break (paid or unpaid).
        </p>
        <label className="block max-w-xs font-medium text-neutral-800">
          Clock-out grace for auto-approval (minutes)
          <input
            className={controlClassName('mt-1')}
            inputMode="numeric"
            placeholder="0"
            disabled={saving}
            value={grace}
            onChange={(event) => setGrace(event.target.value)}
          />
        </label>
        <p className="text-neutral-600">
          For someone on the schedule: how many minutes before or after their scheduled end they can clock out and still be approved
          automatically (0 to {maxGraceMinutes}). Blank or 0 means only the exact scheduled end. Overtime is still checked on the time
          actually worked, so a few extra minutes that make overtime still wait for a person.
        </p>
        <div className="text-neutral-600" data-testid="clock-rules-always-review">
          <p className="font-medium text-neutral-800">These always wait for a person to approve:</p>
          <ul className="mt-1 list-disc space-y-0.5 pl-5">
            <li>Overtime, daily or weekly.</li>
            <li>Hours entered by hand: Log completed work and Record work.</li>
            <li>A worker&apos;s own change to their hours: a change request, a missed clock-out they add, or &ldquo;I stopped earlier&rdquo;.</li>
            <li>A shift that runs into another pay period, or overlaps another shift.</li>
            <li>An approver&apos;s own time.</li>
            <li>Exceptions, hours alerts, schedule or meal issues, missing work details, and locked periods.</li>
          </ul>
        </div>
      </section>

      <div className="flex flex-wrap items-center gap-3">
        <Button type="submit" disabled={saving}>{saving ? 'Saving…' : 'Save clock rules'}</Button>
        {rules.saved && rules.updated_by_name && (
          <span className="text-neutral-600">Last saved by {rules.updated_by_name}</span>
        )}
      </div>
      {/* Reserved so a message never moves the form (UI-07). */}
      <div className="min-h-12" aria-live="polite">{error && <Alert tone="error">{error}</Alert>}</div>
    </form>
  );
}

export default function TimekeepingClockRules() {
  const [rules, setRules] = useState<TimekeepingClockRules | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [switchedOff, setSwitchedOff] = useState(false);
  const [feedback, setFeedback] = useState('');
  const [conflict, setConflict] = useState(false);
  const [conflictReloadError, setConflictReloadError] = useState('');

  const load = useCallback(async () => {
    setLoading(true);
    setError('');
    setSwitchedOff(false);
    try {
      setRules(await timekeepingClockRulesApi.get());
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) setSwitchedOff(true);
      else setError(errorText(err, 'Failed to load the clock rules.'));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void load();
  }, [load]);

  // Someone else saved first: say their changes are shown only once they are.
  const reloadAfterConflict = useCallback(async () => {
    setFeedback('');
    setConflict(false);
    setConflictReloadError('');
    try {
      setRules(await timekeepingClockRulesApi.get());
      setConflict(true);
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) setSwitchedOff(true);
      else setConflictReloadError(errorText(err, 'The latest rules could not be loaded.'));
    }
  }, []);

  if (loading && !rules) return <div className="p-6 text-sm text-muted-foreground">Loading clock rules…</div>;
  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert tone="warning">Scheduled clocking rules aren&apos;t available for this company. They need Phone clock on, and for now they work on demo companies only.</Alert>
      </div>
    );
  }
  if (!rules) {
    return (
      <div className="p-6">
        <Alert tone="error">{error || 'Unable to load the clock rules.'}</Alert>
      </div>
    );
  }

  return (
    <div className="space-y-4 p-4 sm:p-6">
      <div>
        <h1 className="text-2xl font-semibold text-neutral-900">Clock rules & hours alerts</h1>
        <p className="text-sm text-neutral-600">Every rule is off until you save it. Times follow Guam time and the company workweek.</p>
      </div>
      <div className="min-h-6 text-sm" aria-live="polite">
        {conflictReloadError
          ? (
            <Alert tone="error">
              Someone else changed these rules, and their changes couldn&apos;t be loaded ({conflictReloadError}). Reload the page before you save again.
            </Alert>
          )
          : conflict
            ? <span className="text-warning-800">Someone else changed these rules. Their changes are shown below; make yours again and save.</span>
            : feedback && <span className="text-success-700">{feedback}</span>}
      </div>
      <Card>
        <CardHeader><CardTitle>Rules</CardTitle></CardHeader>
        <CardContent>
          <RulesForm
            key={rules.lock_version}
            rules={rules}
            onSaved={(next) => {
              setRules(next);
              setConflict(false);
              setConflictReloadError('');
              setFeedback('Clock rules saved.');
            }}
            onConflict={() => {
              void reloadAfterConflict();
            }}
          />
        </CardContent>
      </Card>
    </div>
  );
}
