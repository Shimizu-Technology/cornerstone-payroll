import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Pencil, PlayCircle, Plus, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { CheckboxRow, ConfirmDialog, FieldGroup, TaxDialog } from '@/components/tax/TaxFormParts';
import { ClientPicker } from '@/components/tax/TaxPickers';
import { useIsTaxAdmin } from '@/components/tax/TaxPracticeContext';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { formatDate } from '@/lib/display-date';
import { featureUnavailable, guamToday, RECURRENCE_LABELS, taxClientPath, validDay } from '@/lib/tax-practice';
import {
  taxWorkApi, type OperationAssignment, type OperationAssignmentInput, type OperationRecurrence, type OperationTemplate,
} from '@/services/tax-practice-work';
import { operationsProblem, recurrenceLabel } from './operationsCopy';
import { ASSIGNMENTS_PER_PAGE, useAssignmentPages } from './useAssignmentPages';

const RECURRENCES: OperationRecurrence[] = ['weekly', 'biweekly', 'monthly', 'quarterly', 'annually', 'custom'];
const iconButton = 'inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:pointer-events-none disabled:opacity-40 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';

interface AssignmentForm {
  client: { id: number; name: string } | null; template_id: string; cadence_type: OperationRecurrence | ''; cadence_interval: string;
  active_from: string; active_until: string; auto_generate: boolean; is_active: boolean; excluded: number[];
}

