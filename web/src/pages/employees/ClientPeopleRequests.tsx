import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatDate } from '@/lib/display-date';
import { formatGuamDate } from '@/lib/utils';
import { lifecycleErrorCode } from '@/services/clientEmployeeLifecycle';
import { clientEmployeeChangeRequestsApi } from '@/services/api';
import type { Employee, PeopleRequestsContext as SharedPeopleRequestsContext, PeopleWaitingRequest } from '@/types';
import { lastDaySentMessage, leavingReasons } from '@/lib/people-requests';

export type PeopleRequestsContext = SharedPeopleRequestsContext;
export type WaitingRequest = PeopleWaitingRequest;

type Kind = 'raise' | 'termination' | 'rehire';


const waitingWhat: Record<WaitingRequest['kind'], string> = {
  raise: 'a raise',
  termination: 'their last day',
  rehire: 'bringing them back',
  address: 'an address change',
  new_hire: 'their new-hire details',
  update: 'a change to their details',
};

function payUnit(employee: Employee): string {
  if (employee.employment_type === 'hourly' || (employee.employment_type === 'contractor' && employee.contractor_pay_type === 'hourly')) return 'per hour';
  if (employee.employment_type === 'salary' && employee.salary_type === 'annual') return 'per year';
  return 'per payday';
}

/** The firm's name at the start of a sentence ("your payroll team" → "Your payroll team"). */
function sentenceStart(firm: string): string {
  return firm.charAt(0).toUpperCase() + firm.slice(1);
}

function waitingRequestFrom(error: unknown): WaitingRequest | null {
  const data = error instanceof Error && 'data' in error ? (error as { data?: unknown }).data : null;
  const request = data && typeof data === 'object' && 'waiting_request' in data ? (data as { waiting_request?: unknown }).waiting_request : null;
  return request && typeof request === 'object' && 'kind' in request && 'created_at' in request ? request as WaitingRequest : null;
}

function waitingMessage(waiting: WaitingRequest, employee: Employee, firm: string): string {
  if (waiting.kind === 'termination' && waiting.requested_effective_on) {
    return lastDaySentMessage(waiting.requested_effective_on, firm);
  }
  const Firm = sentenceStart(firm);
  if (waiting.from_employee_app) {
    return `${employee.first_name} asked for an address change in the employee app on ${formatGuamDate(waiting.created_at)}. ${Firm} is checking it. You can ask for something else once it's done.`;
  }
  const when = waiting.requested_effective_on ? ` (for ${formatDate(waiting.requested_effective_on)})` : '';
  return `${waiting.requested_by_name} asked ${firm} about ${waitingWhat[waiting.kind]}${when} on ${formatGuamDate(waiting.created_at)}. ${Firm} has it now. You can ask for something else once it's done.`;
}

/**
 * "Ask for a raise", "Someone left" and "Bring someone back" for approval-first
 * companies. firmName is used as given mid-sentence and capitalized at the
 * start of one.
 */
export function ClientPeopleRequests({ employee, context, firmName, onSent }: {
  employee: Employee;
  context: PeopleRequestsContext;
  firmName: string;
  onSent: () => void;
}): ReactElement | null {
  const [open, setOpen] = useState<Kind | null>(null);
  const [sent, setSent] = useState<string | null>(null);
  // What another manager already asked, from the refusal itself, so it stays
  // on screen even if reloading the person fails.
  const [waitingFromRefusal, setWaitingFromRefusal] = useState<WaitingRequest | null>(null);
  const sentRef = useRef<HTMLDivElement>(null);
  useEffect(() => { if (sent) sentRef.current?.focus(); }, [sent]);
  if (!context.available) return null;

  const name = `${employee.first_name} ${employee.last_name}`.trim();
  // A W-9 intake or a new hire still waiting (or turned down) hasn't
  // started, so they can't leave or come back.
  const notStarted = Boolean(context.not_started || employee.w9_intake_pending || employee.portal_pending_approval);
  const working = employee.status === 'active' && !notStarted;
  const left = (employee.status === 'terminated' || employee.status === 'inactive') && !notStarted;
  // Pay set each payday goes on the payday form, not a raise.
  const variablePay = employee.employment_type === 'salary' && employee.salary_type === 'variable';
  const waiting = context.waiting_request ?? waitingFromRefusal;
  if (!working && !left && !waiting && !sent) return null;

  return (
    <Card>
      <CardHeader><CardTitle>Ask {firmName} for a change</CardTitle></CardHeader>
      <CardContent className="space-y-3">
        {sent && <div ref={sentRef} tabIndex={-1}><Alert tone="success">{sent}</Alert></div>}
        {context.own_record ? (
          <p className="text-sm text-neutral-700">This is your own record. Someone else at your company has to ask {firmName} for changes to your pay or your job.</p>
        ) : waiting ? (
          <Alert tone="info">{waitingMessage(waiting, employee, firmName)}</Alert>
        ) : (
          <>
            <p className="text-sm text-neutral-700">{sentenceStart(firmName)} makes the change and you'll see it here when it's done.</p>
            <div className="flex flex-wrap gap-2">
              {working && !variablePay && <Button type="button" variant="outline" className="min-h-11" onClick={() => setOpen('raise')}>Ask for a raise</Button>}
              {working && <Button type="button" variant="outline" className="min-h-11" onClick={() => setOpen('termination')}>Someone left</Button>}
              {left && <Button type="button" variant="outline" className="min-h-11" onClick={() => setOpen('rehire')}>Bring {employee.first_name} back</Button>}
            </div>
          </>
        )}
        {open && <RequestDialog
          kind={open}
          employee={employee}
          name={name}
          firmName={firmName}
          context={context}
          onClose={() => setOpen(null)}
          onSent={(message) => { setOpen(null); setSent(message); onSent(); }}
          onWaiting={(request) => { setWaitingFromRefusal(request); setOpen(null); onSent(); }}
        />}
      </CardContent>
    </Card>
  );
}

