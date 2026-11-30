import { useEffect, useState, type FormEvent } from 'react';
import { EmployeeCredentialsCard } from '@/components/employees/EmployeeCredentialsCard';
import { EmployeePoliciesCard } from '@/components/employees/EmployeePoliciesCard';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { formatDate } from '@/lib/display-date';
import api, { ApiError } from '@/services/api';

export interface HrTaskCardSlotProps {
  companyId: number;
  employeeId: number;
  audience: "staff" | "client";
}

interface HrTask {
  id: number;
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
  note?: string;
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

  async function save(task: HrTask, status: string, note: string) {
    const updated = await api.patch<HrTask>(`${path}/${task.id}`, { status, note, lock_version: task.lock_version }, { companyId });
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
            {tasks.map(task => <TaskRow key={task.id} task={task} staff={audience === 'staff'} save={save} reload={reload} />)}
          </ul>
        </CardContent>
      </Card>;
    })}
  </div>;
}

function TaskRow({ task, staff, save, reload }: {
  task: HrTask;
  staff: boolean;
  save: (task: HrTask, status: string, note: string) => Promise<void>;
  reload: () => void;
}) {
  const [editing, setEditing] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const owner = { client: staff ? 'Client' : 'You', cornerstone: 'Cornerstone', employee: 'Employee (on paper)' }[task.owner_party];

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    setSaving(true);
    setError('');
    try {
      await save(task, String(form.get('status') ?? 'done'), String(form.get('note') ?? '').trim());
      setEditing(false);
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'The task could not be saved.');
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
        {task.due_on && <p className="text-sm text-neutral-600">Due {formatDate(task.due_on)}</p>}
        {task.due_basis && <p className="whitespace-pre-line text-sm text-neutral-600">{task.due_basis}</p>}
        {task.note && <p className="whitespace-pre-line text-sm text-neutral-600">{task.note}</p>}
      </div>
      {task.writable && !editing && <Button type="button" variant="outline" className="min-h-11" aria-label={`Update ${task.label}`}
        onClick={() => setEditing(true)}>Update task</Button>}
    </div>
    {task.writable && editing && <form onSubmit={event => void submit(event)} className="space-y-3" aria-label={task.label}>
      <fieldset disabled={saving} className="space-y-3">
        {staff && <label className="block text-sm font-medium">Status
          <select name="status" className="mt-1 block min-h-11 rounded-md border border-neutral-300 bg-white px-3 text-base">
            <option value="done">Done</option>
            <option value="waived">Waived</option>
          </select>
        </label>}
        <label className="block text-sm font-medium">{staff ? 'Note' : 'Note (optional)'}
          <textarea className="mt-1 block w-full rounded-md border border-neutral-300 bg-white p-2 text-base"
            name="note" rows={2} required={staff} maxLength={1000} />
        </label>
        {error && <div className="space-y-2">
          <Alert role="alert" tone="error">{error}</Alert>
          <Button type="button" variant="outline" onClick={reload}>Reload checklist</Button>
        </div>}
        <div className="flex flex-wrap gap-2">
          <Button type="submit" className="min-h-11">{saving ? 'Saving…' : staff ? 'Save status' : 'Mark done'}</Button>
          <Button type="button" variant="outline" className="min-h-11" onClick={() => { setEditing(false); setError(''); }}>Cancel</Button>
        </div>
      </fieldset>
    </form>}
  </li>;
}
