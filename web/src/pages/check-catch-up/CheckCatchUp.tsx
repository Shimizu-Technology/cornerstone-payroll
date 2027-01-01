import { useLayoutEffect, useRef, useState, type ReactNode, type Ref } from 'react';
import { Link, Navigate, useSearchParams } from 'react-router';
import { ArrowLeft } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { appScroller } from '@/lib/app-scroll';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { formatCurrency, formatDate } from '@/lib/utils';
import { CatchUpHistory } from './CatchUpHistory';
import { ReviewTable, type Edit } from './ReviewTable';
import { useCatchUpCompany } from './useCatchUpCompany';
import {
  catchUps, earliest, exclusionReason, failure, initialChoice, missingDecision, paidDateWords, paymentLink, savedCheckChoice, selectable, total, validDate,
  type Confirmation, type Draft, type Receipt, type Saved,
} from './catchUps';

export default function CheckCatchUp() {
  const company = useCatchUpCompany();
  if (!company) return <Navigate to="/checks-payments" replace />;
  return <Workflow key={company.id} companyId={company.id} />;
}

const actions = 'flex flex-col gap-2 sm:flex-row sm:items-center';
const heading = 'text-lg font-bold text-neutral-950';
const hint = 'text-sm leading-6 text-neutral-600';

