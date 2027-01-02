import { useState } from 'react';
import { useRunWithFeedback } from '@/components/ui/run-with-feedback';
import api, { payPeriodsApi } from '@/services/api';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { BusyStatus } from '@/components/ui/busy-status';
import { formatCurrency } from '@/lib/utils';
import type { AddBackResult, ExpectedEntries, PayPeriod } from '@/types';
import { AddBackNotice } from './AddBackNotice';
import { addBackSummary } from './addBackText';
import type { AddBackNoticeState } from './usePayRunController';

const USUAL_PAY_HINT = '“Add their usual pay” works this payroll out again. Hours and rates already entered stay as they are.';

export function ExpectedEntriesPanel({ payPeriod, disabled, onSaved, onEnterPay, onCalculate, onRestore, onUnapprove, addBackNotice = null }: {
  onUnapprove: () => void | Promise<void>;
  onRestore: (employeeId: number) => Promise<AddBackResult | undefined | void>;
  addBackNotice?: AddBackNoticeState | null;
  payPeriod: PayPeriod; disabled: boolean; onSaved: () => Promise<unknown>; onEnterPay: (id: number) => void; onCalculate: (field: ExpectedEntries['fields'][number], value: number) => Promise<unknown>;
}) {
  const [values, setValues] = useState<Record<number, string>>({});
  const [notes, setNotes] = useState<Record<string, string>>({});
  const [pending, setPending] = useState<{ key: string; message: string } | null>(null);
  const busy = pending !== null;
  const [error, setError] = useState('');
  const run = useRunWithFeedback();
  const data = payPeriod.expected_entries;
  const approved = payPeriod.status === 'approved';
  // Saved add-backs come from the server and survive a refresh; the one just
  // made here shows too if the reload after it failed.
  const saved = data?.added_back || [];
  const fresh = addBackNotice?.source === 'expected_entries' && !saved.some(entry => entry.employee_id === addBackNotice.result.employee_id)
    ? [{ ...addBackNotice.result, hours_entered: addBackNotice.hoursEntered, no_hours: false }] : [];
  const notices = [...saved, ...fresh];
  if (!data || payPeriod.correction_status === 'voided' || !['draft', 'calculated', 'approved'].includes(payPeriod.status) || (!data.fields.length && !data.missing_regulars.length && !notices.length)) return null;
  const act = async (key: string, message: string, action: () => Promise<unknown>, reload = true, success?: string) => {
    setPending({ key, message }); setError('');
    // Validation stays beside the field; the outcome of the save is a toast.
    await run(action, { success: success ?? null, error: 'Could not save entry', refresh: reload ? () => onSaved() : undefined });
    setPending(null);
  };
  // The standard calculation, for everyone already in the run plus this
  // person, at their salary on the period's end date. The server decides who
  // may have it; a person-level error leaves them missing and says why.
  const addUsualPay = (row: ExpectedEntries['missing_regulars'][number]) => void act('usual:' + row.employee_id,
    'Adding usual pay and calculating payroll… This can take a few seconds.', async () => {
      const response = await payPeriodsApi.addUsualPay(payPeriod.id, [row.employee_id]);
      const failed = response.results.errors.map(failure => `${failure.name || row.label}: ${failure.error}`);
      // Others in the run may have been recalculated: show that before the error.
      if (failed.length) { await onSaved().catch(() => undefined); throw new Error(failed.join(' ')); }
    }, true, `Added ${row.label}'s usual pay and recalculated.`);
  const restore = (employeeId: number) => void act('restore:' + employeeId, 'Adding employee back to this run…', () => onRestore(employeeId), false);
  const resolve = (employee_id: number, payroll_standing_change_id?: number, undo = false) => {
    const body = { employee_id, payroll_standing_change_id, note: notes[payroll_standing_change_id ? 'f' + payroll_standing_change_id : 'e' + employee_id] || '' };
    void act('resolve:' + (payroll_standing_change_id ? 'f' + payroll_standing_change_id : 'e' + employee_id), undo ? 'Undoing this entry…' : 'Saving this entry…', () => undo ? api.delete('/admin/pay_periods/' + payPeriod.id + '/entry_resolutions', { data: body }) : api.post('/admin/pay_periods/' + payPeriod.id + '/entry_resolutions', body), true, undo ? 'Entry reopened for this run.' : 'Entry saved for this run.');
  };
  const fill = (field: ExpectedEntries['fields'][number]) => {
    const value = Number(values[field.id]);
    if (!Number.isFinite(value) || value <= 0) { setError('Enter a value greater than zero'); return; }
    void act('calculate:' + field.id, 'Saving and calculating payroll… This can take a few seconds.', () => onCalculate(field, value), false);
  };
  // Show what came back next to where the worker's hours go, when they have a row.
  const noticeRow = (employeeId: number) => {
    const field = data.fields.find(entry => entry.employee_id === employeeId);
    if (field) return 'f' + field.id;
    return data.missing_regulars.some(row => row.employee_id === employeeId) ? 'e' + employeeId : null;
  };
  const noticesFor = (row: string) => notices.filter(notice => noticeRow(notice.employee_id) === row)
    .map(notice => <AddBackNotice key={'n' + notice.employee_id} result={notice} hoursEntered={notice.hours_entered} noHours={notice.no_hours} />);
  const waiting = data.missing_regulars.filter(row => !row.resolved);
  // One blue button: the first entry still missing.
  const firstField = data.fields.find(field => field.status === 'missing' && (field.required || field.waiting_label))?.id;
  const firstPerson = firstField === undefined ? waiting.find(row => !row.excluded && (row.usual_pay || row.can_enter_pay !== false))?.employee_id : undefined;
  const fromClientFiles = payPeriod.client_files?.status === 'imported';
  const announcement = addBackNotice?.source === 'expected_entries' ? addBackSummary(addBackNotice.result, addBackNotice.hoursEntered) : '';
  return <section id="expected-payroll-entries" tabIndex={-1} aria-labelledby="expected-payroll-entries-title" className="space-y-3 [&_button]:max-w-full [&_button]:whitespace-normal rounded-xl border border-neutral-200 bg-white p-4">
    <h2 id="expected-payroll-entries-title" className="font-semibold">{data.outstanding.length ? 'Hours and pay still missing' : 'Expected hours and pay'}</h2>
    {waiting.length > 0 && data.people && <div className="rounded-lg border border-warning-300 bg-warning-50 p-3 text-sm text-warning-950" data-testid="people-in-run">
      <p className="font-semibold">{data.people.in_run} of {data.people.expected} people have pay in this payroll.</p>
      <p className="mt-1 break-words">{fromClientFiles ? 'Not in the files: ' : 'Not in this payroll yet: '}{waiting.map(row => row.label + (row.salaried ? ' (salaried)' : '')).join(', ')}.</p>
      {!!data.people.owed?.length && <p className="mt-1 break-words">Still to enter: {data.people.owed.join(', ')}.</p>}
      {!!data.people.no_hours_or_pay?.length && <p className="mt-1 break-words">Added, with no hours or pay: {data.people.no_hours_or_pay.join(', ')}.</p>}
    </div>}
    <p className="text-sm text-neutral-600">{data.outstanding.length ? `Settle ${data.outstanding.length === 1 ? 'this' : `all ${data.outstanding.length} of these`} before ${approved ? 'you commit' : 'you approve'}.` : 'Nothing is missing.'}</p>
    {approved && (data.outstanding.length > 0 || data.fields.some(field => field.status === 'missing') || data.missing_regulars.some(row => !row.resolved)) && <div className="flex flex-wrap items-center gap-2 text-sm text-neutral-600"><p>To enter pay, unapprove first.</p><Button variant="outline" disabled={disabled || busy} onClick={() => void onUnapprove()}>Unapprove to enter pay</Button></div>}
    {/* Stays mounted so the add-back result is announced when it arrives. */}
    <p aria-live="polite" aria-atomic="true" className="sr-only" data-testid="add-back-announcement">{announcement}</p>
    {notices.filter(notice => !noticeRow(notice.employee_id)).map(notice => <AddBackNotice key={'n' + notice.employee_id} result={notice} hoursEntered={notice.hours_entered} noHours={notice.no_hours} />)}
    {error && <p role="alert" className="text-danger-700">{error}</p>}
    {data.fields.map(field => <div key={field.id} className="space-y-2 border-t border-neutral-200 pt-3">
      <p className="font-medium">{field.label} · {field.status === 'filled' ? 'Filled: ' + (field.kind === 'owner_pay' ? formatCurrency(Number(field.value)) : field.value + ' h') : field.status === 'excluded' ? 'Excluded this period' : field.status === 'none' ? 'None this period' : field.waiting_label ? 'Still to come from the client' : 'Missing'}{!field.required && !field.waiting_label && ' (optional)'}</p>
      {field.source_revision && <p className="text-sm text-neutral-600">From client: revision {field.source_revision}</p>}
      {field.waiting_label && <p className="text-sm text-neutral-700">{field.status === 'missing' ? 'The client said they’ll send this later. Enter it here if they told you another way, or say why there’s none.' : field.status === 'filled' ? 'The client said they’d send this later and hasn’t yet. Check that what’s entered is right.' : 'The client had said they’d send this later.'}</p>}
      {field.help_text && <p className="text-sm">{field.help_text}</p>}
      {field.availability_error && <p role="alert" className="text-sm text-danger-700">Needs attention in Settings: {field.availability_error}</p>}
      {field.note && <p className="text-sm">{field.note}</p>}
      {field.inline_save_error && <p role="alert" className="text-sm text-danger-700">{field.inline_save_error}</p>}
      {noticesFor('f' + field.id)}
      {field.status === 'excluded' && !approved && <Button variant="outline" disabled={disabled || busy} loading={pending?.key === 'restore:' + field.employee_id} loadingLabel="Adding back…" onClick={() => restore(field.employee_id)}>Add back to this run</Button>}
      {field.status === 'missing' && <div className="flex flex-col gap-3 sm:flex-row sm:flex-wrap sm:items-center">
        {!approved && <div className="flex min-w-0 flex-wrap items-center gap-2 [&>div]:min-w-0 [&>div]:flex-1 sm:flex-1 sm:basis-80"><Input aria-label={(field.kind === 'owner_pay' ? 'Amount: ' : 'Hours: ') + field.label} placeholder={field.kind === 'owner_pay' ? 'Amount ($)' : 'Hours'} type="number" min="0.01" step="0.01" value={values[field.id] || ''} onChange={event => setValues({ ...values, [field.id]: event.target.value })} disabled={disabled || busy || !!field.availability_error || !!field.inline_save_error} />
        <Button variant={field.id === firstField ? 'primary' : 'outline'} disabled={disabled || busy || !!field.availability_error || !!field.inline_save_error} loading={pending?.key === 'calculate:' + field.id} loadingLabel="Saving and calculating…" onClick={() => fill(field)}>Save and calculate</Button></div>}
        {field.allow_none && <div className="flex min-w-0 flex-wrap items-center gap-2 [&>div]:min-w-0 [&>div]:flex-1 sm:flex-1 sm:basis-80"><Input aria-label={field.waiting_label ? 'Why there’s none for ' + field.label : 'Note for ' + field.label + ' (optional)'} aria-required={field.waiting_label ? true : undefined} placeholder={field.waiting_label ? 'Why there’s none' : 'Note (optional)'} maxLength={500} value={notes['f' + field.id] || ''} onChange={event => setNotes({ ...notes, ['f' + field.id]: event.target.value })} /><Button variant="outline" disabled={disabled || busy} loading={pending?.key === 'resolve:f' + field.id} loadingLabel="Saving…" onClick={() => {
          if (field.waiting_label && !notes['f' + field.id]?.trim()) { setError(`The client said they’ll send this later. Write why there’s none for ${field.label} first.`); return; }
          resolve(field.employee_id, field.id);
        }}>None this period</Button></div>}
      </div>}
      {field.status === 'none' && <Button variant="outline" disabled={disabled || busy} loading={pending?.key === 'resolve:f' + field.id} loadingLabel="Undoing…" onClick={() => resolve(field.employee_id, field.id, true)}>Undo none for {field.label}</Button>}
    </div>)}
    {!!data.missing_regulars.length && <h3 className="font-semibold">Not in this payroll</h3>}
    {/* Said before the click: the button recalculates the run. */}
    {!approved && data.missing_regulars.some(row => row.usual_pay && !row.resolved && !row.excluded) && <p className="text-sm text-neutral-700">{USUAL_PAY_HINT}</p>}
    {data.missing_regulars.map(row => <div key={row.employee_id} className="flex flex-col gap-3 border-t border-neutral-200 pt-3 sm:flex-row sm:flex-wrap sm:items-center">
      {/* Someone added back with import amounts is paid; staff confirm no hours, not "not paid". */}
      <div className="min-w-0 break-words sm:flex-1 sm:basis-48"><p className="font-medium">{row.label}{row.salaried ? ' (salaried)' : ''} · {row.resolved ? (row.awaiting_hours && !row.excluded ? 'No hours this period' : 'Not paid this time') : 'Missing'}</p>
      {row.note && <p className="mt-1 text-sm text-neutral-600">{row.note}</p>}
      {row.pay_note && <p className="mt-1 text-sm text-warning-800">{row.pay_note}</p>}</div>
      {notices.some(notice => notice.employee_id === row.employee_id) && noticeRow(row.employee_id) === 'e' + row.employee_id && <div className="basis-full">{noticesFor('e' + row.employee_id)}</div>}
      {row.excluded ? (approved ? null : <Button variant="outline" disabled={disabled || busy} loading={pending?.key === 'restore:' + row.employee_id} loadingLabel="Adding back…" onClick={() => restore(row.employee_id)}>Add back to this run</Button>) : row.resolved ? <Button variant="outline" disabled={disabled || busy} loading={pending?.key === 'resolve:e' + row.employee_id} loadingLabel="Undoing…" onClick={() => resolve(row.employee_id, undefined, true)}>{row.awaiting_hours ? 'Undo no hours for ' : 'Undo not paid for '}{row.label}</Button> : <>
        {!approved && (row.usual_pay
          ? <Button variant={row.employee_id === firstPerson ? 'primary' : 'outline'} disabled={disabled || busy} loading={pending?.key === 'usual:' + row.employee_id} loadingLabel="Adding usual pay…" aria-label={'Add their usual pay: ' + row.label} onClick={() => addUsualPay(row)}>Add their usual pay</Button>
          : row.can_enter_pay !== false && <Button variant={row.employee_id === firstPerson ? 'primary' : 'outline'} disabled={disabled || busy} aria-label={'Enter pay: ' + row.label} onClick={() => onEnterPay(row.employee_id)}>Enter pay</Button>)}
        <div className="flex min-w-0 flex-wrap items-center gap-2 [&>div]:min-w-0 [&>div]:flex-1 sm:flex-1 sm:basis-80"><Input aria-label={'Note for ' + row.label + ' (optional)'} placeholder="Note (optional)" maxLength={500} value={notes['e' + row.employee_id] || ''} onChange={event => setNotes({ ...notes, ['e' + row.employee_id]: event.target.value })} />
        <Button variant="outline" disabled={disabled || busy} loading={pending?.key === 'resolve:e' + row.employee_id} loadingLabel="Saving…" aria-label={row.awaiting_hours ? undefined : 'Not paid this time: ' + row.label} onClick={() => resolve(row.employee_id)}>{row.awaiting_hours ? 'No hours this period' : 'Not paid this time'}</Button></div>
      </>}
    </div>)}
    <BusyStatus busy={busy} reserveMessage="Saving and calculating payroll… This can take a few seconds.">{pending?.message || 'Saving this entry…'}</BusyStatus>
  </section>;
}
