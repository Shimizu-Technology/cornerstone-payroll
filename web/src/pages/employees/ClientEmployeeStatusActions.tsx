import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { useCompany } from '@/contexts/CompanyContext';
import { formatDate, parseDay } from '@/lib/display-date';
import { clientEmployeeLifecycleApi, lifecycleErrorCode, maskLifecycleNote, type LifecycleEditContext } from '@/services/clientEmployeeLifecycle';
import { withholdingLettersApi } from '@/services/w4-withholding-letters';
import type { Employee } from '@/types';
import { LastDayFields } from '@/components/employees/LastDayFields';
import { EmployeeReadinessCard } from './EmployeeReadinessCard';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';

const terminationReasons = [
  { value: 'voluntary', label: 'Voluntary resignation' },
  { value: 'involuntary', label: 'Involuntary termination' },
  { value: 'layoff', label: 'Layoff' },
  { value: 'reduction_in_force', label: 'Reduction in force' },
  { value: 'end_of_contract', label: 'End of contract' },
  { value: 'retirement', label: 'Retirement' },
  { value: 'other', label: 'Other' },
];

type Transition = 'terminate' | 'rehire';
type StatusUpdate = (employee: Employee) => void;

export function ClientEmployeeStatusActions({ employee, context, onSaved }: {
  employee: Employee;
  context?: LifecycleEditContext | null;
  onSaved: StatusUpdate;
}) {
  const [open, setOpen] = useState(false);
  const [result, setResult] = useState<{ message: string; warnings?: string[] }>();
  const confirmationRef = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (result) confirmationRef.current?.focus();
  }, [result]);
  const transition = employee.status === 'active' ? 'terminate' : employee.status === 'terminated' ? 'rehire' : null;
  if (!result && (!context || context.own_record || !transition)) return null;

  return (
    <div className="space-y-3">
      {result && <div ref={confirmationRef} tabIndex={-1}><Alert tone="success">{maskLifecycleNote(result.message)}</Alert></div>}
      {result?.warnings?.map((message) => <Alert key={message}>{maskLifecycleNote(message)}</Alert>)}
      {context && !context.own_record && transition && <Button type="button" variant="outline" className="min-h-11" onClick={() => setOpen(true)}>
        {transition === 'terminate' ? 'Terminate' : 'Rehire'}
      </Button>}
      {open && transition && context && <StatusDialog
        employee={employee}
        context={context}
        transition={transition}
        onClose={() => setOpen(false)}
        onSaved={(data, feedback) => {
          setResult(feedback);
          setOpen(false);
          onSaved(data);
        }}
      />}
    </div>
  );
}

function nextDate(value?: string) {
  const date = parseDay(value);
  if (!date) return '';
  date.setUTCDate(date.getUTCDate() + 1);
  return date.toISOString().slice(0, 10);
}

function terminationDateError(date: string, hireDate: string, today: string, lastWorkedOn: string, lastWorkedError?: string): string | undefined {
  if (hireDate > today) return 'This employee’s hire date is in the future. Update the hire date before recording a termination.';
  if (!parseDay(date)) return 'Enter the date employment ended.';
  if (date > today) return 'The date employment ended cannot be in the future.';
  if (date < hireDate) return date === lastWorkedOn ? 'The last day worked must be on or after the hire date.' : 'The date employment ended must be on or after the hire date.';
  if (!lastWorkedError && date < lastWorkedOn) return 'The date employment ended must be on or after the last day worked.';
}

