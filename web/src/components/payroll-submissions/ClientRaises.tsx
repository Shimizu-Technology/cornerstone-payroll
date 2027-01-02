import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Link, useLocation } from 'react-router';
import { RaiseJobs } from '@/components/employees/RaiseJobs';
import { LabeledTextarea } from '@/components/payroll-submissions/LabeledTextarea';
import { useFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { formatGuam } from '@/lib/payrollSubmissionFormat';
import { raisePayText } from '@/lib/raisePay';
import { changeRequestsPath, currentAppPath, employeePath } from '@/lib/routes';
import { formatCurrency } from '@/lib/utils';
import { adminPayrollSubmissionsApi, type ClientRaise, type ClientRaises as RaisesData } from '@/services/payrollSubmissions';

const REASON_LIMIT = 1000;
const isDate = (value?: string): value is string => /^\d{4}-\d{2}-\d{2}$/.test(value || '');

/** What staff changed on one raise before deciding it. */
type Pick = { ticked?: boolean; startsOn?: string; jobs?: Record<number, boolean> };

/**
 * Every raise on the client's files, approved together or one by one before
 * importing. Each is saved on its own, so one that can't be approved stays
 * here with why and the rest go through.
 */
export function ClientRaises({ periodRef, companyId, onWaitingChange, onDecided, onUnsavedChange }: {
  periodRef: string; companyId: number;
  onWaitingChange?: (waiting: number) => void;
  /** Somebody's pay may have changed. */
  onDecided?: () => void;
  onUnsavedChange?: (unsaved: boolean) => void;
}): ReactElement {
  const { notify } = useFeedback();
  const location = useLocation();
  const [data, setData] = useState<RaisesData | null>(null);
  const [failed, setFailed] = useState(false);
  const [picks, setPicks] = useState<Record<string, Pick>>({});
  const [results, setResults] = useState<Record<string, { ok: boolean; message: string }>>({});
  const [open, setOpen] = useState<{ key: string; part: 'change' | 'decline' } | null>(null);
  const [reason, setReason] = useState('');
  const [search, setSearch] = useState('');
  const [checking, setChecking] = useState<ReadonlySet<string>>(new Set());
  const [saving, setSaving] = useState<'approve' | 'decline' | 'set_up' | null>(null);
  const headingRef = useRef<HTMLHeadingElement>(null);
  const request = useRef(0);

  const show = useCallback((next: RaisesData): void => {
    setData(next);
    onWaitingChange?.(next.waiting);
  // eslint-disable-next-line react-hooks/exhaustive-deps -- a new callback each draw must not load the list again
  }, []);
  const load = useCallback(async (startsOn: Record<number, string> = {}): Promise<boolean> => {
    const id = ++request.current;
    try {
      const next = (await adminPayrollSubmissionsApi.raises(periodRef, startsOn)).data;
      if (id !== request.current) return false;
      show(next); setFailed(false); setChecking(new Set());
      return true;
    } catch {
      if (id === request.current) setFailed(true);
      return false;
    }
  }, [periodRef, show]);
  useEffect(() => { void load(); }, [load]);

  const typedReason = open?.part === 'decline' && Boolean(reason.trim()) && Boolean(data?.rows.some(raise => raise.key === open.key && raise.state === 'waiting'));
  useEffect(() => { onUnsavedChange?.(typedReason); }, [typedReason, onUnsavedChange]);

  const pick = (key: string, change: Pick): void => setPicks(all => ({ ...all, [key]: { ...all[key], ...change } }));
  const jobIds = (raise: ClientRaise): number[] => (raise.raise_plan?.jobs || [])
    .filter(job => job.selectable && (picks[raise.key]?.jobs?.[job.id] ?? job.moves)).map(job => job.id);
  const jobProblem = (raise: ClientRaise): string | undefined => {
    const chosen = jobIds(raise);
    return raise.raise_plan?.jobs.find(job => job.refusal && chosen.includes(job.id))?.refusal || undefined;
  };
  const ready = (raise: ClientRaise): boolean => raise.state === 'waiting' && Boolean(raise.raise_plan) && !raise.refusal && !jobProblem(raise) && !checking.has(raise.key);
  // Every raise that's ready starts ticked. Less pay than now, or an amount the
  // files don't say is for a year or a payday, is left for staff to tick.
  const ticked = (raise: ClientRaise): boolean => ready(raise)
    && (picks[raise.key]?.ticked ?? !(raise.lower || raise.warnings?.some(warning => warning.code === 'amount_unclear')));

  const typedStarts = (rows: ClientRaise[], extra?: { key: string; date: string }): Record<number, string> =>
    Object.fromEntries(rows.filter(raise => raise.state === 'waiting').flatMap(raise => {
      const date = extra?.key === raise.key ? extra.date : picks[raise.key]?.startsOn;
      return isDate(date) ? [[raise.employee_id, date]] : [];
    }));

  if (!data) return <section aria-label="Raises the client asked for" className="rounded-lg border border-neutral-200 p-3 text-sm sm:p-4">
    {failed ? <div role="alert" className="space-y-2"><p>The client’s raises didn’t load.</p><Button variant="outline" onClick={() => { setFailed(false); void load(); }}>Try again</Button></div>
      : <p role="status" className="text-neutral-600">Loading the client’s raises…</p>}
  </section>;

  const query = search.trim().toLowerCase();
  const shownRows = data.rows.filter(raise => !query || raise.employee_name?.toLowerCase().includes(query));
  const chosen = data.rows.filter(ticked);
  const canDecide = data.can_decide;
  const changeStart = (raise: ClientRaise, date: string): void => {
    pick(raise.key, { startsOn: date });
    if (!isDate(date)) return;
    // What approving does depends on the date, so nothing is approved on the old one.
    setChecking(keys => new Set(keys).add(raise.key));
    void load(typedStarts(data.rows, { key: raise.key, date }));
  };
  const finish = async (next: RaisesData): Promise<void> => {
    const saved = next.results || [];
    setResults(all => ({ ...all, ...Object.fromEntries(saved.map(result => [result.key, result])) }));
    // Another date still being tried has to be worked out again.
    const starts = typedStarts(next.rows);
    if (Object.keys(starts).length) { if (!await load(starts)) show(next); } else show(next);
    if (saved.some(result => result.ok)) onDecided?.();
    if (!next.waiting) headingRef.current?.focus();
  };
  const approve = async (raises: ClientRaise[]): Promise<void> => {
    if (saving || !canDecide || !raises.length || !raises.every(ready)) return;
    setSaving('approve');
    try {
      const next = (await adminPayrollSubmissionsApi.approveRaises(periodRef, raises.map(raise => ({
        employee_id: raise.employee_id, key: raise.key, starts_on: raise.starts_on, seen_warnings: (raise.warnings || []).map(warning => warning.key),
        raise_plan_revision: raise.raise_plan?.revision, raise_job_ids: jobIds(raise),
      })))).data;
      const missed = (next.results || []).filter(result => !result.ok);
      const done = (next.results || []).length - missed.length;
      // Refused because somebody else already decided it another way.
      const decided = missed.filter(result => next.rows.some(row => row.key === result.key && row.state !== 'waiting')).length;
      const left = missed.length - decided;
      setOpen(current => raises.some(raise => raise.key === current?.key) ? null : current);
      await finish(next);
      notify({ tone: missed.length ? 'warning' : 'success', message: [done && `${done} ${done === 1 ? 'raise' : 'raises'} approved.`,
        decided && `${decided} ${decided === 1 ? 'was' : 'were'} already decided by someone else.`, left && `${left} still ${left === 1 ? 'needs' : 'need'} a look.`].filter(Boolean).join(' ') });
    } catch (err) { notify({ tone: 'error', message: err instanceof Error ? err.message : 'That did not save. Try again.' }); }
    finally { setSaving(null); }
  };
  // Somebody else may have just decided it, so show what's on record now.
  const refused = async (err: unknown): Promise<void> => {
    notify({ tone: 'error', message: err instanceof Error ? err.message : 'That did not save. Try again.' });
    await load(typedStarts(data.rows));
  };
  const setUp = async (raise: ClientRaise, done: boolean): Promise<void> => {
    if (saving) return;
    setSaving('set_up');
    try {
      const next = (await adminPayrollSubmissionsApi.setUpRaise(periodRef, { employee_id: raise.employee_id, key: raise.key, done })).data;
      setOpen(null);
      await finish(next);
      notify({ tone: 'success', message: next.results?.[0]?.message || 'Saved.' });
    } catch (err) { await refused(err); }
    finally { setSaving(null); }
  };
  const decline = async (raise: ClientRaise): Promise<void> => {
    if (saving || !reason.trim()) return;
    setSaving('decline');
    try {
      const next = (await adminPayrollSubmissionsApi.declineRaise(periodRef, { employee_id: raise.employee_id, key: raise.key, reason: reason.trim() })).data;
      setOpen(null); setReason('');
      await finish(next);
      notify({ tone: 'success', message: `${raise.employee_name}’s raise is declined.` });
    } catch (err) { await refused(err); }
    finally { setSaving(null); }
  };
  const toggle = (key: string, part: 'change' | 'decline'): void => {
    setReason('');
    setOpen(now => now?.key === key && now.part === part ? null : { key, part });
  };
  const personPath = (employeeId: number): string => employeePath(companyId, employeeId, 'pay-setup', { returnTo: currentAppPath(location.pathname, location.search) });

  return <section aria-labelledby="client-raises" className="rounded-lg border border-neutral-200">
    <div className="space-y-1 p-3 sm:p-4">
      <div className="flex flex-wrap items-baseline justify-between gap-x-3">
        <h3 id="client-raises" ref={headingRef} tabIndex={-1} className="font-semibold text-neutral-950 focus:outline-none">Raises the client asked for</h3>
        <p role="status" className="text-sm text-neutral-600">{data.waiting ? `${data.waiting} to decide` : 'All decided'}</p>
      </div>
      <p className="text-sm text-neutral-600">{!data.waiting ? 'The import uses the pay approved here.'
        : canDecide ? 'Approve or decline each one. Importing waits until they’re all decided, then uses the new pay.'
          : `${whoDecides(data.deciders)} Importing waits until they do.`}</p>
    </div>
    {canDecide && (data.rows.length > 1 || Boolean(search)) && <div className="px-3 pb-3 sm:max-w-sm sm:px-4">
      <Input label="Find a person" type="search" className="min-h-11" value={search} onChange={event => setSearch(event.target.value)} />
    </div>}
    {shownRows.length === 0 && <p role="status" className="border-t border-neutral-200 p-3 text-sm text-neutral-600 sm:px-4">No names match.</p>}
    <ul aria-label="Raises" className="divide-y divide-neutral-200 border-t border-neutral-200">
      {shownRows.map(raise => <RaiseItem key={raise.key} raise={raise} canDecide={canDecide} busy={saving !== null} checking={checking.has(raise.key)} checkFailed={failed}
        onApprove={() => void approve([raise])} ready={ready(raise)} ticked={ticked(raise)} onTick={on => pick(raise.key, { ticked: on })} result={results[raise.key]}
        jobIds={jobIds(raise)} jobProblem={jobProblem(raise)} onJob={(id, on) => pick(raise.key, { jobs: { ...picks[raise.key]?.jobs, [id]: on } })}
        startsOn={picks[raise.key]?.startsOn ?? raise.starts_on ?? raise.requested_on} onStart={date => changeStart(raise, date)}
        open={open?.key === raise.key ? open.part : null} onToggle={part => toggle(raise.key, part)}
        reason={reason} onReason={setReason} declining={saving === 'decline'} onDecline={() => void decline(raise)} onSetUp={done => void setUp(raise, done)}
        personPath={personPath(raise.employee_id)} requestsPath={changeRequestsPath(companyId)} />)}
    </ul>
    {data.removed.length > 0 && <div className="space-y-1 border-t border-neutral-200 p-3 text-sm sm:p-4">
      <h4 className="font-semibold text-neutral-950">Taken off by the client after you approved</h4>
      <p className="text-neutral-600">Their pay stays as approved. Change it on the person’s page if it’s wrong.</p>
      <ul>{data.removed.map(row => <li key={row.employee_id} className="flex flex-wrap items-center justify-between gap-x-4">
        <span className="break-words">{row.employee_name} is still paid {raisePayText(row.new_pay, row.per)}{row.starts_on ? ` from ${formatDate(row.starts_on)}` : ''}</span>
        <Link to={personPath(row.employee_id)} aria-label={`Open pay for ${row.employee_name}`} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline">Open their pay</Link>
      </li>)}</ul>
    </div>}
    {canDecide && data.waiting > 0 && !query && <div className="sticky bottom-0 rounded-b-lg border-t border-neutral-200 bg-white p-3 sm:px-4">
      <Button className="w-full sm:w-auto" aria-disabled={!chosen.length || saving !== null} loading={saving === 'approve'} loadingLabel="Approving…" disabled={!chosen.length} onClick={() => void approve(chosen)}>
        {chosen.length ? `Approve ${chosen.length} ${chosen.length === 1 ? 'raise' : 'raises'}` : 'Tick the raises to approve'}
      </Button>
    </div>}
  </section>;
}

/** "Ask Avery Lee, Blake Cruz or another admin to decide these." */
function whoDecides(deciders: RaisesData['deciders']): string {
  const people = [...(deciders?.names ?? []), ...(deciders?.names.length && deciders.more ? ['another admin'] : [])];
  if (!people.length) return 'Someone who can change employee pay has to decide these.';
  return `Ask ${people.length > 1 ? `${people.slice(0, -1).join(', ')} or ${people.at(-1)}` : people[0]} to decide these.`;
}

function RaiseItem({ raise, canDecide, busy, checking, checkFailed, ready, ticked, onTick, result, jobIds, jobProblem, onJob, startsOn, onStart, open, onToggle, reason, onReason, declining, onApprove, onDecline, onSetUp, personPath, requestsPath }: {
  raise: ClientRaise; canDecide: boolean; busy: boolean; checking: boolean; checkFailed: boolean; ready: boolean; ticked: boolean; onTick: (on: boolean) => void;
  result?: { ok: boolean; message: string };
  jobIds: number[]; jobProblem?: string; onJob: (id: number, on: boolean) => void;
  startsOn: string; onStart: (date: string) => void;
  open: 'change' | 'decline' | null; onToggle: (part: 'change' | 'decline') => void;
  reason: string; onReason: (text: string) => void; declining: boolean; onApprove: () => void; onDecline: () => void; onSetUp: (done: boolean) => void;
  personPath: string; requestsPath: string;
}): ReactElement {
  const name = raise.employee_name || 'Someone not on the employee list';
  const plan = raise.raise_plan;
  const waiting = raise.state === 'waiting';
  const refusal = raise.refusal || jobProblem;
  const needsTick = raise.lower || raise.warnings?.some(warning => warning.code === 'amount_unclear');
  const panelId = `raise-${raise.key}-panel`;
  const moving = plan?.jobs.filter(job => jobIds.includes(job.id)) || [];
  const staying = plan?.jobs.filter(job => !jobIds.includes(job.id)) || [];
  const now = plan ? `${formatCurrency(plan.main.from_cents / 100)} → ` : '';
  const link = 'inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline';
  return <li aria-label={`Raise for ${name}`} className="flex gap-3 p-3 text-sm sm:px-4">
    {/* The same width whether or not there's a box, so names line up. Nobody gets a box when this person can't decide. */}
    {waiting && canDecide
      ? <label className="flex size-11 shrink-0 cursor-pointer items-center justify-center"><input type="checkbox" className="h-5 w-5" checked={ticked} disabled={!ready} aria-disabled={busy}
      aria-label={`Approve the raise for ${name}`} onChange={event => { if (!busy) onTick(event.target.checked); }} /></label>
      : canDecide && <span className="flex size-11 shrink-0 items-center justify-center" />}
    <div className="min-w-0 flex-1 space-y-1">
      <div className="flex min-h-11 flex-col justify-center sm:flex-row sm:items-center sm:justify-between sm:gap-4">
        <p className="min-w-0 break-words font-medium text-neutral-950">{name}</p>
        <p className="break-words tabular-nums text-neutral-900">{now}<span className="font-semibold">{raisePayText(raise.new_pay, raise.per)}</span></p>
      </div>
      {waiting ? <>
        {plan && <p className="text-neutral-700">Starts {formatDate(raise.starts_on || raise.requested_on)}{raise.starts_on && raise.starts_on !== raise.requested_on ? `. The client asked for ${formatDate(raise.requested_on)}.` : ''}</p>}
        {moving.length > 0 && <p className="break-words text-neutral-700">Also goes up: {moving.map(job => `${job.label} (${formatCurrency(job.from_cents / 100)} now)`).join(', ')}</p>}
        {staying.length > 0 && <p className="break-words text-neutral-700">Stays the same: {staying.map(job => `${job.label} (${formatCurrency(job.from_cents / 100)})`).join(', ')}</p>}
        {raise.note && <p className="break-words text-neutral-700">Their note: {raise.note}</p>}
        {raise.approved_before && <p className="break-words text-warning-900">You approved {raisePayText(raise.approved_before.new_pay, raise.per)}{raise.approved_before.starts_on ? ` from ${formatDate(raise.approved_before.starts_on)}` : ''} before. The client now asks for {raisePayText(raise.new_pay, raise.per)}.</p>}
        {raise.lower && !refusal && <p className="font-medium text-warning-900">This is less than they’re paid now. Tick it only if that’s right.</p>}
        {!refusal && raise.warnings?.map(warning => <p key={warning.key} className="break-words text-warning-900">{warning.message}</p>)}
        {refusal && <p className="break-words font-medium text-danger-800">Needs a look: {refusal}</p>}
        {checking && <p role="status" className="text-neutral-600">{checkFailed ? 'That date couldn’t be checked. Choose it again.' : 'Checking that date…'}</p>}
        {result && !result.ok && result.message !== refusal && <p role="alert" className="break-words font-medium text-danger-800">Not approved: {result.message}</p>}
        {canDecide && <div className="flex flex-wrap items-center gap-x-5">
          <Button type="button" variant="outline" className="min-h-11" aria-label={`Approve only the raise for ${name}`}
            disabled={busy || !ready || (needsTick && !ticked)} onClick={onApprove}>Approve this raise</Button>
          {plan && <button type="button" className={link} disabled={busy} aria-expanded={open === 'change'} aria-controls={panelId} aria-label={`Change the start date${plan.jobs.length ? ' or jobs' : ''} for ${name}`} onClick={() => onToggle('change')}>Change date{plan.jobs.length ? ' or jobs' : ''}</button>}
          <button type="button" className={link} disabled={busy} aria-expanded={open === 'decline'} aria-controls={panelId} aria-label={`Decline the raise for ${name}`} onClick={() => onToggle('decline')}>Decline</button>
          {raise.can_mark_set_up && <button type="button" className={link} aria-disabled={busy} aria-label={`Mark the raise for ${name} as already set up on their page`} onClick={() => onSetUp(true)}>Already set up on their page</button>}
          {raise.other_change ? <Link to={requestsPath} className={link}>Open Change requests</Link>
            : (refusal || raise.approved_before) && <Link to={personPath} aria-label={`Open pay for ${name}`} className={link}>Open their pay</Link>}
        </div>}
        {open && <div id={panelId} className="space-y-3 pb-2">
          {open === 'change' && plan ? <>
            <div className="sm:w-56"><Input label="Raise starts" type="date" value={startsOn} onChange={event => { if (!busy) onStart(event.target.value); }} /></div>
            {plan.jobs.length > 0 && <RaiseJobs plan={plan} selectedIds={jobIds} disabled={busy || checking} onSelect={onJob} />}
          </> : <>
            <LabeledTextarea label={`Why is ${name}’s raise declined? The client reads this.`} rows={3} maxLength={REASON_LIMIT} value={reason} onChange={event => onReason(event.target.value)} />
            <p className="text-neutral-700">Their pay stays as it is. If you agree on it later, change it on their page, or the client can ask again with a different amount or start date.</p>
            <Button variant="outline" disabled={!reason.trim() || busy} loading={declining} loadingLabel="Declining…" onClick={onDecline}>Decline this raise</Button>
          </>}
        </div>}
      </> : <p className="break-words text-neutral-700">
        {raise.state === 'approved' && <span className="font-medium text-success-800">Approved{raise.starts_on ? `, starting ${formatDate(raise.starts_on)}` : ''}{raise.decided_by ? ` · ${raise.decided_by}` : ''}</span>}
        {raise.state === 'declined' && <><span className="font-medium text-neutral-900">Declined{raise.decided_by ? ` · ${raise.decided_by}` : ''}</span>{raise.reason ? `: ${raise.reason}` : ''}</>}
        {raise.state === 'set_up' && <span className="font-medium text-success-800">Set up on their page{raise.decided_by ? ` · ${raise.decided_by}` : ''}{raise.decided_at ? ` · ${formatGuam(raise.decided_at)}` : ''}</span>}
        {raise.state === 'already_paid' &&'Already paid this, so there’s nothing to approve.'}
        {raise.state === 'gone' && 'Not on this company’s employee list now. Check with the client.'}
      </p>}
      {raise.state === 'set_up' && canDecide && <button type="button" className={link} aria-disabled={busy} aria-label={`Put the raise for ${name} back on the list to decide`} onClick={() => onSetUp(false)}>Not done? Put it back to decide</button>}
      {!waiting && Boolean(raise.jobs && raise.jobs.length > 1) && <p className="break-words text-neutral-700">{raise.jobs!.map(job => `${job.label} ${formatCurrency(job.from_cents / 100)} → ${formatCurrency(job.to_cents / 100)}`).join(', ')}</p>}
      {result?.ok && !waiting && /paycheck/.test(result.message) && <p className="break-words text-neutral-700">{result.message.replace(/^.*?\. (?=Their paycheck)/, '')}</p>}
    </div>
  </li>;
}