function Workflow({ companyId }: { companyId: number }) {
  const today = guamBusinessDate();
  const [cutoff, setCutoff] = useState(today);
  // A check saved on Payments a moment ago, already handed over: it starts picked.
  const [searchParams, setSearchParams] = useSearchParams();
  // The link names its client, so it says nothing once another one is chosen.
  const linkedCompany = searchParams.get('company');
  const savedCheckId = linkedCompany && linkedCompany !== String(companyId) ? null : Number(searchParams.get('payment')) || null;
  const [draft, setDraft] = useState<Draft>();
  const [edits, setEdits] = useState<Record<number, Edit>>({});
  const [saved, setSaved] = useState<Saved>();
  const [results, setResults] = useState<Receipt[]>([]);
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<ReturnType<typeof failure>>();

  // A failed retry can replace the error message without making the old preview usable.
  const [stale, setStale] = useState(false);
  const headingRef = useRef<HTMLHeadingElement>(null);
  const step = saved ?? draft ?? results;
  const previousStep = useRef(step);

  useLayoutEffect(() => {
    if (previousStep.current === step) return;
    previousStep.current = step;
    appScroller().scrollTop = 0;
    headingRef.current?.focus({ preventScroll: true });
  }, [step]);

  async function run(operation: () => Promise<void>) {
    if (busy) return;
    setBusy(true);
    try {
      await operation();
      setProblem(undefined);
    } catch (error) {
      const issue = failure(error);
      if (issue.action === 'rebuild') setStale(true);
      setProblem(issue);
    } finally {
      setBusy(false);
    }
  }

  function build() {
    return run(async () => {
      const preview = await catchUps.preview(companyId, cutoff);
      setStale(false);
      setDraft(preview);
      setSaved(undefined);
      setEdits(Object.fromEntries(preview.rows.filter(selectable).map(row => [
        row.id, row.id === savedCheckId ? { selected: true, choice: savedCheckChoice(row, today) } : { selected: false, choice: initialChoice(row) },
      ])));
    });
  }

  function startOver() {
    setDraft(undefined);
    setSaved(undefined);
    setEdits({});
    setProblem(undefined);
  }

  const savedFirst = (a: { id: number }, b: { id: number }) => Number(b.id === savedCheckId) - Number(a.id === savedCheckId);
  const eligible = (draft?.rows.filter(selectable) ?? []).sort(savedFirst);
  const savedCheck = draft?.rows.find(row => row.id === savedCheckId);
  const excluded = draft?.rows.filter(row => !selectable(row)) ?? [];
  const selected = eligible.filter(row => edits[row.id].selected);
  const incomplete = selected.filter(row => missingDecision(row, edits[row.id].choice, today));
  function selectAll(selected: boolean) {
    setEdits(Object.fromEntries(eligible.map(({ id }) => [id, { ...edits[id], selected }])));
  }

  const blocked = stale || !!problem?.action;
  const resultSummary = results.length ? `Recorded ${results.length} ${results.length === 1 ? 'payment' : 'payments'} as paid` : '';
  const warning = problem && (
    <div role="alert" className="space-y-2 rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-800">
      <p>{problem.message}</p>
      {problem.action === 'refresh' && <Button onClick={() => window.location.reload()}>Refresh and retry</Button>}
      {stale && problem.action !== 'refresh' && <Button loading={busy} loadingLabel="Building…" onClick={build}>Build a new preview</Button>}
    </div>
  );

  return (
    <div className="min-h-full bg-neutral-50">
      <Header title="Catch up past payments" description="Mark existing paper checks as paid after confirming they were issued. No new payment is sent."
        actions={<Link className="inline-flex min-h-11 items-center gap-2 text-sm font-semibold text-primary-800 hover:underline" to="/checks-payments">
          <ArrowLeft className="size-4" aria-hidden />Payments &amp; check register
        </Link>} />
      <div className="space-y-4 p-4 sm:p-6 lg:p-8">
        {saved ? (
          <Confirm headingRef={headingRef} saved={saved} warning={warning} blocked={blocked} busy={busy}
            back={() => { setSaved(undefined); setProblem(undefined); }}
            execute={(confirmedBy, note) => run(async () => {
              const { records } = await catchUps.execute(companyId, saved.id, confirmedBy, note);
              const payments = new Map(saved.rows.map(row => [row.id, row.before]));
              setResults(records.map(record => ({ ...record, payment: payments.get(record.non_employee_check_id)! })));
              setDraft(undefined);
              setSaved(undefined);
              setEdits({});
              if (searchParams.size) setSearchParams({}, { replace: true });
            })} />
        ) : draft ? (
          <>
            {savedCheckId && !(savedCheck && selectable(savedCheck)) && (
              <div role="alert" className="space-y-1 rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-900">
                <p className="font-semibold">The check you just saved can’t be marked paid here.</p>
                <p>{savedCheck ? exclusionReason(savedCheck) : 'It isn’t in this preview. Change the cutoff to today and build it again.'} <Link className="font-semibold underline" to={paymentLink(savedCheckId)}>Open the payment</Link></p>
              </div>
            )}
            <Card>
              <div className="space-y-2 p-4 sm:p-5">
                <h2 ref={headingRef} tabIndex={-1} className={heading}>2 of 3 · Review through {formatDate(draft.cutoff)}</h2>
                <p className={hint}>Each paid date starts as the day the check was created in Guam. Change it to the day the check was actually paid. Select only checks you can confirm.</p>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <p className="text-sm font-semibold" aria-live="polite">{selected.length} of {eligible.length} selected · {total(selected)}</p>
                  {eligible.length > 0 && <div className="flex gap-2">
                    <Button variant="secondary" disabled={busy} onClick={() => selectAll(true)}>Select all</Button>
                    <Button variant="ghost" disabled={busy} onClick={() => selectAll(false)}>Select none</Button>
                  </div>}
                </div>
                {!eligible.length && <p>{excluded.length ? 'No eligible checks. See the reasons below.' : 'No payments found through this date.'}</p>}
              </div>
              {eligible.length > 0 && <fieldset className="min-w-0" disabled={busy}>
                <ReviewTable rows={eligible} editor={{ edits, today, change: (id, edit) => setEdits({ ...edits, [id]: edit }) }} />
              </fieldset>}
              <div className="space-y-3 border-t border-neutral-200 p-4 sm:p-5">
                <div className={actions}>
                  {!!eligible.length && <Button loading={busy} loadingLabel="Saving…" disabled={blocked || !selected.length || !!incomplete.length}
                    onClick={() => run(async () => setSaved(await catchUps.save(companyId, draft.id, selected.map(row => edits[row.id].choice))))}>
                    Save selection
                  </Button>}
                  <Button variant="secondary" disabled={busy} onClick={startOver}>Change cutoff</Button>
                </div>
                {warning}
                {incomplete.length > 0 && <p className="text-sm text-danger-700">Resolve the highlighted items on {incomplete.length} selected {incomplete.length === 1 ? 'check' : 'checks'}.</p>}
              </div>
            </Card>
            {excluded.length > 0 && <Card>
              <h2 className={heading + ' p-4 sm:p-5'}>Excluded ({excluded.length})</h2>
              <ReviewTable rows={excluded} />
            </Card>}
          </>
        ) : results.length ? (
          <Button variant="secondary" onClick={() => setResults([])}>Start another catch-up</Button>
        ) : (
          <Card className="space-y-3 p-4 sm:p-5">
            <h2 ref={headingRef} tabIndex={-1} className={heading}>1 of 3 · Choose a cutoff</h2>
            {savedCheckId && <p role="status" className="rounded-xl border border-primary-200 bg-primary-50 px-4 py-3 text-sm text-primary-950">
              Your check is saved. Keep today’s date and build the preview. The check will be at the top, already selected, with the date you entered.
            </p>}
            <p className={hint}>Preview payments created on or before this date in Guam. You’ll review the checks before anything is marked paid.</p>
            <div className="flex flex-col gap-3 sm:flex-row sm:items-end">
              <Input type="date" label="Cutoff date (Guam)" value={cutoff} min={earliest} max={today} disabled={busy}
                onChange={event => setCutoff(event.target.value)}
                error={validDate(cutoff, today) ? undefined : 'Choose a date from 2000 through today in Guam.'} />
              <Button loading={busy} loadingLabel="Building…" disabled={!!problem?.action || !validDate(cutoff, today)} onClick={build}>Build preview</Button>
            </div>
            {warning}
          </Card>
        )}
        {!draft && <CatchUpHistory key={results[0]?.id ?? 'current'} companyId={companyId} results={results}
          resultsHeading={<h2 ref={headingRef} tabIndex={-1} className="text-lg font-bold text-success-800">{resultSummary}</h2>} />}
      </div>
      <div role="status" aria-label="Catch-up result" className="sr-only">{resultSummary}</div>
    </div>
  );
}

