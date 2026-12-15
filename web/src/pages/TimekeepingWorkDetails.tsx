import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { CheckCircle2, Pencil, RefreshCw } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { controlClassName } from '@/components/ui/field-styles';
import { WorkLinesCorrectionForm, type CorrectionSubmit } from '@/components/timekeeping/WorkLinesCorrection';
import { CONFLICT_HELP, LOCKED_HELP, errorText, isConflict, isPeriodLocked } from '@/lib/work-line-corrections';
import { ApiError } from '@/services/api';
import {
  timekeepingWorkDetailsApi,
  type WorkDetailItem,
  type WorkDetailLine,
  type WorkDetailsWorkspace,
} from '@/services/timekeeping-work-details';
import { durationLabel, parseCatalog, periodLabel, type WorkChoiceCatalog, type WorkRules } from '@/lib/work-lines';

function dayLabel(isoDay: string): string {
  const [year, month, day] = isoDay.split('-').map(Number);
  return new Intl.DateTimeFormat('en-US', { weekday: 'short', month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' })
    .format(new Date(Date.UTC(year, month - 1, day)));
}

function sourceLabel(item: WorkDetailItem): string {
  if (item.kind === 'day_log') return 'Log my day';
  if (item.auto_closed) return 'Clock session closed automatically after 12 hours';
  return item.entry_source === 'manual_recovery' ? 'Manual record' : 'Clock session';
}

const MISSING_LABEL = { client: 'Needs client', category: 'Needs category', task: 'Needs task' } as const;

function LineSummary({ line }: { line: WorkDetailLine }) {
  const names = [line.client?.name ?? 'No client', line.category?.name ?? 'No category', line.task?.name].filter(Boolean).join(' · ');
  const period = periodLabel(line.period_type, line.period_start);
  return (
    <li className="flex items-start justify-between gap-3 py-1">
      <span className="min-w-0 [overflow-wrap:anywhere]">
        {names}
        {period && <span className="text-neutral-500"> · {period}</span>}
        {line.description && <span className="block text-neutral-500">{line.description}</span>}
        {line.missing.length > 0 && (
          <span className="mt-1 flex flex-wrap gap-1">
            {line.missing.map((detail) => <Badge key={detail} variant="warning">{MISSING_LABEL[detail]}</Badge>)}
          </span>
        )}
      </span>
      <span className="shrink-0 font-semibold tabular-nums">{durationLabel(line.minutes)}</span>
    </li>
  );
}

function CorrectionForm({ item, catalog, rules, onDone, onConflict, conflictNotice, onClearConflict }: {
  item: WorkDetailItem; catalog: WorkChoiceCatalog; rules: WorkRules; onDone: (message: string) => void; onConflict: (message: string) => void;
  conflictNotice: string; onClearConflict: () => void;
}) {
  async function save(body: CorrectionSubmit, confirmed: boolean) {
    const request = { ...body, expected_version: item.version, ...(confirmed ? { export_acknowledged: true } : {}) };
    if (item.kind === 'shift' && item.shift_id) await timekeepingWorkDetailsApi.correctShift(item.shift_id, request);
    else if (item.work_log_id) await timekeepingWorkDetailsApi.correctDayLog(item.work_log_id, request);
  }

  return (
    <WorkLinesCorrectionForm label={`Correct ${item.employee.name} on ${item.work_date}`} lines={item.lines} workDate={item.work_date}
      totalMinutes={item.total_minutes} catalog={catalog} rules={rules} save={save} onConflict={onConflict}
      conflictNotice={conflictNotice} onClearConflict={onClearConflict}
      onDone={() => onDone(`Corrected ${item.employee.name}'s time for ${dayLabel(item.work_date)}.`)} />
  );
}

function ItemRow({ item, catalog, rules, onChanged, onConflict, approve }: {
  item: WorkDetailItem; catalog: WorkChoiceCatalog | null; rules: WorkRules; onChanged: (message: string) => void; onConflict: () => void; approve?: boolean;
}) {
  const [open, setOpen] = useState(false);
  const [conflictNotice, setConflictNotice] = useState('');
  const [approving, setApproving] = useState(false);
  const [approveError, setApproveError] = useState('');
  const missing = item.lines.some((line) => line.missing.length > 0);
  const blocked = item.self_review_blocked;
  // Why Approve is off, said in words (a tooltip alone never reaches touch or screen readers).
  const approveWhy = blocked ? "This is your own time, so someone else has to approve it." : missing ? 'Correct the missing details first, then approve.' : '';
  const whyId = `why-${item.key.replace(/[^a-z0-9]/gi, '-')}`;
  const itemId = item.kind === 'shift' ? (item.shift_id ?? item.key) : (item.work_log_id ?? item.key);
  const formKey = `${item.kind}:${itemId}:${item.version}`;

  async function approveLog() {
    if (!item.work_log_id) return;
    setApproving(true);
    setApproveError('');
    try {
      await timekeepingWorkDetailsApi.approveDayLog(item.work_log_id, { expected_version: item.version });
      onChanged(`Approved ${item.employee.name}'s day for ${dayLabel(item.work_date)}.`);
    } catch (err) {
      if (isPeriodLocked(err)) {
        setApproveError(`${errorText(err, 'This time is in a locked period.')} ${LOCKED_HELP}`);
      } else if (isConflict(err)) {
        setApproveError(`${errorText(err, 'This day log changed after you opened it.')} ${CONFLICT_HELP}`);
        onConflict();
      } else {
        setApproveError(errorText(err, 'Could not approve this day log.'));
      }
    } finally {
      setApproving(false);
    }
  }

  return (
    <li className="py-3" data-testid={`work-detail-${item.key}`}>
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div>
          <p className="font-semibold">{item.employee.name} · {dayLabel(item.work_date)}</p>
          <p className="text-sm text-neutral-600">
            {sourceLabel(item)} · {durationLabel(item.total_minutes)}
            {item.issues.includes('split_total_changed') && ' · The session time changed after it was split'}
          </p>
          {blocked && !approve && <p className="text-sm text-neutral-600">This is your own time, so someone else has to correct it.</p>}
        </div>
        <div className="flex items-center gap-2">
          {approve && (
            <Button type="button" size="sm" onClick={() => void approveLog()} disabled={approving || missing || blocked} aria-describedby={approveWhy ? whyId : undefined}>
              <CheckCircle2 aria-hidden="true" className="mr-1 size-4" />
              {approving ? 'Approving…' : 'Approve'}
            </Button>
          )}
          {catalog && (
            <Button type="button" size="sm" variant="outline" onClick={() => { setConflictNotice(''); setOpen((value) => !value); }} aria-expanded={open} disabled={blocked}>
              <Pencil aria-hidden="true" className="mr-1 size-4" />
              {open ? 'Close' : 'Correct'}
            </Button>
          )}
        </div>
      </div>
      <ul className="mt-2 divide-y text-sm">{item.lines.map((line) => <LineSummary key={line.position} line={line} />)}</ul>
      {approve && (
        <div className="min-h-6 text-sm" aria-live="polite">
          {approveError
            ? <span className="text-danger-700">{approveError}</span>
            : approveWhy && <span id={whyId} className="text-neutral-600">{approveWhy}</span>}
        </div>
      )}
      {open && catalog && !blocked && (
        <CorrectionForm
          key={formKey}
          item={item}
          catalog={catalog}
          rules={rules}
          conflictNotice={conflictNotice}
          onClearConflict={() => setConflictNotice('')}
          onConflict={(message) => { setConflictNotice(message); onConflict(); }}
          onDone={(message) => { setConflictNotice(''); setOpen(false); onChanged(message); }}
        />
      )}
    </li>
  );
}

function SettingsCard({ workspace, onSaved, onConflict }: { workspace: WorkDetailsWorkspace; onSaved: (message: string) => void; onConflict: () => void }) {
  const [requiredFrom, setRequiredFrom] = useState(workspace.rules.required_from ?? '');
  const [taskRequired, setTaskRequired] = useState(workspace.rules.task_required);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setSaving(true);
    setError('');
    try {
      await timekeepingWorkDetailsApi.updateSettings({ required_from: requiredFrom || null, task_required: taskRequired, expected_version: workspace.rules.version });
      onSaved(requiredFrom ? `Work details are required from ${dayLabel(requiredFrom)}.` : 'Work details are no longer required.');
    } catch (err) {
      if (isConflict(err)) {
        setError(`${errorText(err, 'These settings changed after you opened them.')} ${CONFLICT_HELP}`);
        onConflict();
      } else {
        setError(errorText(err, 'Could not save the required details.'));
      }
    } finally {
      setSaving(false);
    }
  }

  return (
    <Card>
      <CardHeader><CardTitle>Required details</CardTitle></CardHeader>
      <CardContent>
        <form className="space-y-3 text-sm" onSubmit={(event) => { void save(event); }}>
          <p className="text-neutral-600">
            From this date, every finished line needs a client and a category. Leave it blank to require nothing. Time that misses them is listed below for correction; the worked time is never changed.
          </p>
          <label className="block max-w-xs font-medium text-neutral-800">Required from
            <input type="date" className={controlClassName('mt-1')} value={requiredFrom} onChange={(event) => setRequiredFrom(event.target.value)} />
          </label>
          <label className="flex items-center gap-2">
            <input type="checkbox" className="size-4" checked={taskRequired} onChange={(event) => setTaskRequired(event.target.checked)} />
            Also require a task when the category has tasks
          </label>
          <Button type="submit" disabled={saving}>{saving ? 'Saving…' : 'Save required details'}</Button>
          <div className="min-h-12">{error && <Alert tone="error">{error}</Alert>}</div>
        </form>
      </CardContent>
    </Card>
  );
}

interface Range { from?: string; to?: string }

/** The dates Unassigned covers. Blank means the default: from the required date (at most a year back), else the last two months. */
function RangeCard({ window, requestedFrom, requestedTo, onApply, onReset, onRefresh, refreshing }: {
  window: { from: string; to: string }; requestedFrom: string | undefined; requestedTo: string | undefined;
  onApply: (range: Range) => void; onReset: () => void; onRefresh: () => void; refreshing: boolean;
}) {
  const [from, setFrom] = useState(window.from);
  const [to, setTo] = useState(window.to);
  useEffect(() => { setFrom(window.from); setTo(window.to); }, [window.from, window.to]);
  const invalid = !from || !to || from > to;
  return (
    <form className="flex flex-wrap items-end gap-3 text-sm" aria-label="Date range"
      onSubmit={(event) => { event.preventDefault(); if (!invalid) onApply({ from, to }); }}>
      <label className="font-medium text-neutral-800">From
        <input type="date" className={controlClassName('mt-1')} value={from} max={to || undefined} onChange={(event) => setFrom(event.target.value)} />
      </label>
      <label className="font-medium text-neutral-800">To
        <input type="date" className={controlClassName('mt-1')} value={to} min={from || undefined} onChange={(event) => setTo(event.target.value)} />
      </label>
      <Button type="submit" size="sm" variant="outline" disabled={invalid}>Show range</Button>
      {(requestedFrom || requestedTo) && <Button type="button" size="sm" variant="ghost" onClick={onReset}>Use the default range</Button>}
      <Button type="button" size="sm" variant="ghost" onClick={onRefresh} disabled={refreshing}>
        <RefreshCw aria-hidden="true" className="mr-1 size-4" />
        {refreshing ? 'Refreshing…' : 'Refresh'}
      </Button>
    </form>
  );
}

export default function TimekeepingWorkDetails() {
  const [workspace, setWorkspace] = useState<WorkDetailsWorkspace | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [switchedOff, setSwitchedOff] = useState(false);
  const [feedback, setFeedback] = useState('');
  const [range, setRange] = useState<Range>({});
  // What the last load asked for, so a reload after a save or a conflict keeps the reviewer's dates.
  const rangeRef = useRef<Range>({});

  const load = useCallback(async (next?: Range) => {
    if (next) rangeRef.current = next;
    setRange(rangeRef.current);
    setLoading(true);
    setError('');
    try {
      setWorkspace(await timekeepingWorkDetailsApi.getWorkspace(rangeRef.current));
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) setSwitchedOff(true);
      else setError(errorText(err, 'Unable to load work details.'));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => { void load(); }, [load]);

  const changed = (message: string) => {
    setFeedback(message);
    void load();
  };

  // A save refused because the screen was behind: reload so the next Save carries the current version.
  const conflicted = () => {
    setFeedback('');
    void load();
  };

  if (loading && !workspace) return <div className="p-6 text-sm text-muted-foreground">Loading work details…</div>;
  if (switchedOff) return <div className="p-6"><Alert tone="warning">Phone clock is switched off for this company, so there are no work details to review.</Alert></div>;
  if (!workspace) return <div className="p-6"><Alert tone="error">{error || 'Unable to load work details.'}</Alert></div>;

  const catalog = parseCatalog(workspace.choices);
  const rules: WorkRules = { requiredFrom: workspace.rules.required_from, taskRequired: workspace.rules.task_required };
  const requiredFrom = workspace.rules.required_from;
  // The list starts after the required date, so earlier time that misses details isn't in it.
  const startsAfterRequired = Boolean(requiredFrom && workspace.window.from > requiredFrom);

  return (
    <div className="space-y-6 p-6">
      <div>
        <h1 className="text-2xl font-semibold">Work details</h1>
        <p className="mt-1 text-sm text-neutral-600">Find practice time that misses its client, category or task, correct it with a reason, and review Log my day submissions.</p>
      </div>
      {/* Reserved, so a confirmation or a problem never moves the cards below it. */}
      <div className="min-h-12" aria-live="polite">
        {error ? <Alert tone="error">{error}</Alert> : feedback && <Alert tone="success">{feedback}</Alert>}
      </div>
      {!workspace.enabled && (
        <Alert tone="warning">
          {workspace.practice_company_unset
            ? 'No practice company is chosen for this organization yet. Choose one in Client Profitability setup, and Work details will appear there.'
            : workspace.practice_company === false
              ? "Work details are only used by the organization's practice company, so there is nothing to review for this company."
              : "Work details need the practice company's client choices. Refresh them on Client & task choices first."}
        </Alert>
      )}
      {workspace.enabled && (
        <>
          <SettingsCard key={workspace.rules.version} workspace={workspace} onSaved={changed} onConflict={conflicted} />
          {!workspace.reviewer_scope && <Alert tone="info">You aren&apos;t assigned to a timekeeping review group here, so there&apos;s no one&apos;s time for you to correct or approve.</Alert>}
          <Card>
            <CardHeader><CardTitle>Unassigned</CardTitle></CardHeader>
            <CardContent className="space-y-3">
              <RangeCard window={workspace.window} requestedFrom={range.from} requestedTo={range.to} refreshing={loading}
                onApply={(next) => { void load(next); }} onReset={() => { void load({}); }} onRefresh={() => { void load(); }} />
              {(startsAfterRequired || workspace.unassigned_truncated) && (
                <Alert tone="warning">
                  {startsAfterRequired && requiredFrom && (
                    <span className="block">
                      This list starts {dayLabel(workspace.window.from)}, after the required-from date of {dayLabel(requiredFrom)}. Time before it that misses details isn&apos;t shown. Widen the dates to include it.
                    </span>
                  )}
                  {workspace.unassigned_truncated && !startsAfterRequired && (
                    <span className="block">
                      Some time isn&apos;t shown: the list stops at the oldest {workspace.unassigned.length} items. Correct these, or narrow the dates, to see the rest.
                    </span>
                  )}
                </Alert>
              )}
              {workspace.unassigned.length > 0 ? (
                <ul className="divide-y" aria-label="Unassigned time">
                  {workspace.unassigned.map((item) => <ItemRow key={item.key} item={item} catalog={catalog} rules={rules} onChanged={changed} onConflict={conflicted} />)}
                </ul>
              ) : !requiredFrom ? (
                <p className="text-sm text-muted-foreground">Nothing is required yet. Set a Required from date to find time that misses details.</p>
              ) : workspace.unassigned_truncated || startsAfterRequired ? (
                <p className="text-sm text-muted-foreground">No time missing details in this date range.</p>
              ) : (
                <p className="text-sm text-muted-foreground">No time from {dayLabel(requiredFrom)} on is missing details.</p>
              )}
            </CardContent>
          </Card>
          <Card>
            <CardHeader><CardTitle>Log my day to review</CardTitle></CardHeader>
            <CardContent className="space-y-3">
              {workspace.pending_truncated && (
                <Alert tone="warning">Some day logs aren&apos;t shown: the list stops at the oldest {workspace.pending_day_logs.length} waiting. Review these to see the rest.</Alert>
              )}
              {workspace.pending_day_logs.length === 0 ? (
                <p className="text-sm text-muted-foreground">No day logs are waiting for review.</p>
              ) : (
                <ul className="divide-y" aria-label="Day logs to review">
                  {workspace.pending_day_logs.map((item) => <ItemRow key={item.key} item={item} catalog={catalog} rules={rules} onChanged={changed} onConflict={conflicted} approve />)}
                </ul>
              )}
            </CardContent>
          </Card>
        </>
      )}
    </div>
  );
}
