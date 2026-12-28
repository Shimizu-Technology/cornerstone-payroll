import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useCallback, useEffect, useId, useState, type FormEvent } from 'react';
import { EmployeeCredentialsCard } from '@/components/employees/EmployeeCredentialsCard';
import { EmployeePoliciesCard } from '@/components/employees/EmployeePoliciesCard';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { apiErrorCode } from '@/lib/api-error-code';
import { formatDate } from '@/lib/display-date';
import api, { ApiError } from '@/services/api';
import { ComplianceFields, ComplianceSummary, type ComplianceDetails, type ComplianceAction, type ComplianceInput, type LoadReportRoster, type ReportRosterEntry } from './HrComplianceFields';

export interface HrTaskCardSlotProps {
  companyId: number;
  employeeId: number;
  audience: "staff" | "client";
}

interface HrTask {
  id: number;
  task_key?: string;
  compliance?: ComplianceDetails;
  label: string;
  lifecycle_kind: 'onboarding' | 'offboarding' | 'standing';
  owner_party: 'client' | 'cornerstone' | 'employee';
  status: 'open' | 'done' | 'waived' | 'not_applicable' | 'cancelled';
  completed_on: string | null;
  writable: boolean;
  lock_version: number;
  activation_ended_on: string | null;
  due_on?: string;
  due_basis?: string;
  description?: string;
  instructions?: string;
  note?: string;
  /** How a done "Complete your W-4" came in, e.g. "Signed online through an emailed link" or "Paper form". */
  completed_via?: string;
  completed_signed_on?: string | null;
}

interface Checklist {
  turned_off_at: string | null;
  tasks: HrTask[];
}

const sections = {
  onboarding: 'Onboarding',
  offboarding: 'Offboarding',
  standing: 'Other HR tasks',
};
const statuses = { open: 'Open', done: 'Done', waived: 'Waived', not_applicable: 'Not applicable', cancelled: 'Cancelled' };
const inGuam = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', dateStyle: 'medium' });

function complianceInput(form: FormData, action: ComplianceAction): ComplianceInput {
  const values = Object.fromEntries(Array.from(form, ([key, value]) => [key, String(value)]));
  delete values.additional_task;
  const additionalTasks = form.getAll('additional_task').map(entry => {
    const [id, version] = String(entry).split(':');
    return { id: Number(id), lock_version: Number(version) };
  });
  return {
    ...values,
    action,
    additional_tasks: additionalTasks,
    expected_short_employment: form.has('expected_short_employment'),
    confirm_short_rehire: form.has('confirm_short_rehire'),
  };
}

export default function HrTaskCardSlot(props: HrTaskCardSlotProps) {
  const [refreshVersion, setRefreshVersion] = useState(0);
  const bump = () => setRefreshVersion(value => value + 1);

  return (
    <>
      <ChecklistCards key={`${props.audience}:${props.companyId}:${props.employeeId}:${refreshVersion}`} {...props} />
      <EmployeePoliciesCard
        key={`policies:${props.audience}:${props.companyId}:${props.employeeId}`}
        {...props}
        onChanged={bump}
      />
      <EmployeeCredentialsCard
        key={`credentials:${props.audience}:${props.companyId}:${props.employeeId}`}
        {...props}
        onChanged={bump}
      />
    </>
  );
}