function RequestDialog({ kind, employee, name, firmName, context, onClose, onSent, onWaiting }: {
  kind: Kind;
  employee: Employee;
  name: string;
  firmName: string;
  context: PeopleRequestsContext;
  onClose: () => void;
  onSent: (message: string) => void;
  onWaiting: (request: WaitingRequest) => void;
}) {
  const [date, setDate] = useState(context.today);
  const [pay, setPay] = useState('');
  const [reason, setReason] = useState('');
  const [note, setNote] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [dateError, setDateError] = useState('');
  const [payError, setPayError] = useState('');

  const title = kind === 'raise' ? `Ask for a raise for ${name}` : kind === 'termination' ? `${name} left` : `Bring ${name} back`;
  const dateLabel = kind === 'raise' ? 'New pay starts' : kind === 'termination' ? 'Last day on payroll' : 'Back at work on';
  const Firm = sentenceStart(firmName);
  const future = Boolean(date) && date > context.today;
  // A raise can be approved now and start later; a leaving or return can
  // only be finished on its day.
  const futureNote = !future ? undefined : kind === 'raise'
    ? `That's after today. ${Firm} can approve it now, and the new pay starts on ${formatDate(date)}.`
    : `That's after today. ${Firm} finishes it on ${formatDate(date)}.`;
  const mainRate = kind === 'raise' ? context.main_rate : null;
  const next = kind === 'raise'
    ? `${Firm} checks the raise and puts it on payroll from that date. You'll see it on this page when it's done.`
    : kind === 'termination'
      ? `${Firm} takes ${employee.first_name} off payroll after that day and handles their last paycheck.`
      : `${Firm} puts ${employee.first_name} back on payroll from that day.`;

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (saving) return;
    const badDate = !date ? 'Enter the date.' : '';
    const badPay = kind === 'raise' && !(Number(pay) > 0) ? 'Enter the new pay as a number, like 16.50.' : '';
    setDateError(badDate);
    setPayError(badPay);
    if (badDate || badPay) return;
    setSaving(true);
    setError('');
    try {
      const response = await clientEmployeeChangeRequestsApi.ask({
        employee_id: employee.id, kind, requested_effective_on: date,
        pay_rate: kind === 'raise' ? pay : undefined,
        reason_category: kind === 'termination' && reason ? reason : undefined,
        note: note.trim() || undefined,
        expected_lifecycle_mode: context.employee_lifecycle_mode,
      });
      onSent(response.message);
    } catch (caught) {
      setSaving(false);
      const code = lifecycleErrorCode(caught);
      const waitingRequest = code === 'request_waiting' ? waitingRequestFrom(caught) : null;
      if (waitingRequest) { onWaiting(waitingRequest); return; }
      setError(caught instanceof Error ? caught.message : 'This didn\'t send. Try again.');
    }
  }

  return (
    <Dialog open onOpenChange={(value) => { if (!value && !saving) onClose(); }}>
      <DialogContent>
        <DialogHeader className="text-left">
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>This goes to {firmName}. {Firm} has it next.</DialogDescription>
        </DialogHeader>
        <form onSubmit={submit} noValidate className="mt-4 min-w-0 space-y-4">
          {kind === 'raise' && <Input
            label={`New pay (${payUnit(employee)})`}
            type="number"
            inputMode="decimal"
            min="0"
            step="0.01"
            value={pay}
            error={payError}
            helperText={mainRate ? `This changes ${employee.first_name}'s main rate (${mainRate.label}). Their other ${mainRate.other_rates === 1 ? 'rate stays' : `${mainRate.other_rates} rates stay`} the same.` : undefined}
            required
            onChange={(event) => setPay(event.target.value)}
          />}
          <Input
            label={dateLabel}
            type="date"
            value={date}
            error={dateError}
            helperText={futureNote}
            required
            onChange={(event) => setDate(event.target.value)}
          />
          {kind === 'termination' && <Select
            label="Why did they leave? (optional)"
            value={reason}
            onChange={(event) => setReason(event.target.value)}
            placeholder="Choose one, or leave blank"
            options={leavingReasons}
          />}
          <label className="block text-sm font-medium">Note for {firmName} (optional)
            <Textarea className="mt-1 min-h-20 text-base" value={note} maxLength={1000} onChange={(event) => setNote(event.target.value)} />
          </label>
          <p className="text-sm text-neutral-700"><span className="font-semibold">What happens next:</span> {next}</p>
          {error && <Alert tone="error">{error}</Alert>}
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" className="min-h-11" onClick={onClose} disabled={saving}>Cancel</Button>
            <Button type="submit" className="min-h-11" disabled={saving}>{saving ? 'Sending…' : `Send to ${firmName}`}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