function StatusDialog({ employee, context, transition, onClose, onSaved }: {
  employee: Employee;
  context: LifecycleEditContext;
  transition: Transition;
  onClose: () => void;
  onSaved: (employee: Employee, result: { message: string; warnings?: string[] }) => void;
}) {
  const firm = useFirmName();
  const terminating = transition === 'terminate';
  const { activeCompany, refreshCompanies } = useCompany();
  const digitalW4 = activeCompany?.w4_digital_enabled === true;
  const [lastWorkedOn, setLastWorkedOn] = useState(context.today);
  // Null while employment ended the day they last worked. The rehire date uses it too.
  const [effectiveDate, setEffectiveDate] = useState<string | null>(null);
  const [reason, setReason] = useState('');
  const [finalPayNotes, setFinalPayNotes] = useState('');
  const [notes, setNotes] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const minDate = terminating ? employee.hire_date || '' : nextDate(employee.termination_date);
  const date = effectiveDate ?? (terminating ? lastWorkedOn : context.today);
  const [lockedOn, setLockedOn] = useState('');
  useEffect(() => {
    if (terminating || !digitalW4 || !parseDay(date)) return;
    const controller = new AbortController();
    void withholdingLettersApi.rehireStatus(employee.company_id, employee.id, date, controller.signal, true)
      .then(({ data }) => { if (!controller.signal.aborted) setLockedOn(data.locked ? date : ''); })
      .catch(() => { if (!controller.signal.aborted) setLockedOn(''); });
    return () => controller.abort();
  }, [terminating, digitalW4, employee.company_id, employee.id, date]);
  const lastWorkedError = !parseDay(lastWorkedOn)
    ? 'Enter the last day worked.'
    : lastWorkedOn > context.today ? 'The last day worked cannot be in the future.' : undefined;
  const dateError = terminating
    ? terminationDateError(date, minDate, context.today, lastWorkedOn, lastWorkedError)
    : !parseDay(date) || date < minDate || date > context.today
      ? 'The rehire date must be after the termination date and cannot be in the future.'
      : undefined;
  const minEndedOn = !lastWorkedError && lastWorkedOn > minDate ? lastWorkedOn : minDate;
  const label = terminating ? 'Terminate' : 'Rehire';
  const name = `${employee.first_name} ${employee.last_name}`;
  const needsReapproval = terminating && context.approved_runs.some((run) => run.start_date < date && date <= run.end_date);
  const needsUnapproval = terminating && context.approved_runs.some((run) => date <= run.start_date);
  const paidAfterTermination = terminating && context.last_committed_period_end && date < context.last_committed_period_end;
  const valid = !dateError && (!terminating || (!lastWorkedError && Boolean(reason)));

  async function confirm(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (saving || !valid) return;
    setError('');
    setSaving(true);
    try {
      const response = terminating
        ? await clientEmployeeLifecycleApi.terminate(employee.id, {
          effective_date: date, last_worked_on: lastWorkedOn, reason_category: reason,
          final_pay_notes: finalPayNotes.trim() || undefined, notes: notes.trim() || undefined,
        })
        : await clientEmployeeLifecycleApi.rehire(employee.id, { effective_date: date, notes: notes.trim() || undefined });
      onSaved(response.data, response);
    } catch (caught) {
      const code = lifecycleErrorCode(caught);
      if (code === 'lifecycle_mode_changed' || code === 'client_lifecycle_disabled') void refreshCompanies().catch(() => {});
      setError(code === 'lifecycle_mode_changed'
        ? 'Your company’s employee settings changed. Review the employee record before trying again.'
        : caught instanceof Error ? maskLifecycleNote(caught.message) : 'Could not save the change. Try again.');
      setSaving(false);
    }
  }

  return (
    <Dialog open onOpenChange={(next) => { if (!next && !saving) onClose(); }}>
      <DialogContent>
        <DialogHeader className="text-left">
          <DialogTitle>{label} {name}</DialogTitle>
          <DialogDescription>{terminating ? 'Record the employee’s last day and any final pay details.' : 'Choose the date this employee returned to work.'}</DialogDescription>
        </DialogHeader>
        <form onSubmit={confirm} className="mt-4 min-w-0 space-y-4">
          {terminating ? <LastDayFields lastWorkedOn={lastWorkedOn} endedOn={effectiveDate} onLastWorkedOn={setLastWorkedOn} onEndedOn={setEffectiveDate}
            min={effectiveDate === null ? minDate || undefined : undefined} endedMin={minEndedOn || undefined} max={context.today}
            lastWorkedError={lastWorkedError ?? (effectiveDate === null ? dateError : undefined)} endedError={dateError} />
          : <Input
            label="Rehire date"
            type="date"
            value={date}
            min={minDate || undefined}
            max={context.today}
            error={dateError}
            required
            onChange={(event) => setEffectiveDate(event.target.value)}
          />}
          {terminating && <>
            <Select label="Reason" value={reason} onChange={(event) => setReason(event.target.value)} placeholder="Select a reason" options={terminationReasons} required />
            <label className="block text-sm font-medium">Final pay and unused PTO payout (optional)
              <Textarea className="mt-1 min-h-20 text-base" value={finalPayNotes} maxLength={2000} onChange={(event) => setFinalPayNotes(event.target.value)} />
            </label>
          </>}
          <label className="block text-sm font-medium">Additional note (optional)
            <Textarea className="mt-1 min-h-20 text-base" value={notes} maxLength={2000} onChange={(event) => setNotes(event.target.value)} />
          </label>
          {terminating && date && <p className="text-sm text-neutral-700">
            {name} remains eligible for final pay for work through {formatDate(date)}. Regular payroll excludes them after that date.
            Existing employee app access becomes read-only for {context.former_access_years} {context.former_access_years === 1 ? 'year' : 'years'} from termination.
          </p>}
          {paidAfterTermination && <Alert>Payroll was already finalized for a period ending after this date. {sentenceStart(firm)} will review the payment for a possible correction.</Alert>}
          {needsReapproval && <Alert>This date falls within an approved payroll. {sentenceStart(firm)} will reopen and recalculate it, then ask you to approve the updated payroll again.</Alert>}
          {needsUnapproval && <Alert>{sentenceStart(firm)} needs to reopen an approved payroll before you can save this date.</Alert>}
          {!terminating && date && lockedOn === date && <Alert>Locked by tax agency. The withholding letter still applies on this rehire date.</Alert>}
          {!terminating && context.rehire_readiness && <EmployeeReadinessCard readiness={context.rehire_readiness} preview />}
          {error && <Alert tone="error">{error}</Alert>}
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" className="min-h-11" onClick={onClose} disabled={saving}>Cancel</Button>
            <Button type="submit" variant={terminating ? 'danger' : 'default'} className="min-h-11" disabled={saving || !valid || needsUnapproval}>
              {saving ? 'Saving…' : label}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
