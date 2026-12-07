import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { useSearchParams } from 'react-router';
import { ArrowDown, ArrowLeft, ArrowUp, Pencil, Plus, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { CheckboxRow, ConfirmDialog, FieldGroup, TaxDialog } from '@/components/tax/TaxFormParts';
import { useIsTaxAdmin } from '@/components/tax/TaxPracticeContext';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { featureUnavailable, OPERATION_CATEGORY_LABELS, RECURRENCE_LABELS } from '@/lib/tax-practice';
import {
  taxWorkApi, type ActiveOperationCategory, type DueOffsetFrom, type DueOffsetUnit, type OperationRecurrence, type OperationTemplate,
  type OperationTemplateInput, type OperationTemplateTask, type OperationTemplateTaskInput,
} from '@/services/tax-practice-work';
import { ApiError } from '@/services/api';
import { dueOffsetLabel, operationsProblem, recurrenceLabel, waitsOnLabel } from './operationsCopy';

const CATEGORIES: ActiveOperationCategory[] = ['bookkeeping', 'compliance', 'general', 'custom'];
const RECURRENCES: OperationRecurrence[] = ['weekly', 'biweekly', 'monthly', 'quarterly', 'annually', 'custom'];
const iconButton = 'inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:pointer-events-none disabled:opacity-40 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';

/** A record id from the URL: a positive whole number, or undefined. */
function positiveId(value: string | null): number | undefined {
  const id = Number(value);
  return value !== null && value !== '' && Number.isSafeInteger(id) && id > 0 ? id : undefined;
}

function TemplateBadges({ template }: { template: OperationTemplate }): ReactElement {
  return (
    <span className="flex flex-wrap gap-1.5">
      <Badge variant="outline">{OPERATION_CATEGORY_LABELS[template.category]}</Badge>
      <Badge variant="info">{recurrenceLabel(template.recurrence_type, template.recurrence_interval)}</Badge>
      {template.auto_generate && <Badge variant="outline">Generates on its own</Badge>}
      {!template.is_active && <Badge>Turned off</Badge>}
      {template.legacy_readonly && <Badge variant="warning">Migrated history · read-only</Badge>}
    </span>
  );
}

interface TemplateForm { name: string; description: string; category: ActiveOperationCategory; recurrence_type: OperationRecurrence; recurrence_interval: string; auto_generate: boolean }

function TemplateDialog({ template, onClose, onSaved }: {
  template: OperationTemplate | 'new' | null; onClose: () => void; onSaved: (template: OperationTemplate) => void;
}): ReactElement {
  const editing = template && template !== 'new' ? template : null;
  const [form, setForm] = useState<TemplateForm>({ name: '', description: '', category: 'bookkeeping', recurrence_type: 'monthly', recurrence_interval: '', auto_generate: false });
  const [failure, setFailure] = useState<string>();
  const [nameError, setNameError] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    if (!template) return;
    setFailure(undefined);
    setNameError(undefined);
    setForm(editing ? {
      name: editing.name, description: editing.description ?? '', category: editing.category === 'payroll' ? 'general' : editing.category,
      recurrence_type: editing.recurrence_type, recurrence_interval: editing.recurrence_interval ? String(editing.recurrence_interval) : '',
      auto_generate: editing.auto_generate,
    } : { name: '', description: '', category: 'bookkeeping', recurrence_type: 'monthly', recurrence_interval: '', auto_generate: false });
  }, [template, editing]);

  const update = (changes: Partial<TemplateForm>) => setForm((current) => ({ ...current, ...changes }));

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!form.name.trim()) {
      setNameError('Name the template.');
      return;
    }
    const interval = form.recurrence_type === 'custom' ? Number(form.recurrence_interval) : null;
    if (form.recurrence_type === 'custom' && !(Number.isInteger(interval) && (interval ?? 0) >= 1 && (interval ?? 0) <= 366)) {
      setFailure('For a custom schedule, say how many days apart, from 1 to 366.');
      return;
    }
    const input: OperationTemplateInput = {
      name: form.name.trim(), description: form.description.trim() || null, category: form.category,
      recurrence_type: form.recurrence_type, recurrence_interval: interval, auto_generate: form.auto_generate,
    };
    void run(async () => {
      setFailure(undefined);
      try {
        onSaved(editing ? await taxWorkApi.updateOperationTemplate(editing.id, input) : await taxWorkApi.createOperationTemplate(input));
      } catch (error) {
        setFailure(operationsProblem(error, 'The template couldn’t be saved.'));
      }
    });
  }

  return (
    <TaxDialog
      open={template !== null}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title={editing ? `Edit ${editing.name}` : 'New template'}
      description="A template is the recurring checklist, such as a monthly GRT filing. Assign it to clients to get their checklists. Payroll runs stay on the Payroll Run Board."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="operation-template-form" loading={busy}>{editing ? 'Save template' : 'Create template'}</Button>
      </>}
    >
      <form id="operation-template-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        <Input label="Template name" maxLength={200} autoComplete="off" value={form.name} error={nameError} onChange={(event) => { update({ name: event.target.value }); setNameError(undefined); }} />
        <div className="space-y-1.5">
          <label htmlFor="operation-template-description" className={FIELD_LABEL}>What it covers (optional)</label>
          <Textarea id="operation-template-description" rows={2} value={form.description} onChange={(event) => update({ description: event.target.value })} />
        </div>
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="Kind of work" value={form.category} onChange={(event) => update({ category: event.target.value as ActiveOperationCategory })}>
            {CATEGORIES.map((value) => <option key={value} value={value}>{OPERATION_CATEGORY_LABELS[value]}</option>)}
          </Select>
          <Select label="How often" value={form.recurrence_type} onChange={(event) => update({ recurrence_type: event.target.value as OperationRecurrence })}>
            {RECURRENCES.map((value) => <option key={value} value={value}>{RECURRENCE_LABELS[value]}</option>)}
          </Select>
        </div>
        {form.recurrence_type === 'custom' && (
          <Input label="Days apart" type="number" inputMode="numeric" min={1} max={366} value={form.recurrence_interval} onChange={(event) => update({ recurrence_interval: event.target.value })} />
        )}
        <CheckboxRow
          label="Generate each client’s checklist on its own"
          hint="Otherwise staff generate each period’s checklist when they’re ready."
          checked={form.auto_generate}
          onChange={(value) => update({ auto_generate: value })}
        />
      </form>
    </TaxDialog>
  );
}

