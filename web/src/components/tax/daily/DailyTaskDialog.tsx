import { useCallback, useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { TaxDialog } from '@/components/tax/TaxFormParts';
import { ClientPicker } from '@/components/tax/TaxPickers';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { useReturnDraft } from '@/components/tax/useReturnDraft';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import {
  boardDateLabel, DAILY_PRIORITY_LABELS, DAILY_STATUS_LABELS, dailyTaskDraftKey, readTaxSession, validDay, writeTaxSession,
} from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnSummary } from '@/services/tax-practice';
import {
  taxWorkApi, type DailyTask, type DailyTaskInput, type DailyTaskPriority, type DailyTaskStaffMember, type DailyTaskStatus,
} from '@/services/tax-practice-work';
import { dailyProblem, returnLabel } from './dailyCopy';

/** Staff picker showing Unassigned, Me, and every active teammate by real name. */
export function StaffSelect({
  label,
  value,
  staffMembers,
  userId,
  fallbackName,
  onChange,
}: {
  label: string;
  value: string;
  staffMembers: DailyTaskStaffMember[];
  userId: number;
  fallbackName?: string | null;
  onChange: (value: string) => void;
}): ReactElement {
  const colleagues = staffMembers.filter((member) => member.id !== userId);
  const currentInList = !value || value === String(userId) || colleagues.some((member) => String(member.id) === value);
  return (
    <Select label={label} value={value} onChange={(event) => onChange(event.target.value)}>
      <option value="">Unassigned</option>
      <option value={String(userId)}>Me</option>
      {colleagues.map((member) => (
        <option key={member.id} value={String(member.id)}>{member.name}</option>
      ))}
      {!currentInList && (
        <option value={value}>{fallbackName || 'Former staff member'}</option>
      )}
    </Select>
  );
}

const PRIORITIES: DailyTaskPriority[] = ['low', 'normal', 'high', 'urgent'];
const STATUSES = Object.keys(DAILY_STATUS_LABELS) as DailyTaskStatus[];

interface TaskDraft {
  title: string;
  description: string;
  priority: DailyTaskPriority;
  status: DailyTaskStatus;
  due_on: string;
  assigned_to_id: string;
  tax_client_id: number | null;
  client_name: string;
  tax_return_id: string;
  task_date: string;
}

const blank = (day: string): TaskDraft => ({
  title: '', description: '', priority: 'normal', status: 'not_started', due_on: '', assigned_to_id: '', tax_client_id: null,
  client_name: '', tax_return_id: '', task_date: day,
});

const fromTask = (task: DailyTask | null): TaskDraft => (task ? {
  title: task.title, description: task.description ?? '', priority: task.priority, status: task.status, due_on: task.due_on ?? '',
  assigned_to_id: task.assigned_to_id ? String(task.assigned_to_id) : '', tax_client_id: task.tax_client_id,
  client_name: task.tax_client_name ?? '', tax_return_id: task.tax_return_id ? String(task.tax_return_id) : '', task_date: task.task_date,
} : blank(''));

