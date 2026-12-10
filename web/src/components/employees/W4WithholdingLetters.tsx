import { useEffect, useRef, useState } from 'react';
import { useFeedback, ActionFeedback } from '@/components/ui/action-feedback';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatDate } from '@/lib/display-date';
import { withholdingLettersApi, type WithholdingGrid, type WithholdingLetter, type WithholdingLetterInput } from '@/services/w4-withholding-letters';

const letterTypes = { lock_in: 'Initial lock-in', modification: 'Modification', release: 'Release' };
const amounts = {
  w4_dependent_credit: 'Step 3 credits',
  w4_step4a_other_income: 'Step 4(a) other income',
  w4_step4b_deductions: 'Step 4(b) deductions',
  additional_withholding: 'Step 4(c) extra per paycheck',
};
const currency = new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' });

const blankLetter: WithholdingLetterInput = {
  agency: 'drt', letter_type: 'lock_in', letter_date: '', received_on: '', begin_on: '',
  filing_status: 'single', reference: '', adjustments: {},
};

export function W4ComparisonGrid({ grid, candidate }: { grid: WithholdingGrid; candidate: string }) {
  return (
    <details className="mt-3">
      <summary className="cursor-pointer text-sm font-medium">Withholding comparison</summary>
      {grid.points.length === 0 ? (
        <p className="mt-2 text-sm">A comparison could not be calculated.</p>
      ) : (
        <table className="mt-2 w-full table-fixed text-right text-xs tabular-nums sm:text-sm">
          <thead className="border-b text-neutral-700">
            <tr>
              <th scope="col" className="py-2 pr-2">Taxable pay</th>
              <th scope="col" className="py-2 pr-2">{candidate}</th>
              <th scope="col" className="py-2">Agency letter</th>
            </tr>
          </thead>
          <tbody>
            {grid.points.map(([wage, current, agency]) => (
              <tr className="border-b" key={wage}>
                <th scope="row" className="break-all py-1 pr-2 font-normal">{currency.format(Number(wage))}</th>
                <td className="break-all py-1 pr-2">{currency.format(Number(current))}</td>
                <td className="break-all py-1">{currency.format(Number(agency))}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
    </details>
  );
}

export function W4WithholdingLetters({ companyId, employeeId }: { companyId: number; employeeId: number }) {
  const [history, setHistory] = useState<{ locked: boolean; letters: WithholdingLetter[] }>();
  const { notify } = useFeedback();
  const [draft, setDraft] = useState<WithholdingLetterInput>();
  const [busy, setBusy] = useState(false);
  const [loadError, setLoadError] = useState(false);
  const [saveError, setSaveError] = useState('');
  const [reload, setReload] = useState(0);
  const agencyInput = useRef<HTMLSelectElement>(null);

  useEffect(() => {
    const controller = new AbortController();
    void withholdingLettersApi.get(companyId, employeeId, controller.signal)
      .then(({ data }) => { if (!controller.signal.aborted) setHistory(data); })
      .catch(() => { if (!controller.signal.aborted) setLoadError(true); });
    return () => controller.abort();
  }, [companyId, employeeId, reload]);

  const editing = !!draft;
  const correcting = draft?.corrects_letter_id;
  useEffect(() => {
    if (editing) agencyInput.current?.focus();
  }, [editing, correcting]);

  const showDraft = (letter?: WithholdingLetter) => {
    setSaveError('');
    setDraft(letter ? { ...letter, begin_on: letter.begin_on ?? '', adjustments: letter.adjustments ?? {}, corrects_letter_id: letter.id } : blankLetter);
  };

  const save = async () => {
    if (!draft || busy) return;

    setBusy(true);
    setSaveError('');
    try {
      await withholdingLettersApi.create(companyId, employeeId, draft);
      notify({ tone: 'success', message: draft.corrects_letter_id ? 'Letter correction recorded.' : 'Withholding letter recorded.' });
      setDraft(undefined);
      setReload(value => value + 1);
    } catch (caught) {
      setSaveError(caught instanceof Error ? caught.message : 'The letter could not be recorded.');
    } finally {
      setBusy(false);
    }
  };

  const set = <Key extends keyof WithholdingLetterInput,>(key: Key, value: WithholdingLetterInput[Key]) => {
    setDraft(previous => previous && { ...previous, [key]: value });
  };

  return (
    <section aria-label="Withholding letters" className="mb-5 space-y-3 rounded-xl border p-3 sm:p-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex flex-wrap items-center gap-2">
          <h3 className="text-sm font-semibold">Withholding letters</h3>
          {history?.locked && <Badge variant="warning">Locked by tax agency</Badge>}
        </div>
        {!draft && history && <Button type="button" variant="outline" onClick={() => showDraft()}>Record withholding letter</Button>}
      </div>
      {loadError && <Alert tone="error">Withholding letters could not be loaded. <Button type="button" variant="outline" onClick={() => { setLoadError(false); setReload(value => value + 1); }}>Retry</Button></Alert>}
      {!history && !loadError && <p role="status" className="text-sm">Loading withholding letters…</p>}
      {draft && (
        <fieldset disabled={busy} className="min-w-0 space-y-3 border-t pt-3"
          onKeyDown={event => {
            if (event.key === 'Enter' && event.target instanceof HTMLInputElement) event.preventDefault();
          }}
        >
          <legend className="sr-only">{draft.corrects_letter_id ? 'Correct withholding letter' : 'Record withholding letter'}</legend>
          <div className="grid gap-3 sm:grid-cols-2">
            <label className="grid gap-1 text-sm">Agency
              <Select ref={agencyInput} value={draft.agency} onChange={event => set('agency', event.target.value as WithholdingLetterInput['agency'])}>
                <option value="drt">Guam DRT</option><option value="irs">IRS</option>
              </Select>
            </label>
            <label className="grid gap-1 text-sm">Letter type
              <Select disabled={!!draft.corrects_letter_id} value={draft.letter_type} onChange={event => set('letter_type', event.target.value as WithholdingLetterInput['letter_type'])}>
                {Object.entries(letterTypes).map(([value, label]) => <option value={value} key={value}>{label}</option>)}
              </Select>
            </label>
            <label className="grid min-w-0 gap-1 text-sm">Letter date
              <Input className="min-w-0" type="date" value={draft.letter_date} onChange={event => set('letter_date', event.target.value)} />
            </label>
            <label className="grid min-w-0 gap-1 text-sm">Date received
              <Input className="min-w-0" type="date" value={draft.received_on} onChange={event => set('received_on', event.target.value)} />
            </label>
            <label className="grid min-w-0 gap-1 text-sm">{draft.letter_type === 'modification' ? 'Begin date (if stated)' : 'Begin date on the letter'}
              <Input className="min-w-0" type="date" value={draft.begin_on} onChange={event => set('begin_on', event.target.value)} />
            </label>
            <label className="grid gap-1 text-sm">Letter reference (omit SSN)
              <Input maxLength={60} value={draft.reference} onChange={event => set('reference', event.target.value)} />
            </label>
            {!draft.corrects_letter_id && <label className="grid gap-1 text-sm">Who received the letter?
              <Select value={draft.copy_owner ?? ''} onChange={event => set('copy_owner', event.target.value as WithholdingLetterInput['copy_owner'])}>
                <option value="">Use company’s HR owner</option><option value="client">Client</option><option value="cornerstone">Cornerstone</option>
              </Select>
            </label>}
          </div>
          {draft.letter_type !== 'release' && (
            <>
              <div className="grid gap-3 sm:grid-cols-2">
                <label className="grid gap-1 text-sm">Filing status on the letter
                  <Select value={draft.filing_status} onChange={event => set('filing_status', event.target.value)}>
                    <option value="single">Single</option><option value="married">Married filing jointly</option>
                    <option value="married_separate">Married filing separately</option><option value="head_of_household">Head of household</option>
                  </Select>
                </label>
                {Object.entries(amounts).map(([key, label]) => (
                  <label className="grid gap-1 text-sm" key={key}>{label}
                    <Input inputMode="decimal" value={String(draft.adjustments[key] ?? '')} placeholder="0.00"
                      onChange={event => set('adjustments', { ...draft.adjustments, [key]: event.target.value })} />
                  </label>
                ))}
              </div>
              <label className="flex items-center gap-2 text-sm">
                <input type="checkbox" checked={draft.adjustments.w4_step2_multiple_jobs === true}
                  onChange={event => set('adjustments', { ...draft.adjustments, w4_step2_multiple_jobs: event.target.checked })} />
                Step 2 checkbox marked
              </label>
            </>
          )}
          {saveError && <ActionFeedback tone="error" message={saveError} />}
          <div className="flex flex-wrap gap-2">
            <Button type="button" onClick={() => void save()}>{busy ? 'Recording…' : 'Save letter'}</Button>
            <Button type="button" variant="outline" onClick={() => setDraft(undefined)}>Cancel</Button>
          </div>
        </fieldset>
      )}
      {history?.letters.map(letter => {
        const corrected = history.letters.some(later => later.corrects_letter_id === letter.id);
        return (
          <article key={letter.id} className="border-t pt-3 text-sm">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <h4 className="font-medium">{letter.agency.toUpperCase()} {letterTypes[letter.letter_type].toLowerCase()}</h4>
              {corrected ? <Badge variant="default">Corrected</Badge> : !draft &&
                <Button type="button" size="sm" variant="outline" onClick={() => showDraft(letter)}>Correct letter</Button>}
            </div>
            <p className="break-words text-neutral-700">{letter.reference} · Effective {formatDate(letter.effective_on)}</p>
            <p>{letter.outcome === 'current_w4_kept' ? 'Current W-4 withholds more and stays in effect.' : 'Withholding election recorded.'}</p>
            {letter.warning && <Alert tone="warning" className="mt-2">{letter.warning}</Alert>}
            {letter.comparison_grid && <W4ComparisonGrid grid={letter.comparison_grid} candidate="Current W-4" />}
          </article>
        );
      })}
    </section>
  );
}