function ChecklistCards({ companyId, employeeId, audience }: HrTaskCardSlotProps) {
  const [checklist, setChecklist] = useState<Checklist>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const path = `/${audience === 'staff' ? 'admin' : 'client'}/employees/${employeeId}/hr_tasks`;

  useEffect(() => {
    const controller = new AbortController();
    void api.get<Checklist | undefined>(path, undefined, { companyId, signal: controller.signal })
      .then(result => {
        if (!controller.signal.aborted) setChecklist(Array.isArray(result?.tasks) ? result : undefined);
      })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (problem instanceof ApiError && (problem.status === 403 || problem.status === 404)) {
          setChecklist(undefined);
        } else {
          setError('The HR checklist could not be loaded.');
        }
      });
    return () => controller.abort();
  }, [path, companyId, attempt]);

  const loadReportRoster = useCallback<LoadReportRoster>(async (taskId, signal) => {
    const result = await api.get<{ roster: ReportRosterEntry[] }>(path, { report_roster_for: taskId }, { companyId, signal });
    return result.roster;
  }, [path, companyId]);

  async function save(task: HrTask, status: string, note: string, compliance?: ComplianceInput) {
    const updated = await api.patch<HrTask>(`${path}/${task.id}`, { status, note, compliance, lock_version: task.lock_version }, { companyId });
    if (compliance) setAttempt(value => value + 1);
    setChecklist(current => current && { ...current, tasks: current.tasks.map(row => row.id === task.id ? updated : row) });
  }

  if (error) return <Alert tone="error">
    <span role="alert">{error}</span>
    <Button type="button" variant="outline" className="ml-2" onClick={() => { setError(''); setAttempt(value => value + 1); }}>Retry</Button>
  </Alert>;
  function reload() {
    setChecklist(undefined);
    setAttempt(value => value + 1);
  }

  if (!checklist?.tasks.length) return null;

  return <div className="space-y-4">
    {checklist.turned_off_at && <Alert tone="info">HR checklists turned off on {inGuam.format(new Date(checklist.turned_off_at))}.</Alert>}
    {Object.entries(sections).map(([kind, title]) => {
      const tasks = checklist.tasks.filter(row => row.lifecycle_kind === kind);
      if (!tasks.length) return null;

      return <Card key={kind}>
        <CardHeader>
          <CardTitle>{title}</CardTitle>
          {kind === 'onboarding' && <p className="text-sm text-neutral-600">Tracks paperwork separately from pay setup.</p>}
        </CardHeader>
        <CardContent>
          <ul className="divide-y divide-neutral-200">
            {tasks.map(task => <TaskRow key={task.id} task={task} staff={audience === 'staff'} save={save} reload={reload} loadReportRoster={loadReportRoster} />)}
          </ul>
        </CardContent>
      </Card>;
    })}
  </div>;
}

