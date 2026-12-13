import { useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { History, Link2, RotateCcw } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { TaxDialog } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { guamDueLabel, OPERATION_TASK_STATUS_LABELS } from '@/lib/tax-practice';
import {
  taxWorkApi, type OperationCycleStatus, type OperationTask, type OperationTaskChange, type OperationTaskStatus,
} from '@/services/tax-practice-work';
import { openPrerequisites, operationsProblem, waitsOnLabel } from './operationsCopy';

const STATUS_VARIANT: Record<OperationTaskStatus, 'default' | 'info' | 'warning' | 'success'> = {
  not_started: 'default', in_progress: 'info', blocked: 'warning', done: 'success',
};
const OPEN_STATUSES: Exclude<OperationTaskStatus, 'done'>[] = ['not_started', 'in_progress', 'blocked'];

interface CompleteDialogProps {
  task: OperationTask | null;
  onClose: () => void;
  onDone: (change: OperationTaskChange) => void;
}

/** Proof for a task that needs it: a short note, an https link, or both. */
function CompleteDialog({ task, onClose, onDone }: CompleteDialogProps): ReactElement {
  const [note, setNote] = useState('');
  const [link, setLink] = useState('');
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!task) return;
    const proofUrl = link.trim();
    if (task.evidence_required && !note.trim() && !proofUrl) {
      setFailure('Add a note about the proof, or a link to it.');
      return;
    }
    if (proofUrl && !/^https:\/\/\S+$/.test(proofUrl)) {
      setFailure('The proof link must start with https:// and have no spaces.');
      return;
    }
    void run(async () => {
      setFailure(undefined);
      try {
        onDone(await taxWorkApi.completeOperationTask(task.id, { evidence_note: note.trim() || null, proof_url: proofUrl || null }));
        setNote('');
        setLink('');
      } catch (error) {
        setFailure(operationsProblem(error, 'The task couldn’t be completed.'));
      }
    });
  }

  // Closing never leaves an old error waiting for the next time it opens.
  function cancel(): void {
    setFailure(undefined);
    onClose();
  }

  return (
    <TaxDialog
      open={task !== null}
      onOpenChange={(next) => { if (!next) cancel(); }}
      busy={busy}
      title={task ? `Complete ${task.title}` : 'Complete task'}
      description={task?.evidence_required
        ? 'This task needs proof. Say where the proof is, link to it, or both.'
        : 'Add a note or a link to the proof if it helps the next person.'}
      footer={<>
        <Button type="button" variant="ghost" onClick={cancel} disabled={busy}>Cancel</Button>
        <Button type="submit" form="operation-complete-form" loading={busy}>Mark complete</Button>
      </>}
    >
      <form id="operation-complete-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        <div className="space-y-1.5">
          <label htmlFor="operation-evidence-note" className={FIELD_LABEL}>{task?.evidence_required ? 'Proof note' : 'Note (optional)'}</label>
          <Textarea id="operation-evidence-note" rows={3} maxLength={5000} placeholder="For example: Bank statement reconciled, filed in the client folder." value={note} onChange={(event) => setNote(event.target.value)} />
        </div>
        <Input label="Link to the proof (optional)" type="url" inputMode="url" placeholder="https://" maxLength={2000} value={link} onChange={(event) => setLink(event.target.value)} />
      </form>
    </TaxDialog>
  );
}

interface OperationTaskItemProps {
  task: OperationTask;
  /** The other tasks of the same checklist, to name dependencies and see whether they're done. */
  siblings?: OperationTask[];
  /** Read-only: migrated history, or a cancelled checklist. */
  readOnly?: boolean;
  /** Shown above the title, such as the client and checklist. */
  context?: ReactNode;
  onChanged: (task: OperationTask, cycleStatus?: OperationCycleStatus) => void;
}

/**
 * One Operations Board task: its status, due date (Guam), what it waits on,
 * whether it needs proof, and the next action. Migrated history shows its
 * time-entry links and never an action.
 */
