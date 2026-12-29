import { useFirmName } from '@/hooks/useFirmName';
import { useEffect, useState } from 'react';
import { formatDate } from '@/lib/display-date';

type ReportChannel = 'mail' | 'fax' | 'electronic' | 'other';
interface ReportAttempt {
  id: number;
  result: 'submitted' | 'accepted' | 'rejected' | 'resubmit';
  submitted_on: string;
  channel: ReportChannel;
  submitted_by_name: string;
  reference: string;
  hire_on: string;
}

export interface ComplianceDetails {
  first_work_day: string | null;
  rehire: boolean;
  form_choice?: 'new_form' | 'supplement_b' | null;
  completed_on?: string | null;
  completed_by_name?: string | null;
  supplement_b_completed_on?: string | null;
  expected_short_employment?: boolean;
  target_on?: string | null;
  reverification_due_on?: string | null;
  reverified_on?: string | null;
  retain_until?: string | null;
  keep_while_employed?: boolean;
  paper_location?: string | null;
  note?: string | null;
  prior?: { first_work_day: string | null; section1_completed_on: string | null; section2_completed_on: string | null } | null;
  first_compensated_on?: string | null;
  previous_separation_on?: string | null;
  hire_on?: string | null;
  days_separated?: number | null;
  separation_estimated?: boolean;
  can_record_outcome?: boolean;
  attempts?: ReportAttempt[];
}

export type ComplianceAction = 'dates' | 'submit' | 'outcome' | 'not_reportable';
export interface ReportRosterEntry {
  id: number;
  lock_version: number;
  employee_name: string;
  hire_on: string;
}
export type LoadReportRoster = (taskId: number, signal: AbortSignal) => Promise<ReportRosterEntry[]>;
export type ComplianceInput = Record<string, string | boolean | Pick<ReportRosterEntry, 'id' | 'lock_version'>[]>;
const csedKey = 'csed_new_hire_report';
const control = 'mt-1 block min-h-11 w-full min-w-0 rounded-md border border-neutral-300 bg-white px-3 text-base';
const grid = 'grid gap-3 sm:grid-cols-2';
const channelLabels = { mail: 'Mail', fax: 'Fax', electronic: 'Electronic', other: 'Other' };
const dateLabels = { mail: 'Postmark date', fax: 'Fax transmission date', electronic: 'Electronic transmission date', other: 'Submission evidence date' };
const outcomes = { submitted: 'Submitted', accepted: 'Accepted', rejected: 'Rejected', resubmit: 'Resubmit' };
const evidenceHint = "Don't record document numbers or SSNs";

function DateField({ label, name, value, required }: { label: string; name: string; value?: string | null; required?: boolean }) {
  return <label className="block min-w-0 text-sm font-medium">{label}
    <input className={control} type="date" name={name} defaultValue={value ?? ''} required={required} />
  </label>;
}

function TextField({ label, name, value, required, max = 160 }: { label: string; name: string; value?: string | null; required?: boolean; max?: number }) {
  return <label className="block min-w-0 text-sm font-medium">{label}
    <input className={control} name={name} defaultValue={value ?? ''} required={required} maxLength={max} />
  </label>;
}

