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
import type { Employee } from '@/types';
import { leavingReasons } from '@/lib/people-requests';

/** What the person's page gets from the server (Client::EmployeesController#people_requests_context). */
export interface PeopleRequestsContext {
  available: boolean;
  own_record: boolean;
  today: string;
  employee_lifecycle_mode?: string;
  waiting_request?: WaitingRequest | null;
}

export interface WaitingRequest {
  id: number;
  kind: 'raise' | 'termination' | 'rehire' | 'address' | 'new_hire' | 'update';
  from_employee_app: boolean;
  requested_by_name: string;
  created_at: string;
  requested_effective_on?: string | null;
}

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

function waitingMessage(waiting: WaitingRequest, employee: Employee, firm: string): string {
  if (waiting.from_employee_app) {
    return `${employee.first_name} asked for an address change in the employee app on ${formatGuamDate(waiting.created_at)}. ${firm} is checking it. You can ask for something else once it's done.`;
  }
  const when = waiting.requested_effective_on ? ` (for ${formatDate(waiting.requested_effective_on)})` : '';
  return `${waiting.requested_by_name} asked ${firm} about ${waitingWhat[waiting.kind]}${when} on ${formatGuamDate(waiting.created_at)}. ${firm} has it now. You can ask for something else once it's done.`;
}

/** "Ask for a raise", "Someone left" and "Bring someone back" for approval-first companies. */
export function ClientPeopleRequests({ employee, context, firmName, onSent }: {
  employee: Employee;
  context: PeopleRequestsContext;
  firmName: string;
  onSent: () => void;
}): ReactElement | null {
  const [open, setOpen] = useState<Kind | null>(null);
  const [sent, setSent] = useState<string | null>(null);
  const sentRef = useRef<HTMLDivElement>(null);
  useEffect(() => { if (sent) sentRef.current?.focus(); }, [sent]);
  if (!context.available) return null;

  const name = `${employee.first_name} ${employee.last_name}`.trim();
  const working = employee.status === 'active' && !employee.portal_pending_approval;
  const left = employee.status === 'terminated' || employee.status === 'inactive';
  const waiting = context.waiting_request;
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
            <p className="text-sm text-neutral-700">{firmName} makes the change and you'll see it here when it's done.</p>
            <div className="flex flex-wrap gap-2">
              {working && <Button type="button" variant="outline" className="min-h-11" onClick={() => setOpen('raise')}>Ask for a raise</Button>}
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
          onWaiting={() => { setOpen(null); onSent(); }}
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
  onWaiting: () => void;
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
  const future = Boolean(date) && date > context.today;
  const next = kind === 'raise'
    ? `${firmName} checks the raise and puts it on payroll from that date. You'll see it on this page when it's done.`
    : kind === 'termination'
      ? `${firmName} takes ${employee.first_name} off payroll after that day and handles their last paycheck.`
      : `${firmName} puts ${employee.first_name} back on payroll from that day.`;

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
      if (code === 'request_waiting') { onWaiting(); return; }
      setError(caught instanceof Error ? caught.message : 'This didn\'t send. Try again.');
    }
  }

  return (
    <Dialog open onOpenChange={(value) => { if (!value && !saving) onClose(); }}>
      <DialogContent>
        <DialogHeader className="text-left">
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>This goes to {firmName}. {firmName} has it next.</DialogDescription>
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
            required
            onChange={(event) => setPay(event.target.value)}
          />}
          <Input
            label={dateLabel}
            type="date"
            value={date}
            error={dateError}
            helperText={future ? `That's after today. ${firmName} finishes it on ${formatDate(date)}.` : undefined}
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
