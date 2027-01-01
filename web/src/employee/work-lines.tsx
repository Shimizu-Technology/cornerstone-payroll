import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowLeft, CalendarDays, ChartColumn, ClipboardList, Plus, Scissors, Send, Trash2 } from 'lucide-react';
import {
  applyLinePatch, categoriesForClient, checkLines, durationLabel, MAX_COMMENT_LENGTH, minutesToFields, missingSentence, newDraftLine,
  periodLabel, periodOptionGroups, tasksForCategory, toApiLine, usableLine, usableLines,
  type MissingDetail, type WorkChoiceCatalog, type WorkLineDraft, type WorkLineInput, type WorkRules,
} from '@/lib/work-lines';
import { cn } from '@/lib/utils';
import { EmployeeApiError, type EmployeeApiErrorKind } from './api';
import { contractorWording } from './contractor-wording';
import { useIsContractor, useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { useEmployeeData } from './useEmployeeData';
import { Card, Chip, EmpButton, Field, FormMessage, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { parseLineProblems, type SavedWorkLog, type WorkLinesState, type WorkSession } from './work-lines-contracts';
import { WORK_SUMMARY_PATH } from './work-summary';
import { readWorkLineDrafts, writeWorkLineDrafts, type WorkLineDrafts } from './workLineDrafts';

/** Log my day and splitting a clock session (p2.03), under the time clock. */
export const WORK_LINES_PATH = '/clock/work';

function createActionKey(prefix: string): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return `${prefix}_${crypto.randomUUID()}`;
  return `${prefix}_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 12)}`;
}

function dateLabel(isoDay: string): string {
  const [year, month, day] = isoDay.split('-').map(Number);
  return new Intl.DateTimeFormat('en-US', { weekday: 'short', month: 'short', day: 'numeric', timeZone: 'UTC' })
    .format(new Date(Date.UTC(year, month - 1, day)));
}

function timeLabel(iso: string | null): string {
  if (!iso) return '';
  return new Intl.DateTimeFormat('en-US', { hour: 'numeric', minute: '2-digit', timeZone: 'Pacific/Guam' }).format(new Date(iso));
}

/** Said neutrally to a 1099 contractor, who has no manager or employer there (review 2, point 7). */
function submitErrorMessage(error: unknown, contractor: boolean): string {
  const text = employeeSubmitErrorMessage(error);
  return contractor ? contractorWording(text) : text;
}

function employeeSubmitErrorMessage(error: unknown): string {
  if (!(error instanceof EmployeeApiError)) return "We couldn't save these lines. Try again.";
  switch (error.kind) {
    case 'work_details_required': return 'Some lines need more details. Fix the lines marked below.';
    case 'split_total_mismatch': return "The lines don't add up to the session's time. Adjust them so nothing is left over.";
    case 'invalid_service_period': return 'Choose a month, quarter or year for the service period.';
    case 'invalid_work_date': return 'Choose a work date from the last 31 days, up to today.';
    case 'invalid_minutes': return 'Each line needs between 1 minute and 24 hours, and a day can hold up to 24 hours.';
    case 'work_choice_retired':
    case 'work_choice_merged':
    case 'invalid_work_choice':
    case 'category_not_for_client':
    case 'category_required_for_task':
    case 'client_required':
      return 'A client, category or task changed in the list. Choose again for the line marked below.';
    case 'shift_already_split': return 'This session was already split. Ask your manager if a line needs to change.';
    case 'shift_not_completed': return 'Clock out before splitting this session.';
    case 'session_too_old': return 'Only sessions from the last 31 days can be split here. Ask your manager to correct older ones.';
    case 'work_lines_unavailable': return "Work lines aren't available for your employer right now. Your lines are still here.";
    case 'work_log_key_reused': return 'These lines changed while they were saving. Check the list, then submit again.';
    case 'offline': return "You're offline. Your lines are still here: submit again once you're connected.";
    case 'network': return "We couldn't reach the server. Your lines are still here: submit again.";
    default: return "We couldn't save these lines. Your lines are still here: try again.";
  }
}

const UNCERTAIN_OUTCOME_KINDS = new Set<EmployeeApiErrorKind>(['offline', 'network', 'server', 'rate_limited']);

/** True when the server may have already committed the submission (lost response, offline, 5xx, timeout, rate limit). */
function isUncertainOutcome(error: unknown): boolean {
  if (!(error instanceof EmployeeApiError)) return true;
  if (UNCERTAIN_OUTCOME_KINDS.has(error.kind)) return true;
  return error.status !== null && (error.status >= 500 || error.status === 408 || error.status === 429);
}

/** The line numbers a refusal names, mapped back to the editor's lines. */
function serverProblems(error: unknown, lines: WorkLineDraft[]): Record<string, string> {
  if (!(error instanceof EmployeeApiError) || !error.details) return {};
  const problems: Record<string, string> = {};
  parseLineProblems(error.details).forEach(({ line, missing }) => {
    const target = lines[line - 1];
    if (target) problems[target.key] = missingSentence(missing as MissingDetail[]);
  });
  const single = error.details.line;
  if (typeof single === 'number' && lines[single - 1] && typeof error.details.error === 'string') {
    problems[lines[single - 1].key] = error.details.error.replace(/^Line \d+:\s*/, '');
  }
  return problems;
}

interface EditorProps {
  idPrefix: string;
  lines: WorkLineDraft[];
  onChange: (lines: WorkLineDraft[]) => void;
  catalog: WorkChoiceCatalog;
  rules: WorkRules | null;
  workDate: string;
  /** A session's worked minutes, which the lines must add up to. Null for Log my day. */
  targetMinutes: number | null;
  recentClientIds: string[];
  recentDescriptions: string[];
  /** Shown only after a save was tried, so a new line doesn't start out red. */
  problems: Record<string, string>;
  maxLines: number;
  disabled: boolean;
}

/**
 * The work lines, each in the owner's order: time, client, category, task,
 * service period, comments. Every line keeps a slot for its problem so a
 * message never moves the lines or the save button below them (UI-07).
 */
export function WorkLinesEditor({
  idPrefix, lines, onChange, catalog, rules, workDate, targetMinutes, recentClientIds, recentDescriptions, problems, maxLines, disabled,
}: EditorProps): ReactElement {
  const check = checkLines(lines, { catalog, rules, workDate, targetMinutes });
  const recent = recentClientIds.map((id) => catalog.clients.find((client) => client.id === id)).filter((client) => client !== undefined);
  const required = Boolean(rules?.requiredFrom && workDate >= rules.requiredFrom);
  const descriptionsId = `${idPrefix}-recent-descriptions`;
  const pendingFocus = useRef<string | null>(null);

  useEffect(() => {
    if (!pendingFocus.current) return;
    document.getElementById(`${idPrefix}-${pendingFocus.current}-hours`)?.focus();
    pendingFocus.current = null;
  });

  // A client that takes other categories (or none) clears the category, and a new category (or none) clears the task.
  const update = (key: string, patch: Partial<WorkLineDraft>): void => {
    onChange(lines.map((line) => (line.key === key ? applyLinePatch(catalog, line, patch) : line)));
  };

  const addLine = (): void => {
    const last = lines[lines.length - 1];
    const remaining = check.remainingMinutes;
    const added = newDraftLine({
      ...(remaining && remaining > 0 ? minutesToFields(remaining) : {}),
      period: last?.period ?? '',
    });
    pendingFocus.current = added.key;
    onChange([...lines, added]);
  };

  const summary = targetMinutes === null
    ? `Total ${durationLabel(check.totalMinutes)}`
    : check.remainingMinutes === 0
      ? `All ${durationLabel(targetMinutes)} allocated`
      : (check.remainingMinutes ?? 0) > 0
        ? `${durationLabel(check.remainingMinutes ?? 0)} left to allocate of ${durationLabel(targetMinutes)}`
        : `${durationLabel(-(check.remainingMinutes ?? 0))} over the session's ${durationLabel(targetMinutes)}`;
  const balanced = targetMinutes === null ? check.totalMinutes > 0 : check.remainingMinutes === 0;

  return (
    <div className="space-y-4" data-testid={`${idPrefix}-editor`}>
      {required && (
        <p className="emp-hint">
          From {dateLabel(rules?.requiredFrom ?? workDate)}, every line needs a client and a category
          {rules?.taskRequired ? ', and a task when the category has tasks' : ''}.
        </p>
      )}
      <datalist id={descriptionsId}>
        {recentDescriptions.map((description) => <option key={description} value={description} />)}
      </datalist>
      <ol className="space-y-4" aria-label="Work lines">
        {lines.map((line, index) => {
          const categories = categoriesForClient(catalog, line.clientId);
          const tasks = tasksForCategory(catalog, line.categoryId);
          const problem = problems[line.key] ?? '';
          const base = `${idPrefix}-${line.key}`;
          // A saved period outside the usual range stays chosen, at the top of its group.
          const periodGroups = periodOptionGroups(workDate, line.period);
          return (
            <li key={line.key} className="emp-work-line" data-testid="work-line">
              <div className="flex items-center justify-between gap-2">
                <h3 className="emp-sublabel">Line {index + 1}</h3>
                {lines.length > 1 && (
                  <EmpButton variant="quiet" className="emp-btn-small" disabled={disabled} aria-label={`Remove line ${index + 1}`}
                    onClick={() => onChange(lines.filter((row) => row.key !== line.key))}>
                    <Trash2 aria-hidden="true" className="size-4" />
                    Remove
                  </EmpButton>
                )}
              </div>
              <fieldset className="grid grid-cols-2 gap-3">
                <legend className="sr-only">Time for line {index + 1}</legend>
                <Field id={`${base}-hours`} label="Hours" type="text" inputMode="numeric" autoComplete="off" value={line.hours} disabled={disabled}
                  onChange={(event) => update(line.key, { hours: event.target.value })} />
                <Field id={`${base}-minutes`} label="Minutes" type="text" inputMode="numeric" autoComplete="off" value={line.minutes} disabled={disabled}
                  onChange={(event) => update(line.key, { minutes: event.target.value })} />
              </fieldset>
              <div className="emp-work-line-grid">
                <div className="emp-field">
                  <label htmlFor={`${base}-client`} className="emp-label">Client{required ? '' : ' (optional)'}</label>
                  <select id={`${base}-client`} className="emp-input" value={line.clientId} disabled={disabled}
                    onChange={(event) => update(line.key, { clientId: event.target.value })}>
                    <option value="">Choose a client</option>
                    {recent.length > 0 && (
                      <optgroup label="Recent clients">
                        {recent.map((client) => <option key={`recent-${client.id}`} value={client.id}>{client.name}</option>)}
                      </optgroup>
                    )}
                    <optgroup label="All clients">
                      {catalog.clients.map((client) => <option key={client.id} value={client.id}>{client.name}</option>)}
                    </optgroup>
                  </select>
                </div>
                <div className="emp-field">
                  <label htmlFor={`${base}-category`} className="emp-label">Category{required ? '' : ' (optional)'}</label>
                  <select id={`${base}-category`} className="emp-input" value={line.categoryId} disabled={disabled || !line.clientId}
                    onChange={(event) => update(line.key, { categoryId: event.target.value })}>
                    <option value="">{line.clientId ? 'Choose a category' : 'Choose a client first'}</option>
                    {categories.map((category) => <option key={category.id} value={category.id}>{category.name}</option>)}
                  </select>
                </div>
                <div className="emp-field">
                  <label htmlFor={`${base}-task`} className="emp-label">Task</label>
                  <select id={`${base}-task`} className="emp-input" value={line.taskId} disabled={disabled || tasks.length === 0}
                    onChange={(event) => update(line.key, { taskId: event.target.value })}>
                    <option value="">{!line.categoryId ? 'Choose a category first' : tasks.length === 0 ? 'No tasks for this category' : 'Choose a task'}</option>
                    {tasks.map((task) => <option key={task.id} value={task.id}>{task.name}</option>)}
                  </select>
                </div>
                <div className="emp-field">
                  <label htmlFor={`${base}-period`} className="emp-label">Service period</label>
                  <select id={`${base}-period`} className="emp-input" value={line.period} disabled={disabled}
                    onChange={(event) => update(line.key, { period: event.target.value })}>
                    <option value="">No period</option>
                    {periodGroups.map((group) => (
                      <optgroup key={group.label} label={group.label}>
                        {group.options.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                      </optgroup>
                    ))}
                  </select>
                </div>
              </div>
              <Field id={`${base}-comments`} label="Comments (optional)" type="text" list={descriptionsId} maxLength={MAX_COMMENT_LENGTH}
                autoComplete="off" value={line.description} disabled={disabled}
                onChange={(event) => update(line.key, { description: event.target.value })} />
              {/* Always present, so a problem never shifts what comes after it. */}
              <p id={`${base}-problem`} className="emp-field-error emp-work-line-problem" aria-live="polite" data-testid="work-line-problem">{problem}</p>
            </li>
          );
        })}
      </ol>
      <div className="flex items-center justify-between gap-3">
        <EmpButton variant="secondary" className="emp-btn-small" disabled={disabled || lines.length >= maxLines} onClick={addLine}>
          <Plus aria-hidden="true" className="size-4" />
          {targetMinutes !== null && lines.length === 1 ? 'Split across another client' : 'Add line'}
        </EmpButton>
      </div>
      <p role="status" aria-live="polite" data-testid={`${idPrefix}-summary`}
        className={cn('emp-work-summary', balanced ? 'emp-work-summary-ok' : 'emp-work-summary-warn')}>
        {summary}
      </p>
    </div>
  );
}

function SavedLines({ log }: { log: SavedWorkLog }): ReactElement {
  return (
    <ul className="space-y-1 text-sm text-neutral-700">
      {log.lines.map((line) => {
        const period = periodLabel(line.periodType, line.periodStart);
        const names = [line.client?.name ?? 'No client', line.category?.name, line.task?.name].filter(Boolean).join(' · ');
        return (
          <li key={line.position} className="flex justify-between gap-3">
            <span className="min-w-0 [overflow-wrap:anywhere]">
              {names}
              {period && <span className="text-neutral-500"> · {period}</span>}
              {line.description && <span className="block text-neutral-500">{line.description}</span>}
            </span>
            <span className="shrink-0 font-semibold tabular-nums">{durationLabel(line.minutes)}</span>
          </li>
        );
      })}
    </ul>
  );
}

function reviewChip(log: SavedWorkLog, contractor: boolean): ReactElement | null {
  if (log.reviewStatus === 'approved') return <Chip tone="good">Approved</Chip>;
  if (log.reviewStatus === 'pending') return <Chip tone="warn">Waiting for review</Chip>;
  return log.corrected ? <Chip tone="neutral">{contractor ? 'Corrected by the company' : 'Corrected by your manager'}</Chip> : null;
}

interface FormContext {
  linkId: string;
  data: WorkLinesState;
  catalog: WorkChoiceCatalog;
  drafts: WorkLineDrafts;
  updateDrafts: (updater: (current: WorkLineDrafts) => WorkLineDrafts) => void;
  reload: () => void;
  disabled: boolean;
}

interface PendingDayAttempt {
  actionKey: string;
  workDate: string;
  lines: WorkLineInput[];
}

function DayLogForm({ ctx, onSaved }: { ctx: FormContext; onSaved: (log: SavedWorkLog) => void }): ReactElement {
  const { api } = useReadySession();
  const contractor = useIsContractor();
  const { data, catalog, drafts, updateDrafts, reload, linkId, disabled } = ctx;
  const [restored, setRestored] = useState(Boolean(drafts.day));
  // The slot for the restored notice is kept once there is one, so it going away moves nothing.
  const [noticeSlot] = useState(Boolean(drafts.day));
  // Built once, so a render before the first edit doesn't mint a new line key and remount Line 1.
  const fresh = useMemo(() => ({ workDate: data.latestWorkDate, lines: [newDraftLine()], actionKey: null as string | null }), [data.latestWorkDate]);
  const saved = drafts.day;
  const day = saved ? { ...saved, lines: usableLines(catalog, saved.lines) } : fresh;
  const [pendingAttempt, setPendingAttempt] = useState<PendingDayAttempt | null>(() => (
    saved?.unconfirmed && saved.actionKey
      ? { actionKey: saved.actionKey, workDate: saved.workDate, lines: usableLines(catalog, saved.lines).map(toApiLine) }
      : null
  ));
  const [showProblems, setShowProblems] = useState(false);
  const [serverLineProblems, setServerLineProblems] = useState<Record<string, string>>({});
  const [message, setMessage] = useState<{ tone: 'bad' | 'good'; text: string } | null>(null);
  const [saving, setSaving] = useState(false);
  const hasUnconfirmed = Boolean(pendingAttempt || (saved?.unconfirmed && saved.actionKey));
  const dateError = day.workDate < data.earliestWorkDate || day.workDate > data.latestWorkDate
    ? `Choose a date from ${dateLabel(data.earliestWorkDate)} to ${dateLabel(data.latestWorkDate)}.` : null;

  const change = (patch: Partial<typeof day>): void => {
    // Do not discard an unconfirmed attempt's action key on edit; the user must retry or explicitly discard it first.
    if (hasUnconfirmed) return;
    setMessage(null);
    setServerLineProblems({});
    // Any edit before an unconfirmed save makes this a different submission, so it gets a new key.
    updateDrafts((current) => {
      if (current.day?.unconfirmed) return current;
      const base = current.day ? { ...current.day, lines: usableLines(catalog, current.day.lines) } : fresh;
      return { ...current, day: { ...base, ...patch, actionKey: null, unconfirmed: false } };
    });
  };

  const discardUnconfirmed = (): void => {
    const pendingKey = pendingAttempt?.actionKey ?? saved?.actionKey ?? null;
    setPendingAttempt(null);
    setRestored(false);
    setShowProblems(false);
    setServerLineProblems({});
    setMessage(null);
    updateDrafts((current) => (
      !pendingKey || current.day?.actionKey === pendingKey ? { ...current, day: null } : current
    ));
  };

  const check = checkLines(day.lines, { catalog, rules: data.rules, workDate: day.workDate, targetMinutes: null });
  const problems = showProblems ? { ...check.problems, ...serverLineProblems } : serverLineProblems;

  async function submit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    setMessage(null);
    let actionKey: string;
    let submittedWorkDate: string;
    let submittedLines: WorkLineInput[];

    if (hasUnconfirmed) {
      const attempt = pendingAttempt ?? {
        actionKey: saved?.actionKey ?? createActionKey('day'),
        workDate: day.workDate,
        lines: day.lines.map(toApiLine),
      };
      actionKey = attempt.actionKey;
      submittedWorkDate = attempt.workDate;
      submittedLines = attempt.lines;
    } else {
      setShowProblems(true);
      if (!check.ok || dateError) {
        setMessage({ tone: 'bad', text: check.totalMinutes > 1440 ? 'A day can hold up to 24 hours.' : 'Fix the lines marked above, then submit.' });
        return;
      }
      actionKey = day.actionKey ?? createActionKey('day');
      submittedWorkDate = day.workDate;
      submittedLines = day.lines.map(toApiLine);
      updateDrafts((current) => ({
        ...current,
        day: { workDate: submittedWorkDate, lines: day.lines, actionKey, unconfirmed: false },
      }));
    }

    setSaving(true);
    try {
      const result = await api.submitDayLog(linkId, actionKey, { workDate: submittedWorkDate, lines: submittedLines });
      setPendingAttempt(null);
      setRestored(false);
      setShowProblems(false);
      updateDrafts((current) => (current.day?.actionKey === actionKey ? { ...current, day: null } : current));
      setMessage({ tone: 'good', text: `Submitted ${durationLabel(result.workLog.totalMinutes)} for ${dateLabel(result.workLog.workDate)}. It's waiting for review.` });
      onSaved(result.workLog);
    } catch (error) {
      if (isUncertainOutcome(error)) {
        setPendingAttempt({ actionKey, workDate: submittedWorkDate, lines: submittedLines });
        updateDrafts((current) => (
          current.day?.actionKey === actionKey
            ? { ...current, day: { ...current.day, unconfirmed: true } }
            : current
        ));
      } else {
        setPendingAttempt(null);
        updateDrafts((current) => (
          current.day?.actionKey === actionKey
            ? { ...current, day: { ...current.day, actionKey: null, unconfirmed: false } }
            : current
        ));
      }
      setServerLineProblems(serverProblems(error, day.lines));
      setMessage({ tone: 'bad', text: submitErrorMessage(error, contractor) });
    } finally {
      setSaving(false);
    }
  }

  return (
    <form className="space-y-4" onSubmit={(event) => { void submit(event); }} noValidate aria-label="Log my day">
      {noticeSlot && (
        <div className="emp-work-message-slot" data-testid="day-restored-slot">
          {restored && <FormMessage tone="info">We kept the lines you hadn&apos;t submitted yet.</FormMessage>}
        </div>
      )}
      <div>
        <Field label="Work date" id="emp-day-log-date" type="date" required min={data.earliestWorkDate} max={data.latestWorkDate}
          value={day.workDate} disabled={disabled || saving || hasUnconfirmed} aria-invalid={showProblems && dateError ? true : undefined}
          aria-describedby="emp-day-log-date-problem" onChange={(event) => change({ workDate: event.target.value })} />
        {/* Always present, so a date problem never moves the lines or the submit button (UI-07). */}
        <p id="emp-day-log-date-problem" className="emp-field-error emp-work-line-problem" aria-live="polite" data-testid="day-date-problem">
          {showProblems ? dateError : null}
        </p>
      </div>
      <WorkLinesEditor idPrefix="day" lines={day.lines} onChange={(lines) => change({ lines })} catalog={catalog} rules={data.rules}
        workDate={day.workDate} targetMinutes={null} recentClientIds={data.recentClientIds} recentDescriptions={data.recentDescriptions}
        problems={problems} maxLines={data.maxLines} disabled={disabled || saving || hasUnconfirmed} />
      <EmpButton type="submit" block disabled={disabled || saving}>
        <Send aria-hidden="true" className="size-5" />
        {saving ? 'Submitting…' : 'Submit for review'}
      </EmpButton>
      <div className="emp-work-message-slot">{message && <FormMessage tone={message.tone}>{message.text}</FormMessage>}</div>
      {hasUnconfirmed && (
        <div className="space-y-2 rounded-xl border border-amber-200 bg-amber-50 p-3 text-sm text-amber-950" data-testid="day-unconfirmed-actions">
          <p>
            We couldn&apos;t confirm whether this submission landed. Submit again to safely retry with the same entry, check Submitted days, or discard it after checking.
          </p>
          <div className="flex flex-wrap gap-2">
            <EmpButton variant="secondary" className="emp-btn-small" disabled={saving} onClick={reload}>
              Check submitted days
            </EmpButton>
            <EmpButton variant="quiet" className="emp-btn-small" disabled={saving} onClick={discardUnconfirmed}>
              Discard &amp; start a new entry
            </EmpButton>
          </div>
        </div>
      )}
    </form>
  );
}

/** One line of the session's worked time under the choice it started with, if that choice is still on offer. */
function initialSplitLines(session: WorkSession, catalog: WorkChoiceCatalog): WorkLineDraft[] {
  const choice = session.startedUnder;
  const live = (status: string | null | undefined): boolean => status === undefined || status === null || status === 'active';
  return [usableLine(catalog, newDraftLine({
    ...minutesToFields(session.workedMinutes),
    clientId: choice && live(choice.clientStatus) ? choice.clientId : '',
    categoryId: choice && live(choice.categoryStatus) ? choice.categoryId ?? '' : '',
    taskId: choice && live(choice.taskStatus) ? choice.taskId ?? '' : '',
  }))];
}

function SplitForm({ ctx, session, onSaved }: { ctx: FormContext; session: WorkSession; onSaved: (log: SavedWorkLog) => void }): ReactElement {
  const { api } = useReadySession();
  const contractor = useIsContractor();
  const { data, catalog, drafts, updateDrafts, linkId, disabled } = ctx;
  const [restored, setRestored] = useState(Boolean(drafts.splits[session.shiftId]));
  const [noticeSlot] = useState(Boolean(drafts.splits[session.shiftId]));
  // Built once, so a render before the first edit doesn't mint a new line key and remount Line 1.
  const fresh = useMemo(() => ({ lines: initialSplitLines(session, catalog), actionKey: null as string | null }), [session, catalog]);
  const saved = drafts.splits[session.shiftId];
  const draft = saved ? { ...saved, lines: usableLines(catalog, saved.lines) } : fresh;
  const [showProblems, setShowProblems] = useState(false);
  const [serverLineProblems, setServerLineProblems] = useState<Record<string, string>>({});
  const [message, setMessage] = useState<{ tone: 'bad' | 'good'; text: string } | null>(null);
  const [saving, setSaving] = useState(false);
  const check = checkLines(draft.lines, { catalog, rules: data.rules, workDate: session.workDate, targetMinutes: session.workedMinutes });
  const problems = showProblems ? { ...check.problems, ...serverLineProblems } : serverLineProblems;

  const change = (lines: WorkLineDraft[]): void => {
    setMessage(null);
    setServerLineProblems({});
    updateDrafts((current) => ({ ...current, splits: { ...current.splits, [session.shiftId]: { lines, actionKey: null } } }));
  };

  async function submit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    setShowProblems(true);
    setMessage(null);
    if (!check.ok) {
      setMessage({ tone: 'bad', text: check.remainingMinutes ? "The lines must add up to the session's time." : 'Fix the lines marked above, then save.' });
      return;
    }
    const actionKey = draft.actionKey ?? createActionKey('split');
    updateDrafts((current) => ({ ...current, splits: { ...current.splits, [session.shiftId]: { lines: draft.lines, actionKey } } }));
    setSaving(true);
    try {
      const result = await api.splitSession(linkId, actionKey, { shiftId: session.shiftId, lines: draft.lines.map(toApiLine) });
      setRestored(false);
      updateDrafts((current) => {
        if (current.splits[session.shiftId]?.actionKey !== actionKey) return current;
        const rest = { ...current.splits };
        delete rest[session.shiftId];
        return { ...current, splits: rest };
      });
      onSaved(result.workLog);
    } catch (error) {
      if (error instanceof EmployeeApiError && error.kind === 'work_log_key_reused') {
        updateDrafts((current) => {
          const existing = current.splits[session.shiftId];
          if (!existing || existing.actionKey !== actionKey) return current;
          return { ...current, splits: { ...current.splits, [session.shiftId]: { ...existing, actionKey: null } } };
        });
      }
      setServerLineProblems(serverProblems(error, draft.lines));
      setMessage({ tone: 'bad', text: submitErrorMessage(error, contractor) });
    } finally {
      setSaving(false);
    }
  }

  return (
    <form className="space-y-4" onSubmit={(event) => { void submit(event); }} noValidate aria-label={`Split the session on ${dateLabel(session.workDate)}`}>
      {noticeSlot && (
        <div className="emp-work-message-slot" data-testid="split-restored-slot">
          {restored && <FormMessage tone="info">We kept the split you hadn&apos;t saved yet.</FormMessage>}
        </div>
      )}
      <WorkLinesEditor idPrefix={`split-${session.shiftId}`} lines={draft.lines} onChange={change} catalog={catalog} rules={data.rules}
        workDate={session.workDate} targetMinutes={session.workedMinutes} recentClientIds={data.recentClientIds}
        recentDescriptions={data.recentDescriptions} problems={problems} maxLines={data.maxLines} disabled={disabled || saving} />
      <EmpButton type="submit" block disabled={disabled || saving}>
        <Scissors aria-hidden="true" className="size-5" />
        {saving ? 'Saving…' : 'Save split'}
      </EmpButton>
      <div className="emp-work-message-slot">{message && <FormMessage tone={message.tone}>{message.text}</FormMessage>}</div>
    </form>
  );
}