function AssignmentDialog({ assignment, templates, onClose, onSaved }: {
  assignment: OperationAssignment | 'new' | null; templates: OperationTemplate[]; onClose: () => void; onSaved: (saved: OperationAssignment) => void;
}): ReactElement {
  const editing = assignment && assignment !== 'new' ? assignment : null;
  const choices = templates.filter((template) => template.category !== 'payroll' && !template.legacy_readonly && (template.is_active || template.id === editing?.practice_operation_template_id));
  const [form, setForm] = useState<AssignmentForm>({ client: null, template_id: '', cadence_type: '', cadence_interval: '', active_from: '', active_until: '', auto_generate: false, is_active: true, excluded: [] });
  const [template, setTemplate] = useState<OperationTemplate>();
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    if (!assignment) return;
    setFailure(undefined);
    setForm(editing ? {
      client: { id: editing.tax_client_id, name: editing.tax_client_name ?? 'Tax client' }, template_id: String(editing.practice_operation_template_id),
      cadence_type: editing.cadence_type ?? '', cadence_interval: editing.cadence_interval ? String(editing.cadence_interval) : '',
      active_from: editing.active_from ?? '', active_until: editing.active_until ?? '', auto_generate: editing.auto_generate,
      is_active: editing.is_active, excluded: editing.excluded_template_task_ids,
    } : { client: null, template_id: '', cadence_type: '', cadence_interval: '', active_from: guamToday(), active_until: '', auto_generate: false, is_active: true, excluded: [] });
  }, [assignment, editing]);

  useEffect(() => {
    setTemplate(undefined);
    if (!form.template_id) return;
    const controller = new AbortController();
    taxWorkApi.getOperationTemplate(Number(form.template_id), controller.signal)
      .then((next) => { if (!controller.signal.aborted) setTemplate(next); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [form.template_id]);

  const update = (changes: Partial<AssignmentForm>) => setForm((current) => ({ ...current, ...changes }));

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!form.client) return setFailure('Choose the client.');
    if (!form.template_id) return setFailure('Choose the template.');
    const interval = form.cadence_type === 'custom' ? Number(form.cadence_interval) : null;
    if (form.cadence_type === 'custom' && !(Number.isInteger(interval) && (interval ?? 0) >= 1 && (interval ?? 0) <= 366)) {
      return setFailure('For a custom schedule, say how many days apart, from 1 to 366.');
    }
    if ((form.active_from && !validDay(form.active_from)) || (form.active_until && !validDay(form.active_until))) {
      return setFailure('Choose valid start and end dates.');
    }
    if (form.active_from && form.active_until && form.active_until < form.active_from) {
      return setFailure('The end date comes before the start date.');
    }
    const input: OperationAssignmentInput = {
      cadence_type: form.cadence_type || null, cadence_interval: interval, active_from: form.active_from || null,
      active_until: form.active_until || null, auto_generate: form.auto_generate, is_active: form.is_active,
      excluded_template_task_ids: form.excluded,
    };
    void run(async () => {
      setFailure(undefined);
      try {
        onSaved(editing
          ? await taxWorkApi.updateOperationAssignment(editing.id, input)
          : await taxWorkApi.createOperationAssignment({ ...input, tax_client_id: form.client?.id, practice_operation_template_id: Number(form.template_id) }));
      } catch (error) {
        setFailure(operationsProblem(error, 'The assignment couldn’t be saved.'));
      }
    });
  }

  return (
    <TaxDialog
      open={assignment !== null}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      wide
      title={editing ? `Edit ${editing.tax_client_name ?? 'assignment'}` : 'Assign a template to a client'}
      description="The client gets a checklist from the template each period. Payroll runs stay on the Payroll Run Board."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="operation-assignment-form" loading={busy}>{editing ? 'Save assignment' : 'Assign template'}</Button>
      </>}
    >
      <form id="operation-assignment-form" noValidate onSubmit={submit} className="space-y-5">
        {failure && <Alert tone="error">{failure}</Alert>}
        {editing ? (
          <p className="text-sm text-neutral-700">Client: <span className="font-semibold">{editing.tax_client_name ?? 'Tax client'}</span></p>
        ) : (
          <ClientPicker
            value={form.client?.id ?? null}
            name={form.client?.name ?? ''}
            onPick={(client) => update({ client: client ? { id: client.id, name: client.display_name } : null })}
            emptyHint="No active client matches. Add the client first, then assign the work."
          />
        )}
        <Select label="Template" value={form.template_id} disabled={Boolean(editing)} onChange={(event) => update({ template_id: event.target.value, excluded: [] })}>
          <option value="">Choose…</option>
          {choices.map((item) => <option key={item.id} value={item.id}>{item.name} · {recurrenceLabel(item.recurrence_type, item.recurrence_interval)}</option>)}
        </Select>
        <FieldGroup title="Schedule">
          <div className="grid gap-3 sm:grid-cols-2">
            <Select label="How often" value={form.cadence_type} onChange={(event) => update({ cadence_type: event.target.value as OperationRecurrence | '' })}>
              <option value="">Same as the template</option>
              {RECURRENCES.map((value) => <option key={value} value={value}>{RECURRENCE_LABELS[value]}</option>)}
            </Select>
            {form.cadence_type === 'custom' && (
              <Input label="Days apart" type="number" inputMode="numeric" min={1} max={366} value={form.cadence_interval} onChange={(event) => update({ cadence_interval: event.target.value })} />
            )}
          </div>
          <div className="grid gap-3 sm:grid-cols-2">
            <Input label="Starts (Guam, ChST)" type="date" value={form.active_from} onChange={(event) => update({ active_from: event.target.value })} />
            <Input label="Ends (optional)" type="date" value={form.active_until} onChange={(event) => update({ active_until: event.target.value })} />
          </div>
          <CheckboxRow label="Generate this client’s checklists on their own" checked={form.auto_generate} onChange={(value) => update({ auto_generate: value })} />
          {editing && <CheckboxRow label="On" hint="Turn it off to stop new checklists. Past checklists stay." checked={form.is_active} onChange={(value) => update({ is_active: value })} />}
        </FieldGroup>
        {template?.tasks && template.tasks.length > 0 && (
          <FieldGroup title="Tasks this client gets">
            <p className="text-sm text-neutral-600">Untick a task this client doesn’t need.</p>
            {template.tasks.filter((task) => task.is_active).map((task) => (
              <CheckboxRow
                key={task.id}
                label={task.title}
                checked={!form.excluded.includes(task.id)}
                onChange={(checked) => update({ excluded: checked ? form.excluded.filter((id) => id !== task.id) : [...form.excluded, task.id] })}
              />
            ))}
          </FieldGroup>
        )}
      </form>
    </TaxDialog>
  );
}

