import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { CheckCircle2, Pencil, Plus, RefreshCw, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { controlClassName } from '@/components/ui/field-styles';
import { ApiError } from '@/services/api';
import {
  timekeepingWorkDetailsApi,
  type WorkDetailItem,
  type WorkDetailLine,
  type WorkDetailsWorkspace,
} from '@/services/timekeeping-work-details';
import {
  applyLinePatch, categoriesForClient, checkLines, draftFromSaved, durationLabel, minutesToFields, newDraftLine, parseCatalog, parseSavedLine,
  periodLabel, periodOptionGroups, tasksForCategory, toApiLine,
  type WorkChoiceCatalog, type WorkLineDraft, type WorkRules,
} from '@/lib/work-lines';

function createActionKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return `wd_${crypto.randomUUID()}`;
  return `wd_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 12)}`;
}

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

function errorText(error: unknown, fallback: string): string {
  if (error instanceof ApiError) {
    const data = error.data as { error?: string } | undefined;
    return data?.error ?? error.message ?? fallback;
  }
  return error instanceof Error ? error.message : fallback;
}

/** The time is in a period a reviewer locked: nothing is stale, and reloading changes nothing. */
function isPeriodLocked(error: unknown): boolean {
  return error instanceof ApiError && error.status === 409 && (error.data as { code?: string } | undefined)?.code === 'period_locked';
}

/** The server refused because the screen's version was behind: the rules or the work changed after it loaded. */
function isConflict(error: unknown): boolean {
  return error instanceof ApiError && error.status === 409 && !isPeriodLocked(error);
}

const LOCKED_HELP = 'An organization admin can unlock the period in Shift review, then you can correct this.';

const CONFLICT_HELP = 'We refreshed the list with the latest. Check it, then try again.';

const RETIRED_WORD: Record<string, string> = { archived: 'archived', merged: 'merged' };

/** Choices already on the work that Tax archived or merged since, by id, labelled so they can stay chosen. */
function retiredLabels(lines: WorkDetailLine[]): Record<string, string> {
  const labels: Record<string, string> = {};
  lines.forEach((line) => {
    [line.client, line.category, line.task].forEach((choice) => {
      if (choice && choice.status && choice.status !== 'active') labels[choice.id] = `${choice.name} (${RETIRED_WORD[choice.status] ?? 'no longer available'})`;
    });
  });
  return labels;
}

/** The saved choice, when the catalog no longer offers it, so the line keeps showing what it holds. */
function RetiredOption({ id, offered, labels }: { id: string; offered: Array<{ id: string }>; labels: Record<string, string> }) {
  if (!id || offered.some((row) => row.id === id) || !labels[id]) return null;
  return <option value={id}>{labels[id]}</option>;
}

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