function SessionRow({ session, open, onOpen, ctx, onSaved }: {
  session: WorkSession; open: boolean; onOpen: (shiftId: string | null) => void; ctx: FormContext | null; onSaved: (log: SavedWorkLog) => void;
}): ReactElement {
  const range = `${timeLabel(session.clockedInAt)} – ${timeLabel(session.clockedOutAt)}`;
  return (
    <li className="emp-work-session" data-testid="work-session">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <p className="font-semibold">{dateLabel(session.workDate)} · {range}</p>
          <p className="text-sm text-neutral-600">
            {durationLabel(session.workedMinutes)} worked
            {session.startedUnder && ` · started under ${session.startedUnder.clientName}`}
          </p>
        </div>
        {session.workLog ? <Chip tone="good">Split</Chip> : ctx && session.splittable && !open && (
          <EmpButton variant="secondary" className="emp-btn-small" onClick={() => onOpen(session.shiftId)} disabled={ctx.disabled}>
            <Scissors aria-hidden="true" className="size-4" />
            Split
          </EmpButton>
        )}
      </div>
      {session.workLog && <div className="mt-2"><SavedLines log={session.workLog} /></div>}
      {ctx && open && !session.workLog && (
        <div className="mt-3">
          <SplitForm ctx={ctx} session={session} onSaved={onSaved} />
          <EmpButton variant="quiet" className="emp-btn-small mt-2" onClick={() => onOpen(null)}>Close without saving</EmpButton>
        </div>
      )}
    </li>
  );
}