function TaskRow({ task, staff, save, reload, loadReportRoster }: {
  task: HrTask;
  staff: boolean;
  save: (task: HrTask, status: string, note: string, compliance?: ComplianceInput) => Promise<void>;
  reload: () => void;
  loadReportRoster: LoadReportRoster;
}) {
  const noteHintId = useId();
  const firm = useFirmName();
  const [editing, setEditing] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<{ message: string; checklistOff: boolean }>();
  const details = task.compliance;
  const taskKey = task.task_key ?? '';
  const csed = taskKey === 'csed_new_hire_report';
  const [action, setAction] = useState<ComplianceAction>('dates');
  const [waiving, setWaiving] = useState(false);
  const canWaive = staff && details && !csed && task.status === 'open';
  const canEdit = task.writable && (!details ||
    (csed ? task.status === 'open' || details.can_record_outcome :
      (taskKey !== 'i9_section_1' || details.form_choice === 'new_form') && ['open', 'done'].includes(task.status)));
  const w4Task = taskKey === 'complete_your_w4';
  // The employee signs their W-4 online or on paper: the task says which once it's done, never assumes paper.
  const owner = { client: staff ? 'Client' : 'You', cornerstone: staff ? 'Cornerstone' : sentenceStart(firm), employee: w4Task ? 'Employee' : 'Employee (on paper)' }[task.owner_party];
  // A done W-4 has nothing left to be due.
  const showDue = Boolean(task.due_on) && taskKey !== 'i9_section_2' && !(w4Task && task.status !== 'open');

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    setSaving(true);
    setError(undefined);
    try {
      const compliance = details && !waiving ? complianceInput(form, action) : undefined;
      await save(task, waiving ? 'waived' : String(form.get('status') ?? 'done'), compliance ? '' : String(form.get('note') ?? '').trim(), compliance);
      setEditing(false);
    } catch (problem) {
      setError({
        message: problem instanceof Error ? problem.message : 'The task could not be saved.',
        checklistOff: apiErrorCode(problem) === 'hr_checklist_off',
      });
    } finally {
      setSaving(false);
    }
  }

  return <li className="min-w-0 space-y-2 py-3">
    <div className="flex flex-wrap items-start justify-between gap-3">
      <div className="min-w-0 break-words">
        <h3 className="font-medium text-neutral-950">{task.label}</h3>
        <p className="text-sm text-neutral-700">{owner} · <span aria-live="polite">{statuses[task.status]}{task.completed_on && ` ${formatDate(task.completed_on)}`}</span></p>
        {task.activation_ended_on && <p className="text-sm text-neutral-600">Activation ended {inGuam.format(new Date(task.activation_ended_on))}</p>}
        {task.description && <p className="text-sm text-neutral-600">{task.description}</p>}
        {task.instructions && <p className="whitespace-pre-line text-sm text-neutral-600">{task.instructions}</p>}
        {task.completed_via && <p className="text-sm text-neutral-600">
          {task.completed_via}{task.completed_signed_on ? ` · Signed ${formatDate(task.completed_signed_on)}` : ''}</p>}
        {showDue && task.due_on && <p className="text-sm text-neutral-600">Due {formatDate(task.due_on)}</p>}
        {task.due_basis && (taskKey !== 'i9_section_2' || !task.due_on) && !(w4Task && task.status !== 'open') &&
          <p className="whitespace-pre-line text-sm text-neutral-600">{task.due_basis}</p>}
        {task.note && <p className="whitespace-pre-line text-sm text-neutral-600">{task.note}</p>}
      </div>
      {canEdit && !editing && <Button type="button" variant="outline" className="min-h-11" aria-label={`Update ${task.label}`}
        onClick={() => { setAction(task.status === 'open' || !csed ? 'dates' : 'outcome'); setWaiving(false); setEditing(true); }}>
        {details ? 'Record details' : 'Update task'}</Button>}
    </div>
    {details && <ComplianceSummary taskKey={taskKey} details={details} />}
    {canEdit && editing && <form onSubmit={event => void submit(event)} className="space-y-3" aria-label={task.label}>
      <fieldset disabled={saving} className="space-y-3">
        {canWaive && <label className="block text-sm font-medium">Paperwork action
          <select value={waiving ? 'waive' : 'record'} onChange={event => setWaiving(event.target.value === 'waive')}
            className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 text-base">
            <option value="record">Record paper details</option>
            <option value="waive">Waive checklist task</option>
          </select>
        </label>}
        {details && !waiving ? <ComplianceFields taskId={task.id} taskKey={taskKey} details={details} staff={staff} open={task.status === 'open'}
          action={action} setAction={setAction} loadReportRoster={loadReportRoster} /> : <>
          {staff && !details && <label className="block text-sm font-medium">Status
            <select name="status" className="mt-1 block min-h-11 rounded-md border border-neutral-300 bg-white px-3 text-base">
              <option value="done">Done</option>
              <option value="waived">Waived</option>
            </select>
          </label>}
          <label className="block text-sm font-medium">{waiving ? 'Reason for waiving this checklist task' : staff ? 'Note' : 'Note (optional)'}
            <textarea className="mt-1 block w-full rounded-md border border-neutral-300 bg-white p-2 text-base"
              name="note" rows={2} required={staff} maxLength={1000} aria-describedby={noteHintId} />
          </label>
          <p id={noteHintId} className="text-sm text-neutral-600">Don't record SSNs or document numbers</p>
        </>}
        {error && <div className="space-y-2">
          <Alert role="alert" tone="error">{error.message}</Alert>
          <Button type="button" variant="outline" className="min-h-11" onClick={reload}>{error.checklistOff ? 'Reload' : 'Reload checklist'}</Button>
        </div>}
        <div className="flex flex-wrap gap-2">
          <Button type="submit" className="min-h-11" disabled={error?.checklistOff}>{saving ? 'Saving…' : waiving ? 'Waive checklist task' : details ? 'Save details' : staff ? 'Save status' : 'Mark done'}</Button>
          <Button type="button" variant="outline" className="min-h-11" onClick={() => { setEditing(false); setError(undefined); }}>Cancel</Button>
        </div>
      </fieldset>
    </form>}
  </li>;
}
