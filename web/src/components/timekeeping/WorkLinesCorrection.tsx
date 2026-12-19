import { useState, type FormEvent, type ReactNode } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { controlClassName } from '@/components/ui/field-styles';
import {
  CONFLICT_HELP, EXPORT_CONFIRM_LABEL, EXPORT_CONFIRM_MISSING, LOCKED_HELP, createActionKey, errorText, isConflict, isExportAcknowledgementRequired, isPeriodLocked,
} from '@/lib/work-line-corrections';
import type { WorkDetailLine } from '@/services/timekeeping-work-details';
import {
  applyLinePatch, categoriesForClient, checkLines, draftFromSaved, durationLabel, minutesToFields, newDraftLine, parseSavedLine,
  periodOptionGroups, tasksForCategory, toApiLine,
  type WorkChoiceCatalog, type WorkLineDraft, type WorkLineInput, type WorkRules,
} from '@/lib/work-lines';

/** The reviewer's line editor for correcting a session's or a day log's client, category and task (p2.03), shared by Work details and the hours report (p2.05). */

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

export interface CorrectionSubmit {
  action_key: string;
  reason: string;
  lines: WorkLineInput[];
}

/**
 * Corrects saved lines with a reason. The lines must still add up to totalMinutes.
 * With confirm, a checkbox the reviewer must tick before saving (exported time). When the server answers
 * that the time is in a saved export (the screen didn't know), the same checkbox appears and nothing is lost.
 */
export function WorkLinesCorrectionForm({ label, lines: savedLines, workDate, totalMinutes, catalog, rules, save, onDone, onConflict, conflictNotice, onClearConflict, confirm, children }: {
  label: string; lines: WorkDetailLine[]; workDate: string; totalMinutes: number; catalog: WorkChoiceCatalog; rules: WorkRules;
  save: (body: CorrectionSubmit, confirmed: boolean) => Promise<void>; onDone: () => void; onConflict: (message: string) => void;
  conflictNotice?: string; onClearConflict?: () => void;
  confirm?: { label: string; missing: string }; children?: ReactNode;
}) {
  // Choices Tax archived or merged since stay on the lines already holding them, so fixing one line doesn't mean rewriting another.
  const [lines, setLines] = useState<WorkLineDraft[]>(() => savedLines.flatMap((line) => {
    const saved = parseSavedLine(line);
    return saved ? [draftFromSaved(saved, { keepRetired: true })] : [];
  }));
  const retired = retiredLabels(savedLines);
  const [reason, setReason] = useState('');
  const [confirmed, setConfirmed] = useState(false);
  const [exportRequired, setExportRequired] = useState(false);
  const [actionKey, setActionKey] = useState<string | null>(null);
  const [tried, setTried] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const check = checkLines(lines, { catalog, rules, workDate, targetMinutes: totalMinutes });
  const needsConfirm = confirm ?? (exportRequired ? { label: EXPORT_CONFIRM_LABEL, missing: EXPORT_CONFIRM_MISSING } : undefined);

  const change = (next: WorkLineDraft[]) => {
    setActionKey(null);
    setError('');
    onClearConflict?.();
    setLines(next);
  };

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setTried(true);
    setError('');
    onClearConflict?.();
    if (!check.ok || !reason.trim()) {
      setError(!reason.trim() ? 'Enter a reason for the correction.' : 'Fix the lines marked above. They must add up to the recorded time.');
      return;
    }
    if (needsConfirm && !confirmed) {
      setError(needsConfirm.missing);
      return;
    }
    const key = actionKey ?? createActionKey();
    setActionKey(key);
    setSaving(true);
    try {
      await save({ action_key: key, reason: reason.trim(), lines: lines.map(toApiLine) }, confirmed);
      onDone();
    } catch (err) {
      if (isExportAcknowledgementRequired(err)) {
        // Nothing was saved. Show the confirmation and keep the lines, reason and action key for the next Save.
        setExportRequired(true);
        setError(`${errorText(err, 'This time is in a saved export.')} Tick the box below, then save again.`);
      } else if (isPeriodLocked(err)) {
        // Not a stale version: keep the form as typed and say where the lock can be lifted.
        setError(`${errorText(err, 'This time is in a locked period.')} ${LOCKED_HELP}`);
      } else if (isConflict(err)) {
        // The version is stale: reload so a second Save carries the current one while keeping the conflict notice in view.
        const message = `${errorText(err, 'This work changed after you opened it.')} ${CONFLICT_HELP}`;
        setActionKey(null);
        setError(message);
        onConflict(message);
      } else {
        setError(errorText(err, 'Could not save the correction.'));
      }
    } finally {
      setSaving(false);
    }
  }

  const remaining = check.remainingMinutes ?? 0;
  const visibleError = error || conflictNotice;
  return (
    <form className="mt-3 space-y-3" onSubmit={(event) => { void submit(event); }} noValidate aria-label={label}>
      <StaffLinesEditor lines={lines} onChange={change} catalog={catalog} workDate={workDate} problems={tried ? check.problems : {}} retired={retired} />
      <div className="flex flex-wrap items-center justify-between gap-2">
        <Button type="button" variant="outline" size="sm" onClick={() => change([...lines, newDraftLine(remaining > 0 ? minutesToFields(remaining) : {})])}>
          <Plus aria-hidden="true" className="mr-1 size-4" /> Add line
        </Button>
        <p className="text-sm font-semibold tabular-nums" role="status" data-testid="correction-remaining">
          {remaining === 0 ? `All ${durationLabel(totalMinutes)} allocated` : remaining > 0 ? `${durationLabel(remaining)} left of ${durationLabel(totalMinutes)}` : `${durationLabel(-remaining)} over`}
        </p>
      </div>
      <label className="block text-sm font-medium text-neutral-800">Reason for the correction
        <textarea className="mt-1 block w-full rounded-xl border p-3 text-base sm:text-sm" rows={2} maxLength={500} value={reason} onChange={(event) => { onClearConflict?.(); setReason(event.target.value); }} />
      </label>
      {children}
      {needsConfirm && (
        <label className="flex items-start gap-2 text-sm font-medium text-neutral-800">
          <input type="checkbox" className="mt-0.5 size-4" checked={confirmed} onChange={(event) => { onClearConflict?.(); setConfirmed(event.target.checked); setError(''); }} />
          {needsConfirm.label}
        </label>
      )}
      <Button type="submit" disabled={saving}>{saving ? 'Saving…' : 'Save correction'}</Button>
      <div className="min-h-12">{visibleError && <Alert tone="error">{visibleError}</Alert>}</div>
    </form>
  );
}