export function WorkLinesScreen(): ReactElement {
  const { state: session, readOnly } = useReadySession();
  const contractor = session.info.workerType === '1099';
  const linkId = session.link.id;
  const enabled = Boolean(session.info.features.phoneClock);
  const { state, reload, update } = useEmployeeData<WorkLinesState>(
    enabled ? 'work-lines' : null,
    (client, id, signal) => client.workLines(id, signal),
    { refreshOnEntry: true },
  );
  const [params, setParams] = useSearchParams();
  const openShift = params.get('shift');
  const [drafts, setDrafts] = useState<WorkLineDrafts>(() => readWorkLineDrafts(linkId));
  const [splitSaved, setSplitSaved] = useState<string | null>(null);

  useEffect(() => setDrafts(readWorkLineDrafts(linkId)), [linkId]);

  const updateDrafts = useCallback((updater: (current: WorkLineDrafts) => WorkLineDrafts) => {
    setDrafts((current) => {
      const next = updater(current);
      writeWorkLineDrafts(linkId, next);
      return next;
    });
  }, [linkId]);

  // The tab and the open session live in the address, so back and reload return to them (UX-05).
  // Use a ref to the latest setParams so an in-flight submit completing after a tab switch never reverts the active tab.
  const setParamsRef = useRef(setParams);
  setParamsRef.current = setParams;
  const select = useCallback((next: { tab?: 'day' | 'split'; shift?: string | null }): void => {
    setParamsRef.current((prev) => {
      const query = new URLSearchParams(prev);
      if (next.tab) query.set('tab', next.tab);
      if (next.shift === null) query.delete('shift');
      else if (next.shift) query.set('shift', next.shift);
      return query;
    }, { replace: true });
  }, []);

  const back = (
    <Link to="/clock" className="emp-back" onClick={focusHeadingOnNextScreen}>
      <ArrowLeft aria-hidden="true" className="size-5" />
      Back to Time clock
    </Link>
  );

  const data = state.status === 'ready' ? state.data : null;
  const dataRef = useRef(data);
  dataRef.current = data;

  if (!enabled) {
    return (
      <Page title="Work details" before={back}>
        <Card><Placeholder icon={ClipboardList} title="Work lines are not available"><p>Time clock is not turned on for this {contractor ? 'company' : 'employer'}.</p></Placeholder></Card>
      </Page>
    );
  }

  const catalog = data?.catalog ?? null;
  const hasClients = Boolean(catalog?.clients.length);
  const tab = !hasClients || params.get('tab') === 'split' ? 'split' : 'day';
  const ctx: FormContext | null = hasClients && data && catalog ? { linkId, data, catalog, drafts, updateDrafts, reload, disabled: readOnly } : null;

  const onDaySaved = (log: SavedWorkLog): void => {
    const latest = dataRef.current;
    if (latest) update({ ...latest, dayLogs: [log, ...latest.dayLogs.filter((row) => row.id !== log.id)] });
  };
  const onSplitSaved = (log: SavedWorkLog): void => {
    const latest = dataRef.current;
    if (latest) update({ ...latest, sessions: latest.sessions.map((row) => (row.shiftId === log.shiftId ? { ...row, workLog: log, splittable: false } : row)) });
    setSplitSaved(`Saved the split for ${dateLabel(log.workDate)}.`);
    select({ shift: null });
  };

  return (
    <Page title="Work details" before={back}>
      {hasClients && <div role="tablist" aria-label="Work lines" className="emp-work-tabs" data-scroll-row>
        <button type="button" role="tab" aria-selected={tab === 'day'} className={cn('emp-work-tab', tab === 'day' && 'emp-work-tab-active')}
          onClick={() => select({ tab: 'day' })}>
          <CalendarDays aria-hidden="true" className="size-4" />
          Log my day
        </button>
        <button type="button" role="tab" aria-selected={tab === 'split'} className={cn('emp-work-tab', tab === 'split' && 'emp-work-tab-active')}
          onClick={() => select({ tab: 'split' })}>
          <Scissors aria-hidden="true" className="size-4" />
          Split a shift
        </button>
      </div>}

      {state.status === 'loading' && <Card><SkeletonRows rows={4} label="Loading your work lines" /></Card>}
      {state.status === 'error' && <Card><LoadProblem kind={state.kind} onRetry={reload} what="your work lines" /></Card>}
      {data && !hasClients && (
        <Card>
          <Placeholder icon={ClipboardList} title="Nothing to add here yet">
            <p>{contractor ? 'The company' : 'Your employer'} doesn't ask for hours by client right now. Clock in and out on Time clock as usual. Missed a clock-in or clock-out? Fix it there too.</p>
            <Link to="/clock" className="emp-btn emp-btn-primary mt-4" onClick={focusHeadingOnNextScreen}>Go to Time clock</Link>
          </Placeholder>
        </Card>
      )}

      {ctx && tab === 'day' && (
        <Card title="Log my day">
          <p className="mb-4 text-neutral-600">Add a line for each client and task you worked on. Lines are saved on this device until you submit them.</p>
          <DayLogForm key={linkId} ctx={ctx} onSaved={onDaySaved} />
        </Card>
      )}
      {data && (tab === 'day' || (!hasClients && data.dayLogs.length > 0)) && (
        <Card title="Submitted days">
          {data.dayLogs.length === 0 ? <p className="text-neutral-600">Nothing submitted in the last 31 days.</p> : (
            <ul className="emp-time-list" aria-label="Submitted days">
              {data.dayLogs.map((log) => (
                <li key={log.id} className="emp-time-row flex-col">
                  <div className="flex w-full items-center justify-between gap-2">
                    <p className="font-semibold">{dateLabel(log.workDate)} · {durationLabel(log.totalMinutes)}</p>
                    {reviewChip(log, contractor)}
                  </div>
                  <div className="w-full"><SavedLines log={log} /></div>
                </li>
              ))}
            </ul>
            )}
          </Card>
      )}

      {data && tab === 'split' && (hasClients || data.sessions.length > 0) && (
        <Card title="Recent shifts">
          {ctx && <p className="mb-4 text-neutral-600">Split a finished shift across clients and tasks. Your worked time stays the same.</p>}
          <div className="emp-work-message-slot">{splitSaved && <FormMessage tone="good">{splitSaved}</FormMessage>}</div>
          {data.sessions.length === 0 ? <p className="text-neutral-600">No finished shifts in the last 31 days.</p> : (
            <ul className="space-y-3" aria-label="Recent shifts">
              {data.sessions.map((row) => (
                <SessionRow key={row.shiftId} session={row} open={openShift === row.shiftId} ctx={ctx}
                  onOpen={(shiftId) => { setSplitSaved(null); select({ shift: shiftId }); }} onSaved={onSplitSaved} />
              ))}
            </ul>
          )}
        </Card>
      )}

      <Card title="Work summary">
        <p className="text-sm text-neutral-700">See your hours for a pay period by client and task, and download them as CSV or PDF.</p>
        <Link to={WORK_SUMMARY_PATH} className="emp-btn emp-btn-secondary emp-btn-small mt-3" onClick={focusHeadingOnNextScreen}>
          <ChartColumn aria-hidden="true" className="size-4" />
          View work summary
        </Link>
      </Card>
    </Page>
  );
}