function Confirm({ headingRef, saved, busy, blocked, warning, back, execute }: {
  headingRef: Ref<HTMLHeadingElement>; saved: Saved; busy: boolean; blocked: boolean; warning: ReactNode; back: () => void;
  execute: (by: Confirmation, note: string) => void;
}) {
  const [by, setBy] = useState<Confirmation | ''>('');
  const [note, setNote] = useState('');
  return (
    <Card className="space-y-4 p-4 sm:p-5">
      <h2 ref={headingRef} tabIndex={-1} className={heading}>3 of 3 · Confirm payment</h2>
      <p className={hint}>Saved through {formatDate(saved.cutoff)} · {saved.rows.length} {saved.rows.length === 1 ? 'check' : 'checks'} · <strong>{total(saved.rows)}</strong></p>
      <ul className="divide-y divide-neutral-200 border-y border-neutral-200 text-sm">
        {saved.rows.map(({ id, before, decision, link, end_date, original_date, year_change, assumed_date }) => (
          <li key={id} className="space-y-1 py-3 [overflow-wrap:anywhere]">
            <p className="font-semibold">{before.check_number ? '#' + before.check_number : 'Payment ' + id} · {before.payable_to} · {formatCurrency(before.amount)}</p>
            <p>{paidDateWords(decision.assumed_date, assumed_date)}{original_date && ' · Original ' + formatDate(original_date)}{year_change && ' · Year changed'}</p>
            {link && end_date && <p>FIT · {link === 'new' ? 'Link to' : 'Keep link to'} payroll ending {formatDate(end_date)}</p>}
            {decision.tax_year_1099 && <p>Approved for {decision.tax_year_1099} 1099-NEC</p>}
            {decision.separate_instrument && <p>Separate check · {decision.separate_reason}</p>}
          </li>
        ))}
      </ul>
      <div className="grid gap-3 sm:grid-cols-[12rem_1fr]">
        <Select label="Who confirmed?" placeholder="Choose one" disabled={busy} value={by}
          onChange={event => setBy(event.target.value as Confirmation)}
          options={[{ value: 'client', label: 'Client' }, { value: 'staff', label: 'Staff' }]} />
        <label className="space-y-1.5 text-xs font-medium text-neutral-600">
          <span className="block">Confirmation note (required)</span>
          <Textarea value={note} disabled={busy} onChange={event => setNote(event.target.value)} placeholder="How did you verify these checks?" />
        </label>
      </div>
      <p className={hint}>This records the checks as paid. Unprinted checks will be marked issued outside the app. Reversal may be unavailable after corrections, reconciliation or payment evidence.</p>
      <div className={actions}>
        <Button loading={busy} loadingLabel="Recording…" disabled={blocked || !by || !note.trim()} onClick={() => by && execute(by, note.trim())}>Mark as paid</Button>
        <Button variant="secondary" disabled={busy || blocked} onClick={back}>Back to review</Button>
      </div>
      {warning}
    </Card>
  );
}