function StaffLinesEditor({ lines, onChange, catalog, workDate, problems, retired }: {
  lines: WorkLineDraft[]; onChange: (lines: WorkLineDraft[]) => void; catalog: WorkChoiceCatalog; workDate: string;
  problems: Record<string, string>; retired: Record<string, string>;
}) {
  const update = (key: string, patch: Partial<WorkLineDraft>) => onChange(lines.map((line) => (line.key === key ? applyLinePatch(catalog, line, patch) : line)));

  return (
    <ol className="space-y-3" aria-label="Corrected lines">
      {lines.map((line, index) => {
        const tasks = tasksForCategory(catalog, line.categoryId);
        const categories = categoriesForClient(catalog, line.clientId);
        const id = `wd-${line.key}`;
        // A saved period outside the usual range stays chosen, at the top of its group.
        const periodGroups = periodOptionGroups(workDate, line.period);
        return (
          <li key={line.key} className="rounded-xl border border-neutral-200 p-3" data-testid="correction-line">
            <div className="grid gap-2 sm:grid-cols-6">
              <label className="text-xs font-medium text-neutral-700 sm:col-span-1">Hours
                <input id={`${id}-hours`} className={controlClassName()} inputMode="numeric" value={line.hours} onChange={(event) => update(line.key, { hours: event.target.value })} />
              </label>
              <label className="text-xs font-medium text-neutral-700 sm:col-span-1">Minutes
                <input id={`${id}-minutes`} className={controlClassName()} inputMode="numeric" value={line.minutes} onChange={(event) => update(line.key, { minutes: event.target.value })} />
              </label>
              <label className="text-xs font-medium text-neutral-700 sm:col-span-2">Client
                <select className={controlClassName()} value={line.clientId} onChange={(event) => update(line.key, { clientId: event.target.value })}>
                  <option value="">Choose a client</option>
                  <RetiredOption id={line.clientId} offered={catalog.clients} labels={retired} />
                  {catalog.clients.map((client) => <option key={client.id} value={client.id}>{client.name}</option>)}
                </select>
              </label>
              <label className="text-xs font-medium text-neutral-700 sm:col-span-2">Category
                <select className={controlClassName()} value={line.categoryId} disabled={!line.clientId} onChange={(event) => update(line.key, { categoryId: event.target.value })}>
                  <option value="">Choose a category</option>
                  <RetiredOption id={line.categoryId} offered={categories} labels={retired} />
                  {categories.map((category) => <option key={category.id} value={category.id}>{category.name}</option>)}
                </select>
              </label>
              <label className="text-xs font-medium text-neutral-700 sm:col-span-2">Task
                <select className={controlClassName()} value={line.taskId} disabled={tasks.length === 0 && !line.taskId} onChange={(event) => update(line.key, { taskId: event.target.value })}>
                  <option value="">{tasks.length ? 'Choose a task' : 'No tasks for this category'}</option>
                  <RetiredOption id={line.taskId} offered={tasks} labels={retired} />
                  {tasks.map((task) => <option key={task.id} value={task.id}>{task.name}</option>)}
                </select>
              </label>
              <label className="text-xs font-medium text-neutral-700 sm:col-span-2">Service period
                <select className={controlClassName()} value={line.period} onChange={(event) => update(line.key, { period: event.target.value })}>
                  <option value="">No period</option>
                  {periodGroups.map((group) => (
                    <optgroup key={group.label} label={group.label}>
                      {group.options.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                    </optgroup>
                  ))}
                </select>
              </label>
              <label className="text-xs font-medium text-neutral-700 sm:col-span-2">Comments
                <input className={controlClassName()} maxLength={500} value={line.description} onChange={(event) => update(line.key, { description: event.target.value })} />
              </label>
            </div>
            <div className="mt-2 flex min-h-8 items-center justify-between gap-2">
              <p className="text-sm font-medium text-danger-700" aria-live="polite">{problems[line.key] ?? ''}</p>
              {lines.length > 1 && (
                <Button type="button" variant="ghost" size="sm" onClick={() => onChange(lines.filter((row) => row.key !== line.key))} aria-label={`Remove line ${index + 1}`}>
                  <Trash2 aria-hidden="true" className="size-4" />
                </Button>
              )}
            </div>
          </li>
        );
      })}
    </ol>
  );
}

function CorrectionForm({ item, catalog, rules, onDone, onConflict }: {
  item: WorkDetailItem; catalog: WorkChoiceCatalog; rules: WorkRules; onDone: (message: string) => void; onConflict: () => void;
}) {
  // Choices Tax archived or merged since stay on the lines already holding them, so fixing one line doesn't mean rewriting another.
  const [lines, setLines] = useState<WorkLineDraft[]>(() => item.lines.flatMap((line) => {
    const saved = parseSavedLine(line);
    return saved ? [draftFromSaved(saved, { keepRetired: true })] : [];
  }));
  const retired = retiredLabels(item.lines);
  const [reason, setReason] = useState('');
  const [actionKey, setActionKey] = useState<string | null>(null);
  const [tried, setTried] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const check = checkLines(lines, { catalog, rules, workDate: item.work_date, targetMinutes: item.total_minutes });

  const change = (next: WorkLineDraft[]) => {
    setActionKey(null);
    setError('');
    setLines(next);
  };

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setTried(true);
    setError('');
    if (!check.ok || !reason.trim()) {
      setError(!reason.trim() ? 'Enter a reason for the correction.' : 'Fix the lines marked above. They must add up to the recorded time.');
      return;
    }
    const key = actionKey ?? createActionKey();
    setActionKey(key);
    setSaving(true);
    try {
      const body = { action_key: key, expected_version: item.version, reason: reason.trim(), lines: lines.map(toApiLine) };
      if (item.kind === 'shift' && item.shift_id) await timekeepingWorkDetailsApi.correctShift(item.shift_id, body);
      else if (item.work_log_id) await timekeepingWorkDetailsApi.correctDayLog(item.work_log_id, body);
      onDone(`Corrected ${item.employee.name}'s time for ${dayLabel(item.work_date)}.`);
    } catch (err) {
      if (isPeriodLocked(err)) {
        // Not a stale version: keep the form as typed and say where the lock can be lifted.
        setError(`${errorText(err, 'This time is in a locked period.')} ${LOCKED_HELP}`);
      } else if (isConflict(err)) {
        // The version is stale: reload so a second Save carries the current one.
        setActionKey(null);
        setError(`${errorText(err, 'This work changed after you opened it.')} ${CONFLICT_HELP}`);
        onConflict();
      } else {
        setError(errorText(err, 'Could not save the correction.'));
      }
    } finally {
      setSaving(false);
    }
  }

  const remaining = check.remainingMinutes ?? 0;
  return (
    <form className="mt-3 space-y-3" onSubmit={(event) => { void submit(event); }} noValidate aria-label={`Correct ${item.employee.name} on ${item.work_date}`}>
      <StaffLinesEditor lines={lines} onChange={change} catalog={catalog} workDate={item.work_date} problems={tried ? check.problems : {}} retired={retired} />
      <div className="flex flex-wrap items-center justify-between gap-2">
        <Button type="button" variant="outline" size="sm" onClick={() => change([...lines, newDraftLine(remaining > 0 ? minutesToFields(remaining) : {})])}>
          <Plus aria-hidden="true" className="mr-1 size-4" /> Add line
        </Button>
        <p className="text-sm font-semibold tabular-nums" role="status" data-testid="correction-remaining">
          {remaining === 0 ? `All ${durationLabel(item.total_minutes)} allocated` : remaining > 0 ? `${durationLabel(remaining)} left of ${durationLabel(item.total_minutes)}` : `${durationLabel(-remaining)} over`}
        </p>
      </div>
      <label className="block text-sm font-medium text-neutral-800">Reason for the correction
        <textarea className="mt-1 block w-full rounded-xl border p-3 text-base sm:text-sm" rows={2} maxLength={500} value={reason} onChange={(event) => setReason(event.target.value)} />
      </label>
      <Button type="submit" disabled={saving}>{saving ? 'Saving…' : 'Save correction'}</Button>
      <div className="min-h-12">{error && <Alert tone="error">{error}</Alert>}</div>
    </form>
  );
}