export function ComplianceSummary({ taskKey, details }: { taskKey: string; details: ComplianceDetails }) {
  const firm = useFirmName();
  if (taskKey === csedKey) return <div className="space-y-2 text-sm text-neutral-700">
    {details.rehire && <p>Rehire{details.previous_separation_on && ` · Prior separation ${formatDate(details.previous_separation_on)}`}
      {details.days_separated != null && ` · ${details.separation_estimated ? 'Estimated ' : ''}${details.days_separated} days separated`}</p>}
    {details.hire_on ? <p>Reporting hire date {formatDate(details.hire_on)}</p> : <p>Enter both hire dates to calculate the 20-day reporting target.</p>}
    {!!details.attempts?.length && <ul className="space-y-2 rounded-md bg-neutral-50 p-3">
      {details.attempts.map(attempt => <li key={attempt.id} className="break-words">
        <strong>{outcomes[attempt.result]} · {channelLabels[attempt.channel]}</strong>
        <div>{dateLabels[attempt.channel]} {formatDate(attempt.submitted_on)} · {attempt.submitted_by_name}</div>
        <div>Reference {attempt.reference}</div>
      </li>)}
    </ul>}
  </div>;

  return <div className="space-y-1 text-sm text-neutral-700">
    {details.rehire && <p>Rehire{details.form_choice === 'supplement_b' ? ' · Supplement B on the prior paper form' :
      details.form_choice === 'new_form' ? ' · New paper form' : ` · Waiting for ${firm} to choose the form`}</p>}
    {details.first_work_day && <p>First work day {formatDate(details.first_work_day)}</p>}
    {details.target_on && details.form_choice !== 'supplement_b' &&
      <p>Section 2 internal target {formatDate(details.target_on)}{details.expected_short_employment ? ' · Short employment' : ''}</p>}
    {details.completed_on && <p>Paper completion {formatDate(details.completed_on)} · {details.completed_by_name}</p>}
    {details.supplement_b_completed_on && <p>Supplement B completed {formatDate(details.supplement_b_completed_on)}</p>}
    {details.reverified_on && <p>Reverified {formatDate(details.reverified_on)}</p>}
    {details.prior && <p>Prior form{details.prior.first_work_day && ` · First work day ${formatDate(details.prior.first_work_day)}`}
      {details.prior.section1_completed_on && ` · Section 1 ${formatDate(details.prior.section1_completed_on)}`}
      {details.prior.section2_completed_on && ` · Section 2 ${formatDate(details.prior.section2_completed_on)}`}</p>}
    {details.retain_until && <p>Keep the paper form through at least {formatDate(details.retain_until)}.</p>}
    {details.keep_while_employed && <p>Keep while employed; then the later of 3 years after hire or 1 year after termination</p>}
    {details.paper_location && <p className="break-words">Paper location {details.paper_location}</p>}
    {details.note && <p className="whitespace-pre-line break-words">{details.note}</p>}
  </div>;
}

export function ComplianceFields({ taskId, taskKey, details, staff, open, action, setAction, loadReportRoster }: {
  taskId: number;
  taskKey: string;
  loadReportRoster: LoadReportRoster;
  details: ComplianceDetails;
  staff: boolean;
  open: boolean;
  action: ComplianceAction;
  setAction: (value: ComplianceAction) => void;
}) {
  if (taskKey === csedKey) return <NewHireFields taskId={taskId} details={details} staff={staff} open={open} action={action}
    setAction={setAction} loadReportRoster={loadReportRoster} />;

  if (taskKey === 'i9_reverification') return <DateField label="Reverified on" name="reverified_on" value={details.reverified_on} required />;
  if (taskKey === 'i9_section_1') return <div className={grid}>
    <DateField label="Section 1 completed on" name="completed_on" value={details.completed_on} required />
    <TextField label="Completed by" name="completed_by_name" value={details.completed_by_name} required />
    <p className="text-sm text-neutral-700">{evidenceHint}</p>
  </div>;
  return <SectionTwoFields details={details} staff={staff} />;
}

function SectionTwoFields({ details, staff }: { details: ComplianceDetails; staff: boolean }) {
  const [choice, setChoice] = useState(details.form_choice ?? '');
  const [completionDate, setCompletionDate] = useState(details.completed_on ?? details.supplement_b_completed_on ?? '');
  const supplement = choice === 'supplement_b';

  return <>
    <p className="text-sm text-neutral-700">The employer keeps the paper I-9 and decides whether to use Supplement B. Record dates and where the paper is kept.</p>
    {staff && details.rehire && <label className="block text-sm font-medium">Paper form for this rehire
      <select className={control} name="form_choice" value={choice} onChange={event => setChoice(event.target.value)} required>
        <option value="">Choose form</option>
        <option value="new_form">New paper I-9</option>
        <option value="supplement_b" disabled={!details.prior?.section2_completed_on}>Supplement B on the prior form</option>
      </select>
    </label>}
    {staff && details.rehire && !details.prior?.section2_completed_on &&
      <p className="text-sm text-neutral-700">Use a new paper I-9 if the prior form has no recorded Section 2 completion.</p>}
    <div className={grid}>
      <DateField label="First work day" name="first_work_day" value={details.first_work_day} required />
      <DateField label="Next reverification due on (if applicable)" name="reverification_due_on" value={details.reverification_due_on} />
    </div>
    {!supplement && <label className="flex min-h-11 items-center gap-2 text-sm">
      <input type="checkbox" name="expected_short_employment" defaultChecked={details.expected_short_employment} />
      Employment is expected to last fewer than three business days
    </label>}
    <div className={grid}>
      <label className="block min-w-0 text-sm font-medium">{supplement ? 'Supplement B' : 'Section 2'} completed on
        <input className={control} type="date" name="completed_on" value={completionDate} onChange={event => setCompletionDate(event.target.value)} />
      </label>
      {!supplement && <TextField label="Completed by" name="completed_by_name" value={details.completed_by_name} required={!!completionDate} />}
      <TextField label="Paper location (optional)" name="paper_location" value={details.paper_location} />
      {staff && <TextField label="Staff note (optional)" name="note" value={details.note} max={500} />}
    </div>
    <p className="text-sm text-neutral-700">{evidenceHint}</p>
  </>;
}