/** Which clients get which recurring checklists. Every Tax staff member can see them; Tax admins change them. */
export function OperationAssignmentsView({ onUnavailable, cyclePath }: { onUnavailable: () => void; cyclePath: (cycleId: number) => string }): ReactElement {
  const isAdmin = useIsTaxAdmin();
  const { assignments, total, hasMore, loadingMore, reset, loadMore, update } = useAssignmentPages();
  const [templates, setTemplates] = useState<OperationTemplate[]>([]);
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState<OperationAssignment | 'new' | null>(null);
  const [deleting, setDeleting] = useState<OperationAssignment | null>(null);
  const [problem, setProblem] = useState<string>();
  const [deleteError, setDeleteError] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const [generated, setGenerated] = useState<{ id: number; label: string }>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(undefined);
    reset();
    Promise.all([
      taxWorkApi.listOperationAssignments({ page: 1, per_page: ASSIGNMENTS_PER_PAGE }, controller.signal),
      taxWorkApi.listOperationTemplates({}, controller.signal),
    ])
      .then(([page, response]) => {
        if (controller.signal.aborted) return;
        reset(page);
        setTemplates(response.operation_templates);
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) return onUnavailable();
        setLoadError(operationsProblem(error, 'Client assignments couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [attempt, onUnavailable, reset]);

  const templateFor = (id: number) => templates.find((template) => template.id === id);

  function generate(assignment: OperationAssignment): void {
    void run(async () => {
      setProblem(undefined);
      setNotice(undefined);
      setGenerated(undefined);
      try {
        const response = await taxWorkApi.generateOperationCycle(assignment.id);
        setGenerated({ id: response.operation_cycle.id, label: response.operation_cycle.cycle_label ?? 'the checklist' });
        setNotice(response.created
          ? `Checklist generated for ${assignment.tax_client_name ?? 'the client'}.`
          : `${assignment.tax_client_name ?? 'The client'} already has this period’s checklist.`);
      } catch (error) {
        setProblem(operationsProblem(error, 'The checklist couldn’t be generated.'));
      }
    });
  }

  return (
    <section aria-labelledby="operation-assignments-title" className="space-y-4">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <h2 id="operation-assignments-title" className="text-base font-bold text-neutral-950">Client assignments</h2>
        {isAdmin && <Button type="button" onClick={() => setEditing('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Assign a template</Button>}
      </div>
      {!isAdmin && <Alert tone="info">Only Tax admins assign templates to clients. You can generate a client’s checklist for this period.</Alert>}
      <div aria-live="polite" className="space-y-2">
        {problem && <Alert tone="error">{problem}</Alert>}
        {notice && (
          <Alert tone="success" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
            <span>{notice}</span>
            {generated && <Link to={cyclePath(generated.id)} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">Open {generated.label}</Link>}
          </Alert>
        )}
      </div>
      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !assignments ? (
        <WorkspaceLoader label="Loading client assignments" />
      ) : assignments.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h3 className="text-base font-bold text-neutral-950">No client has a template yet</h3>
          <p className="mt-1 text-sm text-neutral-600">{isAdmin ? 'Assign a template to a client to start their recurring checklists.' : 'A Tax admin assigns templates to clients.'}</p>
        </div>
      ) : (
        <ul aria-label="Client assignments" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {assignments.map((assignment) => {
            const template = templateFor(assignment.practice_operation_template_id);
            const legacy = assignment.legacy_readonly || template?.category === 'payroll';
            return (
              <li key={assignment.id} className="flex flex-col gap-3 px-4 py-3 sm:flex-row sm:items-start sm:justify-between">
                <div className="min-w-0 space-y-1">
                  <Link to={taxClientPath(assignment.tax_client_id)} className="inline-flex min-h-11 items-center break-words font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0">
                    {assignment.tax_client_name ?? 'Tax client'}
                  </Link>
                  <p className="text-sm text-neutral-700">{template?.name ?? 'Template'}</p>
                  <p className="text-sm text-neutral-600">
                    {assignment.cadence_type ? recurrenceLabel(assignment.cadence_type, assignment.cadence_interval) : template ? `${recurrenceLabel(template.recurrence_type, template.recurrence_interval)} (template’s schedule)` : ''}
                    {assignment.active_from ? ` · from ${formatDate(assignment.active_from)}` : ''}
                    {assignment.active_until ? ` to ${formatDate(assignment.active_until)}` : ''}
                  </p>
                  <span className="flex flex-wrap gap-1.5">
                    {!assignment.is_active && <Badge>Turned off</Badge>}
                    {assignment.excluded_template_task_ids.length > 0 && <Badge variant="outline">{assignment.excluded_template_task_ids.length} task{assignment.excluded_template_task_ids.length === 1 ? '' : 's'} left out</Badge>}
                    {legacy && <Badge variant="warning">Migrated history · read-only</Badge>}
                  </span>
                </div>
                {!legacy && (
                  <div className="flex shrink-0 items-center gap-1 self-end sm:self-start">
                    {assignment.is_active && (
                      <Button type="button" variant="outline" disabled={busy} onClick={() => generate(assignment)}>
                        <PlayCircle aria-hidden="true" className="mr-2 h-4 w-4" />Generate
                      </Button>
                    )}
                    {isAdmin && (
                      <>
                        <button type="button" className={iconButton} disabled={busy} aria-label={`Edit ${assignment.tax_client_name ?? 'assignment'}`} onClick={() => setEditing(assignment)}><Pencil aria-hidden="true" className="h-4 w-4" /></button>
                        <button type="button" className={iconButton} disabled={busy} aria-label={`Delete ${assignment.tax_client_name ?? 'assignment'}`} onClick={() => { setDeleteError(undefined); setDeleting(assignment); }}><Trash2 aria-hidden="true" className="h-4 w-4" /></button>
                      </>
                    )}
                  </div>
                )}
              </li>
            );
          })}
        </ul>
      )}
      {assignments && hasMore && (
        <div className="flex flex-col gap-2 text-sm text-neutral-600 sm:flex-row sm:items-center sm:justify-between">
          <span>Showing {assignments.length} of {total} assignments.</span>
          <Button type="button" variant="outline" loading={loadingMore} onClick={() => loadMore((error) => setProblem(operationsProblem(error, 'More client assignments couldn’t be loaded.')))}>Load more</Button>
        </div>
      )}
      {isAdmin && (
        <>
          <AssignmentDialog
            assignment={editing}
            templates={templates}
            onClose={() => setEditing(null)}
            onSaved={(saved) => {
              update((current) => [...current.filter((item) => item.id !== saved.id), saved].sort((a, b) => a.id - b.id), editing === 'new' ? 1 : 0);
              setNotice(editing === 'new' ? `${saved.tax_client_name ?? 'The client'} now gets this checklist.` : 'Assignment saved.');
              setGenerated(undefined);
              setEditing(null);
            }}
          />
          <ConfirmDialog
            open={deleting !== null}
            title="Remove this assignment?"
            description={`${deleting?.tax_client_name ?? 'The client'} stops getting this checklist. An assignment with checklists can only be turned off.`}
            confirmLabel="Remove assignment"
            danger
            busy={busy}
            error={deleteError}
            onCancel={() => setDeleting(null)}
            onConfirm={() => {
              if (!deleting) return;
              void run(async () => {
                try {
                  await taxWorkApi.deleteOperationAssignment(deleting.id);
                  update((current) => current.filter((item) => item.id !== deleting.id), -1);
                  setNotice('Assignment removed.');
                  setGenerated(undefined);
                  setDeleting(null);
                } catch (error) {
                  setDeleteError(operationsProblem(error, 'The assignment couldn’t be removed.'));
                }
              });
            }}
          />
        </>
      )}
    </section>
  );
}