function ItemRow({ item, catalog, rules, onChanged, onConflict, approve }: {
  item: WorkDetailItem; catalog: WorkChoiceCatalog | null; rules: WorkRules; onChanged: (message: string) => void; onConflict: () => void; approve?: boolean;
}) {
  const [open, setOpen] = useState(false);
  const [approving, setApproving] = useState(false);
  const [approveError, setApproveError] = useState('');
  const missing = item.lines.some((line) => line.missing.length > 0);
  const blocked = item.self_review_blocked;
  // Why Approve is off, said in words (a tooltip alone never reaches touch or screen readers).
  const approveWhy = blocked ? "This is your own time, so someone else has to approve it." : missing ? 'Correct the missing details first, then approve.' : '';
  const whyId = `why-${item.key.replace(/[^a-z0-9]/gi, '-')}`;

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
            <Button type="button" size="sm" variant="outline" onClick={() => setOpen((value) => !value)} aria-expanded={open} disabled={blocked}>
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
        <CorrectionForm item={item} catalog={catalog} rules={rules} onConflict={onConflict} onDone={(message) => { setOpen(false); onChanged(message); }} />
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
      {!workspace.enabled && <Alert tone="warning">Work details need the practice company&apos;s client choices. Refresh them on Client &amp; task choices first.</Alert>}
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