function ReturnSelect({ clientId, value, onChange }: { clientId: number | null; value: string; onChange: (value: string) => void }): ReactElement | null {
  const [returns, setReturns] = useState<TaxReturnSummary[]>([]);

  useEffect(() => {
    setReturns([]);
    if (!clientId) return;
    const controller = new AbortController();
    taxPracticeApi.listClientReturns(clientId, controller.signal)
      .then((response) => { if (!controller.signal.aborted) setReturns(response.returns); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [clientId]);

  if (!clientId) return null;
  return (
    <Select label="Return (optional)" value={value} onChange={(event) => onChange(event.target.value)}>
      <option value="">No return</option>
      {value && !returns.some((item) => String(item.id) === value) && <option value={value}>The linked return</option>}
      {returns.map((item) => <option key={item.id} value={item.id}>{returnLabel(item)}</option>)}
    </Select>
  );
}

interface DailyTaskDialogProps {
  /** The task to edit, "new" for a new task on day, or null when closed. */
  task: DailyTask | 'new' | null;
  /** The board date (Guam) a new task goes on. */
  day: string;
  /** Active Tax staff members for the organization. */
  staffMembers?: DailyTaskStaffMember[];
  onClose: () => void;
  onSaved: (task: DailyTask, created: boolean) => void;
}

/**
 * Adds or edits one Daily Task Board task. A new task's draft is kept for its
 * board date only (sessionStorage, cleared on sign-out), so it never shows up
 * on another date. Editing keeps any field you've changed if the task reloads.
 */
export function DailyTaskDialog({ task, day, staffMembers = [], onClose, onSaved }: DailyTaskDialogProps): ReactElement {
  const context = useTaxPractice();
  const editing = task && task !== 'new' ? task : null;
  const source = useCallback(fromTask, []);
  const { draft: editDraft, edit, settle } = useReturnDraft(editing, source);
  const [newDraft, setNewDraft] = useState<TaskDraft>(blank(day));
  const [failure, setFailure] = useState<string>();
  const [titleError, setTitleError] = useState<string>();
  const [busy, run] = useSingleFlight();
  const draftKey = dailyTaskDraftKey(context, day);
  const draft = editing ? editDraft : newDraft;

  useEffect(() => {
    if (task !== 'new') return;
    setFailure(undefined);
    setTitleError(undefined);
    let saved: Partial<TaskDraft> = {};
    try {
      saved = JSON.parse(readTaxSession(draftKey) ?? '{}') as Partial<TaskDraft>;
    } catch {
      saved = {};
    }
    setNewDraft({ ...blank(day), ...saved, task_date: day });
  }, [task, day, draftKey]);

  useEffect(() => {
    if (editing) {
      setFailure(undefined);
      setTitleError(undefined);
    }
  }, [editing]);

  // Unsaved edits belong to the task they were made on, never the next one opened.
  function close(): void {
    settle();
    onClose();
  }

  function update(changes: Partial<TaskDraft>): void {
    if (editing) {
      edit(changes);
      return;
    }
    setNewDraft((current) => {
      const next = { ...current, ...changes };
      const { title, description, priority, status, due_on, tax_client_id, client_name, tax_return_id, assigned_to_id } = next;
      writeTaxSession(draftKey, JSON.stringify({ title, description, priority, status, due_on, tax_client_id, client_name, tax_return_id, assigned_to_id }));
      return next;
    });
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!draft.title.trim()) {
      setTitleError('Say what needs doing.');
      return;
    }
    if (draft.due_on && !validDay(draft.due_on)) {
      setFailure('Choose a valid due date.');
      return;
    }
    if (editing && !validDay(draft.task_date)) {
      setFailure('Choose a valid board date.');
      return;
    }
    const input: DailyTaskInput = {
      title: draft.title.trim(), description: draft.description.trim() || null, priority: draft.priority, status: draft.status,
      due_on: draft.due_on || null, assigned_to_id: draft.assigned_to_id ? Number(draft.assigned_to_id) : null,
      tax_client_id: draft.tax_client_id, tax_return_id: draft.tax_return_id ? Number(draft.tax_return_id) : null,
      task_date: editing ? draft.task_date : day,
    };
    void run(async () => {
      setFailure(undefined);
      try {
        if (editing) {
          const saved = await taxWorkApi.updateDailyTask(editing.id, input);
          settle();
          onSaved(saved, false);
        } else {
          const saved = await taxWorkApi.createDailyTask(input);
          writeTaxSession(draftKey, null);
          setNewDraft(blank(day));
          onSaved(saved, true);
        }
      } catch (error) {
        setFailure(dailyProblem(error));
      }
    });
  }

  return (
    <TaxDialog
      open={task !== null}
      onOpenChange={(next) => { if (!next) close(); }}
      busy={busy}
      wide
      title={editing ? `Edit ${editing.title}` : 'Add a task'}
      description={editing ? undefined : `For ${boardDateLabel(day)}.`}
      footer={<>
        <Button type="button" variant="ghost" onClick={close} disabled={busy}>Cancel</Button>
        <Button type="submit" form="daily-task-form" loading={busy}>{editing ? 'Save task' : 'Add task'}</Button>
      </>}
    >
      <form id="daily-task-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        <Input label="Task" maxLength={300} autoComplete="off" value={draft.title} error={titleError} onChange={(event) => { update({ title: event.target.value }); setTitleError(undefined); }} />
        <div className="space-y-1.5">
          <label htmlFor="daily-task-description" className={FIELD_LABEL}>Notes (optional)</label>
          <Textarea id="daily-task-description" rows={2} maxLength={5000} value={draft.description} onChange={(event) => update({ description: event.target.value })} />
        </div>
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="Priority" value={draft.priority} onChange={(event) => update({ priority: event.target.value as DailyTaskPriority })}>
            {PRIORITIES.map((value) => <option key={value} value={value}>{DAILY_PRIORITY_LABELS[value]}</option>)}
          </Select>
          <Select label="Status" value={draft.status} onChange={(event) => update({ status: event.target.value as DailyTaskStatus })}>
            {STATUSES.map((value) => <option key={value} value={value}>{DAILY_STATUS_LABELS[value]}</option>)}
          </Select>
          <Input label="Due date (optional)" type="date" value={draft.due_on} onChange={(event) => update({ due_on: event.target.value })} />
          <StaffSelect
            label="Staff"
            value={draft.assigned_to_id}
            staffMembers={staffMembers}
            userId={context.user_id}
            fallbackName={editing?.assigned_to_name}
            onChange={(value) => update({ assigned_to_id: value })}
          />
          {editing && (
            <Input label="Board date" type="date" value={draft.task_date} onChange={(event) => update({ task_date: event.target.value })} helperText="Change it to move the task to another day." />
          )}
        </div>
        <ClientPicker
          label="Client (optional)"
          value={draft.tax_client_id}
          name={draft.client_name}
          onPick={(client) => update({ tax_client_id: client?.id ?? null, client_name: client?.display_name ?? '', tax_return_id: '' })}
          emptyHint="No active client matches. Leave it blank for firm work."
        />
        <ReturnSelect clientId={draft.tax_client_id} value={draft.tax_return_id} onChange={(value) => update({ tax_return_id: value })} />
      </form>
    </TaxDialog>
  );
}