function NewHireFields({ taskId, details, action, setAction, staff, open, loadReportRoster }: {
  taskId: number;
  loadReportRoster: LoadReportRoster;
  details: ComplianceDetails;
  action: ComplianceAction;
  setAction: (action: ComplianceAction) => void;
  staff: boolean;
  open: boolean;
}) {
  const [channel, setChannel] = useState<ReportChannel>('mail');
  return <>
    <label className="block text-sm font-medium">Reporting action
      <select className={control} value={action} onChange={event => setAction(event.target.value as ComplianceAction)}>
        {open && <>
          <option value="dates">Save hire dates</option>
          <option value="submit">Record a manual submission</option>
          {staff && <option value="not_reportable">Mark as not reportable</option>}
        </>}
        {details.can_record_outcome && <option value="outcome">Record agency outcome</option>}
      </select>
    </label>
    {(action === 'dates' || action === 'submit') && <div className={grid}>
      <DateField label="First day reporting to work" name="first_work_day" value={details.first_work_day} required />
      <DateField label="First compensated day" name="first_compensated_on" value={details.first_compensated_on} required />
    </div>}
    {action === 'submit' && <>
      <p className="text-sm text-neutral-700">Record evidence of a report you sent separately. Keep Social Security numbers out of these fields.</p>
      <div className={grid}>
        <label className="block text-sm font-medium">Channel
          <select className={control} name="channel" value={channel} onChange={event => setChannel(event.target.value as ReportChannel)}>
            {Object.entries(channelLabels).map(([id, label]) => <option key={id} value={id}>{label}</option>)}
          </select>
        </label>
        <DateField label={dateLabels[channel]} name="submitted_on" required />
        <TextField label="Submitted by" name="submitted_by_name" required />
        <TextField label="Evidence reference" name="reference" required />
      </div>
      <ReportRoster taskId={taskId} load={loadReportRoster} />
      {staff && <label className="flex min-h-11 items-center gap-2 text-sm">
        <input type="checkbox" name="confirm_short_rehire" />
        Cornerstone confirmed reportability for any listed rehire with a separation under 60 days
      </label>}
    </>}
    {action === 'not_reportable' && <TextField label="Reason (keep Social Security numbers out)" name="reason" required max={500} />}
    {action === 'outcome' && <label className="block text-sm font-medium">Agency outcome
      <select className={control} name="result" required defaultValue="">
        <option value="">Choose outcome</option>
        <option value="accepted">Accepted</option>
        <option value="rejected">Rejected</option>
        <option value="resubmit">Resubmit</option>
      </select>
    </label>}
  </>;
}

function ReportRoster({ taskId, load }: { taskId: number; load: LoadReportRoster }) {
  const [entries, setEntries] = useState<ReportRosterEntry[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  useEffect(() => {
    const controller = new AbortController();
    void load(taskId, controller.signal)
      .then(result => { if (!controller.signal.aborted) setEntries(result); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [taskId, load, attempt]);

  if (failed) return <div className="text-sm">
    <p role="alert">Other eligible employees could not be loaded.</p>
    <button type="button" className="min-h-11 underline" onClick={() => { setFailed(false); setAttempt(value => value + 1); }}>
      Retry loading employees
    </button>
  </div>;
  if (!entries) return <p role="status" className="text-sm text-neutral-700">Checking for other eligible employees…</p>;
  if (!entries.length) return null;

  return <fieldset className="rounded-md border border-neutral-200 p-3">
    <legend className="px-1 text-sm font-medium">Other employees on this same submission</legend>
    {entries.map(entry => <label key={entry.id} className="flex min-h-11 items-center gap-2 break-words text-sm">
      <input type="checkbox" name="additional_task" value={`${entry.id}:${entry.lock_version}`} />
      <span className="min-w-0">{entry.employee_name} · {formatDate(entry.hire_on)}</span>
    </label>)}
  </fieldset>;
}