interface TaskForm {
  title: string; description: string; due_offset_value: string; due_offset_unit: DueOffsetUnit; due_offset_from: DueOffsetFrom;
  evidence_required: boolean; is_active: boolean; dependency_template_task_ids: number[];
}

function TemplateTaskDialog({ template, task, onClose, onSaved }: {
  template: OperationTemplate; task: OperationTemplateTask | 'new' | null; onClose: () => void; onSaved: (task: OperationTemplateTask) => void;
}): ReactElement {
  const editing = task && task !== 'new' ? task : null;
  const others = (template.tasks ?? []).filter((item) => item.id !== editing?.id);
  const blank: TaskForm = { title: '', description: '', due_offset_value: '', due_offset_unit: 'days', due_offset_from: 'period_end', evidence_required: false, is_active: true, dependency_template_task_ids: [] };
  const [form, setForm] = useState<TaskForm>(blank);
  const [failure, setFailure] = useState<string>();
  const [titleError, setTitleError] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    if (!task) return;
    setFailure(undefined);
    setTitleError(undefined);
    setForm(editing ? {
      title: editing.title, description: editing.description ?? '',
      due_offset_value: editing.due_offset_value === null ? '' : String(editing.due_offset_value),
      due_offset_unit: editing.due_offset_unit ?? 'days', due_offset_from: editing.due_offset_from ?? 'period_end',
      evidence_required: editing.evidence_required, is_active: editing.is_active, dependency_template_task_ids: editing.dependency_template_task_ids,
    } : blank);
    // blank is rebuilt each render; only a new task to edit resets the form.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [task]);

  const update = (changes: Partial<TaskForm>) => setForm((current) => ({ ...current, ...changes }));

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!form.title.trim()) {
      setTitleError('Name the task.');
      return;
    }
    const offset = form.due_offset_value.trim() === '' ? null : Number(form.due_offset_value);
    if (offset !== null && !(Number.isInteger(offset) && offset >= -366 && offset <= 366)) {
      setFailure('The due date offset must be a whole number of days from -366 to 366.');
      return;
    }
    const input: OperationTemplateTaskInput = {
      title: form.title.trim(), description: form.description.trim() || null, due_offset_value: offset,
      due_offset_unit: offset === null ? null : form.due_offset_unit, due_offset_from: offset === null ? null : form.due_offset_from,
      evidence_required: form.evidence_required, is_active: form.is_active, dependency_template_task_ids: form.dependency_template_task_ids,
    };
    void run(async () => {
      setFailure(undefined);
      try {
        onSaved(editing ? await taxWorkApi.updateTemplateTask(template.id, editing.id, input) : await taxWorkApi.createTemplateTask(template.id, input));
      } catch (error) {
        setFailure(operationsProblem(error, 'The task couldn’t be saved.'));
      }
    });
  }

  return (
    <TaxDialog
      open={task !== null}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      wide
      title={editing ? `Edit ${editing.title}` : `Add a task to ${template.name}`}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="operation-template-task-form" loading={busy}>{editing ? 'Save task' : 'Add task'}</Button>
      </>}
    >
      <form id="operation-template-task-form" noValidate onSubmit={submit} className="space-y-5">
        {failure && <Alert tone="error">{failure}</Alert>}
        <Input label="Task" maxLength={200} autoComplete="off" value={form.title} error={titleError} onChange={(event) => { update({ title: event.target.value }); setTitleError(undefined); }} />
        <div className="space-y-1.5">
          <label htmlFor="operation-template-task-description" className={FIELD_LABEL}>Instructions (optional)</label>
          <Textarea id="operation-template-task-description" rows={2} maxLength={2000} value={form.description} onChange={(event) => update({ description: event.target.value })} />
        </div>
        <FieldGroup title="Due date (Guam, ChST)">
          <div className="grid gap-3 sm:grid-cols-3">
            <Input label="Days (blank for none)" type="number" inputMode="numeric" min={-366} max={366} value={form.due_offset_value} onChange={(event) => update({ due_offset_value: event.target.value })} helperText="Negative means before." />
            <Select label="Counting" value={form.due_offset_unit} onChange={(event) => update({ due_offset_unit: event.target.value as DueOffsetUnit })}>
              <option value="days">Calendar days</option>
              <option value="business_days">Business days</option>
            </Select>
            <Select label="From" value={form.due_offset_from} onChange={(event) => update({ due_offset_from: event.target.value as DueOffsetFrom })}>
              <option value="period_end">When the period ends</option>
              <option value="period_start">When the period starts</option>
            </Select>
          </div>
          <p className="text-sm text-neutral-600">{dueOffsetLabel({ due_offset_value: form.due_offset_value.trim() === '' ? null : Number(form.due_offset_value), due_offset_unit: form.due_offset_unit, due_offset_from: form.due_offset_from })}.</p>
        </FieldGroup>
        {others.length > 0 && (
          <FieldGroup title="Waits on">
            <p className="text-sm text-neutral-600">This task can’t be completed until the tasks you tick are done.</p>
            {others.map((other) => (
              <CheckboxRow
                key={other.id}
                label={other.title}
                checked={form.dependency_template_task_ids.includes(other.id)}
                onChange={(checked) => update({
                  dependency_template_task_ids: checked
                    ? [...form.dependency_template_task_ids, other.id]
                    : form.dependency_template_task_ids.filter((id) => id !== other.id),
                })}
              />
            ))}
          </FieldGroup>
        )}
        <FieldGroup title="Rules">
          <CheckboxRow label="Needs proof to complete" hint="Staff add a note or an https link to the proof when they finish it." checked={form.evidence_required} onChange={(value) => update({ evidence_required: value })} />
          {editing && <CheckboxRow label="On" hint="A turned-off task isn’t added to new checklists." checked={form.is_active} onChange={(value) => update({ is_active: value })} />}
        </FieldGroup>
      </form>
    </TaxDialog>
  );
}