export function OperationTaskItem({ task, siblings, readOnly = false, context, onChanged }: OperationTaskItemProps): ReactElement {
  const [completing, setCompleting] = useState<OperationTask | null>(null);
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const legacy = task.legacy_readonly || readOnly;
  const waitingOn = siblings ? openPrerequisites(task, siblings) : [];
  const waitsOn = siblings ? waitsOnLabel(task.dependency_task_ids, siblings) : null;
  // Only an https proof link is ever a clickable link.
  const proofLinkSafe = Boolean(task.proof_url && /^https:\/\//i.test(task.proof_url));

  function apply(change: OperationTaskChange): void {
    setFailure(undefined);
    onChanged(change.operation_task, change.cycle_status);
  }

  function act(send: () => Promise<OperationTaskChange>): void {
    void run(async () => {
      setFailure(undefined);
      try {
        apply(await send());
      } catch (error) {
        setFailure(operationsProblem(error));
      }
    });
  }

  function complete(): void {
    if (task.evidence_required) setCompleting(task);
    else act(() => taxWorkApi.completeOperationTask(task.id));
  }

  return (
    <div className="space-y-2">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0 space-y-1">
          {context}
          <p className="break-words font-semibold text-neutral-950">{task.title}</p>
          {task.description && <p className="text-sm leading-6 text-neutral-600">{task.description}</p>}
          <p className="flex flex-wrap items-center gap-1.5 text-sm text-neutral-600">
            <Badge variant={STATUS_VARIANT[task.status]}>{OPERATION_TASK_STATUS_LABELS[task.status]}</Badge>
            {task.evidence_required && <Badge variant="outline">Needs proof</Badge>}
            {task.legacy_readonly && <Badge variant="outline">Migrated history · read-only</Badge>}
            <span>Due {guamDueLabel(task.due_on)}</span>
          </p>
          {waitsOn && <p className="text-sm text-neutral-600">Waits on: {waitsOn}</p>}
          {!siblings && task.dependency_task_ids.length > 0 && (
            <p className="text-sm text-neutral-600">
              Waits on {task.dependency_task_ids.length === 1 ? 'one earlier task' : `${task.dependency_task_ids.length} earlier tasks`} in its checklist.
            </p>
          )}
          {task.status === 'done' && (task.evidence_note || task.proof_url) && (
            <div className="text-sm text-neutral-700">
              {task.evidence_note && <p className="break-words">Proof: {task.evidence_note}</p>}
              {task.proof_url && !proofLinkSafe && <p className="break-all">Proof link (not opened, it isn’t https): {task.proof_url}</p>}
              {task.proof_url && proofLinkSafe && (
                <a href={task.proof_url} target="_blank" rel="noopener noreferrer" className="inline-flex min-h-11 items-center gap-1 font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0">
                  <Link2 aria-hidden="true" className="h-3.5 w-3.5" />Open proof link
                </a>
              )}
            </div>
          )}
          {(task.linked_time_entry_id || task.legacy_time_entry_id) && (
            <p className="flex items-center gap-1.5 text-sm text-neutral-600">
              <History aria-hidden="true" className="h-4 w-4 shrink-0" />
              <span>
                {task.linked_time_entry_id ? `Time entry #${task.linked_time_entry_id}` : 'No matching time entry'}
                {task.legacy_time_entry_id ? ` · old system entry ${task.legacy_time_entry_id}` : ''}
              </span>
            </p>
          )}
        </div>
        {!legacy && (
          <div className="flex shrink-0 flex-col gap-2 sm:w-48">
            {task.status === 'done' ? (
              <Button type="button" variant="outline" loading={busy} onClick={() => act(() => taxWorkApi.reopenOperationTask(task.id))}>
                <RotateCcw aria-hidden="true" className="mr-2 h-4 w-4" />Reopen
              </Button>
            ) : (
              // One control: picking Done completes the task (asking for proof when it needs some).
              <Select
                aria-label={`Status of ${task.title}`}
                value={task.status}
                disabled={busy}
                onChange={(event) => {
                  const next = event.target.value as OperationTaskStatus;
                  if (next === 'done') complete();
                  else act(() => taxWorkApi.updateOperationTask(task.id, { status: next }));
                }}
              >
                {OPEN_STATUSES.map((status) => <option key={status} value={status}>{OPERATION_TASK_STATUS_LABELS[status]}</option>)}
                <option value="done" disabled={waitingOn.length > 0}>
                  {waitingOn.length > 0 ? 'Done (finish earlier steps first)' : 'Done (mark complete)'}
                </option>
              </Select>
            )}
          </div>
        )}
      </div>
      {!legacy && task.status !== 'done' && waitingOn.length > 0 && (
        <p className="text-sm text-warning-800">Finish {waitsOnLabel(waitingOn.map((item) => item.id), waitingOn)} first; then this task can be completed.</p>
      )}
      {failure && <Alert tone="error">{failure}</Alert>}
      <CompleteDialog task={completing} onClose={() => setCompleting(null)} onDone={(change) => { setCompleting(null); apply(change); }} />
    </div>
  );
}