/**
 * One template. A missing, deleted or other-organization template (404) is
 * "not found" here, with the way back to the list; the rest of Operations
 * stays usable.
 */
function TemplateDetail({ templateId, onBack }: { templateId: number | undefined; onBack: () => void }): ReactElement {
  const isAdmin = useIsTaxAdmin();
  const [template, setTemplate] = useState<OperationTemplate>();
  const [failure, setFailure] = useState<string>();
  const [notFound, setNotFound] = useState(false);
  const [problem, setProblem] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const [editingTemplate, setEditingTemplate] = useState<OperationTemplate | null>(null);
  const [editingTask, setEditingTask] = useState<OperationTemplateTask | 'new' | null>(null);
  const [deleting, setDeleting] = useState<OperationTemplateTask | null>(null);
  const [deleteError, setDeleteError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [busy, run] = useSingleFlight();

  // Another template opened: drop the one on screen (and its dialogs and
  // messages) so none of its actions run while the next one loads.
  useEffect(() => {
    setTemplate(undefined);
    setProblem(undefined);
    setNotice(undefined);
    setEditingTemplate(null);
    setEditingTask(null);
    setDeleting(null);
  }, [templateId]);

  useEffect(() => {
    setFailure(undefined);
    setNotFound(false);
    if (templateId === undefined) {
      setNotFound(true);
      return;
    }
    const controller = new AbortController();
    taxWorkApi.getOperationTemplate(templateId, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setTemplate(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (error instanceof ApiError && error.status === 404) return setNotFound(true);
        setFailure(operationsProblem(error, 'The template couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [templateId, attempt]);

  const tasks = template?.tasks ?? [];
  const canEdit = isAdmin && template && !template.legacy_readonly;

  function act(task: () => Promise<string>): void {
    void run(async () => {
      setProblem(undefined);
      setNotice(undefined);
      try {
        setNotice(await task());
      } catch (error) {
        setProblem(operationsProblem(error));
        setAttempt((value) => value + 1);
      }
    });
  }

  function move(index: number, offset: -1 | 1): void {
    if (!template) return;
    const next = [...tasks];
    const [item] = next.splice(index, 1);
    next.splice(index + offset, 0, item);
    act(async () => {
      const saved = await taxWorkApi.reorderTemplateTasks(template.id, next.map((task) => task.id));
      setTemplate((current) => current && { ...current, tasks: saved });
      return `${item.title} moved ${offset < 0 ? 'up' : 'down'}.`;
    });
  }

  function toggleActive(): void {
    if (!template) return;
    act(async () => {
      const saved = await taxWorkApi.updateOperationTemplate(template.id, { is_active: !template.is_active });
      setTemplate(saved);
      return saved.is_active ? `${saved.name} is on again.` : `${saved.name} is turned off. Existing checklists stay; no new ones are generated.`;
    });
  }

  return (
    <section aria-labelledby="operation-template-title" className="space-y-4">
      <button type="button" onClick={onBack} className="inline-flex min-h-11 items-center gap-1.5 rounded-full pr-3 text-sm font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
        <ArrowLeft aria-hidden="true" className="h-4 w-4" />All templates
      </button>
      {notFound ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h2 id="operation-template-title" className="text-base font-bold text-neutral-950">Template not found</h2>
          <p className="mt-1 text-sm text-neutral-600">It may have been deleted, or the link is wrong. Use All templates above to find the one you need.</p>
        </div>
      ) : failure ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{failure}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !template ? (
        <WorkspaceLoader label="Loading template" />
      ) : (
        <>
          <div className="flex flex-col gap-3 rounded-2xl border border-neutral-200 bg-white p-4 sm:flex-row sm:items-start sm:justify-between sm:p-5">
            <div className="min-w-0 space-y-2">
              <h2 id="operation-template-title" className="break-words text-xl font-extrabold tracking-tight text-neutral-950">{template.name}</h2>
              {template.description && <p className="text-sm leading-6 text-neutral-600">{template.description}</p>}
              <TemplateBadges template={template} />
            </div>
            {canEdit && (
              <div className="flex shrink-0 flex-col gap-2 sm:flex-row">
                <Button type="button" variant="outline" disabled={busy} onClick={toggleActive}>{template.is_active ? 'Turn off' : 'Turn on'}</Button>
                <Button type="button" variant="outline" onClick={() => setEditingTemplate(template)}><Pencil aria-hidden="true" className="mr-2 h-4 w-4" />Edit</Button>
              </div>
            )}
          </div>
          {template.legacy_readonly ? (
            <Alert tone="info">This template was moved from the old system and stays read-only.</Alert>
          ) : !isAdmin ? (
            <Alert tone="info">Only Tax admins change templates. Ask a Tax admin if a step needs to change.</Alert>
          ) : null}
          <div aria-live="polite" className="space-y-2">
            {problem && <Alert tone="error">{problem}</Alert>}
            {notice && <Alert tone="success">{notice}</Alert>}
          </div>
          <div className="flex items-center justify-between gap-3">
            <h3 className="text-base font-bold text-neutral-950">Tasks, in order</h3>
            {canEdit && <Button type="button" onClick={() => setEditingTask('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add a task</Button>}
          </div>
          {tasks.length === 0 ? (
            <p className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-8 text-center text-sm text-neutral-600">No tasks yet.{canEdit ? ' Add the steps of this checklist.' : ''}</p>
          ) : (
            <ol aria-label="Template tasks" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
              {tasks.map((task, index) => {
                const waits = waitsOnLabel(task.dependency_template_task_ids, tasks);
                return (
                  <li key={task.id} className="flex flex-col gap-3 px-4 py-3 sm:flex-row sm:items-start sm:justify-between">
                    <div className="flex min-w-0 gap-3">
                      <span className="mt-0.5 flex h-7 w-7 shrink-0 items-center justify-center rounded-full bg-neutral-100 text-xs font-bold tabular-nums text-neutral-700">{index + 1}</span>
                      <div className="min-w-0 space-y-1">
                        <p className="break-words font-semibold text-neutral-950">{task.title}</p>
                        {task.description && <p className="text-sm text-neutral-600">{task.description}</p>}
                        <p className="text-sm text-neutral-600">{dueOffsetLabel(task)}{task.due_offset_value !== null ? ' (Guam, ChST)' : ''}</p>
                        {waits && <p className="text-sm text-neutral-600">Waits on: {waits}</p>}
                        <span className="flex flex-wrap gap-1.5">
                          {task.evidence_required && <Badge variant="outline">Needs proof</Badge>}
                          {!task.is_active && <Badge>Turned off</Badge>}
                        </span>
                      </div>
                    </div>
                    {canEdit && (
                      <div className="flex shrink-0 items-center gap-1 self-end sm:self-start">
                        <button type="button" className={iconButton} disabled={busy || index === 0} aria-label={`Move ${task.title} up`} onClick={() => move(index, -1)}><ArrowUp aria-hidden="true" className="h-4 w-4" /></button>
                        <button type="button" className={iconButton} disabled={busy || index === tasks.length - 1} aria-label={`Move ${task.title} down`} onClick={() => move(index, 1)}><ArrowDown aria-hidden="true" className="h-4 w-4" /></button>
                        <button type="button" className={iconButton} disabled={busy} aria-label={`Edit ${task.title}`} onClick={() => setEditingTask(task)}><Pencil aria-hidden="true" className="h-4 w-4" /></button>
                        <button type="button" className={iconButton} disabled={busy} aria-label={`Delete ${task.title}`} onClick={() => { setDeleteError(undefined); setDeleting(task); }}><Trash2 aria-hidden="true" className="h-4 w-4" /></button>
                      </div>
                    )}
                  </li>
                );
              })}
            </ol>
          )}
          {canEdit && (
            <>
              <TemplateDialog template={editingTemplate} onClose={() => setEditingTemplate(null)} onSaved={(saved) => { setTemplate(saved); setEditingTemplate(null); setNotice(`${saved.name} was saved.`); }} />
              <TemplateTaskDialog
                template={template}
                task={editingTask}
                onClose={() => setEditingTask(null)}
                onSaved={(saved) => {
                  setTemplate((current) => current && {
                    ...current,
                    tasks: [...(current.tasks ?? []).filter((item) => item.id !== saved.id), saved].sort((a, b) => a.position - b.position || a.id - b.id),
                  });
                  setNotice(editingTask === 'new' ? `${saved.title} was added.` : `${saved.title} was saved.`);
                  setEditingTask(null);
                }}
              />
              <ConfirmDialog
                open={deleting !== null}
                title={deleting ? `Delete ${deleting.title}?` : 'Delete task?'}
                description="It comes off the template. Checklists already generated aren’t changed."
                confirmLabel="Delete task"
                danger
                busy={busy}
                error={deleteError}
                onCancel={() => setDeleting(null)}
                onConfirm={() => {
                  if (!deleting) return;
                  void run(async () => {
                    try {
                      await taxWorkApi.deleteTemplateTask(template.id, deleting.id);
                      setTemplate((current) => current && { ...current, tasks: current.tasks?.filter((item) => item.id !== deleting.id) });
                      setNotice(`${deleting.title} was deleted.`);
                      setDeleting(null);
                    } catch (error) {
                      setDeleteError(operationsProblem(error, 'The task couldn’t be deleted.'));
                    }
                  });
                }}
              />
            </>
          )}
        </>
      )}
    </section>
  );
}

/** Recurring checklist templates. Every Tax staff member can read them; only Tax admins change them. */
export function OperationTemplatesView({ onUnavailable }: { onUnavailable: () => void }): ReactElement {
  const isAdmin = useIsTaxAdmin();
  const [params, setParams] = useSearchParams();
  const templateParam = params.get('template') || null;
  const templateId = positiveId(templateParam);
  const [templates, setTemplates] = useState<OperationTemplate[]>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [creating, setCreating] = useState(false);

  const open = (id: number | null) => setParams((current) => {
    const next = new URLSearchParams(current);
    if (id) next.set('template', String(id));
    else next.delete('template');
    return next;
  });

  useEffect(() => {
    if (templateParam) return;
    const controller = new AbortController();
    setLoadError(undefined);
    taxWorkApi.listOperationTemplates({}, controller.signal)
      .then((response) => { if (!controller.signal.aborted) setTemplates(response.operation_templates); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) return onUnavailable();
        setLoadError(operationsProblem(error, 'Templates couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [templateParam, attempt, onUnavailable]);

  if (templateParam) return <TemplateDetail templateId={templateId} onBack={() => open(null)} />;

  return (
    <section aria-labelledby="operation-templates-title" className="space-y-4">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <h2 id="operation-templates-title" className="text-base font-bold text-neutral-950">Templates</h2>
        {isAdmin && <Button type="button" onClick={() => setCreating(true)}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />New template</Button>}
      </div>
      {!isAdmin && <Alert tone="info">Only Tax admins create and change templates. You can see each one’s steps.</Alert>}
      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !templates ? (
        <WorkspaceLoader label="Loading templates" />
      ) : templates.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h3 className="text-base font-bold text-neutral-950">No templates yet</h3>
          <p className="mt-1 text-sm text-neutral-600">{isAdmin ? 'Start with your most common recurring work, such as a monthly bookkeeping close.' : 'A Tax admin sets up your practice’s templates.'}</p>
        </div>
      ) : (
        <ul aria-label="Templates" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {templates.map((template) => (
            <li key={template.id}>
              <button type="button" onClick={() => open(template.id)} className="flex w-full flex-col gap-2 px-4 py-3 text-left hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300">
                <span className="break-words font-semibold text-primary-800">{template.name}</span>
                {template.description && <span className="text-sm text-neutral-600">{template.description}</span>}
                <TemplateBadges template={template} />
              </button>
            </li>
          ))}
        </ul>
      )}
      {isAdmin && (
        <TemplateDialog
          template={creating ? 'new' : null}
          onClose={() => setCreating(false)}
          onSaved={(saved) => { setCreating(false); setTemplates((current) => [...(current ?? []), saved]); open(saved.id); }}
        />
      )}
    </section>
  );
}
