import { useState } from 'react';
import { UnsavedPayrollChangesGuard } from '@/components/routing/UnsavedPayrollChangesGuard';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { controlClassName } from '@/components/ui/field-styles';
import {
  reportsApi,
  type FederalDepositBasis,
  type FederalDepositDetermination,
  type FederalDepositDeterminationInput,
  type FederalDepositEvidence,
} from '@/services/api';

const blank: FederalDepositDeterminationInput = {
  basis: 'filed_941',
  basis_source: '',
  employer_started_on: '',
  form_944_line9: '',
  lookback_quarters: {},
  next_day_trigger_on: '',
  next_day_trigger_source: '',
  prior_year_trigger_on: '',
  prior_year_no_trigger: false,
  prior_year_trigger_source: '',
  prior_quarter_overrides: {},
};

const fieldClass = controlClassName('mt-1 w-full min-w-0');

function quarterLabel(key: string) {
  const [year, quarter] = key.split('_q');
  return `Q${quarter} ${year}`;
}

function EvidenceRows({ keys, entries, update }: {
  keys: string[];
  entries: Record<string, FederalDepositEvidence>;
  update: (key: string, field: keyof FederalDepositEvidence, value: string) => void;
}) {
  return keys.map((key) => (
    <fieldset key={key} className="grid min-w-0 gap-2 sm:grid-cols-[10rem_minmax(0,1fr)]">
      <legend className="mb-1 font-medium">{quarterLabel(key)}</legend>
      <label className="min-w-0 text-sm">
        Filed line 12 ($)
        <input aria-label={`${quarterLabel(key)} filed line 12`} inputMode="decimal" maxLength={13}
          className={fieldClass} value={entries[key]?.line12 ?? ''}
          onChange={(event) => update(key, 'line12', event.target.value)} />
      </label>
      <label className="min-w-0 text-sm">
        Source reference
        <input aria-label={`${quarterLabel(key)} source reference`} maxLength={500}
          className={fieldClass} value={entries[key]?.source ?? ''}
          onChange={(event) => update(key, 'source', event.target.value)} />
      </label>
    </fieldset>
  ));
}

export function FederalDepositDeterminationEditor({ year, companyId, canConfirm, onSaved }: {
  year: number;
  companyId: number;
  canConfirm: boolean;
  onSaved: () => void;
}) {
  const [draft, setDraft] = useState(blank);
  const [record, setRecord] = useState<FederalDepositDetermination | null>(null);
  const [open, setOpen] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  const lookback = draft.basis === 'form_944'
    ? [1, 2, 3, 4].map((quarter) => `${year - 2}_q${quarter}`)
    : [`${year - 2}_q3`, `${year - 2}_q4`, `${year - 1}_q1`, `${year - 1}_q2`];
  const prior = [`${year - 1}_q4`, `${year}_q1`, `${year}_q2`, `${year}_q3`];

  async function load() {
    setBusy(true);
    setError('');
    try {
      const result = await reportsApi.federalDepositDetermination(year, companyId);
      setRecord(result.determination);
      setDraft(result.determination ?? blank);
      setOpen(true);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : 'Could not load the determination.');
    } finally {
      setBusy(false);
    }
  }

  function updateEntry(group: 'lookback_quarters' | 'prior_quarter_overrides') {
    return (key: string, field: keyof FederalDepositEvidence, value: string) => {
      setDraft((current) => ({
        ...current,
        [group]: {
          ...current[group],
          [key]: { ...(current[group][key] ?? { line12: '', source: '' }), [field]: value },
        },
      }));
    };
  }

  function entriesFor(entries: FederalDepositDeterminationInput['lookback_quarters'], keys: string[]) {
    return Object.fromEntries(keys.flatMap((key) => {
      const entry = entries[key];
      return entry && (entry.line12.trim() || entry.source.trim())
        ? [[key, { line12: entry.line12.trim(), source: entry.source.trim() }]] : [];
    }));
  }

  async function save(confirm: boolean) {
    if (confirm && (!record || draft !== record)) return;
    setBusy(true);
    setError('');
    setNotice('');
    try {
      const { determination } = confirm && record
        ? await reportsApi.confirmFederalDepositDetermination(year, companyId, record.lock_version)
        : await reportsApi.saveFederalDepositDetermination(year, companyId, {
            basis: draft.basis,
            basis_source: draft.basis === 'filed_941' ? '' : (draft.basis_source ?? '').trim(),
            employer_started_on: draft.basis === 'new_employer' ? draft.employer_started_on ?? '' : '',
            form_944_line9: draft.basis === 'form_944' ? (draft.form_944_line9 ?? '').trim() : '',
            lookback_quarters: draft.basis === 'form_944' && draft.form_944_line9?.trim() ? {} : entriesFor(draft.lookback_quarters, lookback),
            prior_year_trigger_on: draft.prior_year_no_trigger ? '' : draft.prior_year_trigger_on ?? '',
            prior_year_no_trigger: draft.prior_year_no_trigger,
            prior_year_trigger_source: (draft.prior_year_trigger_source ?? '').trim(),
            next_day_trigger_on: draft.next_day_trigger_on ?? '',
            next_day_trigger_source: (draft.next_day_trigger_source ?? '').trim(),
            prior_quarter_overrides: entriesFor(draft.prior_quarter_overrides, prior),
          });
      setRecord(determination);
      setDraft(determination);
      setNotice(confirm ? 'Determination confirmed.' : 'Evidence saved for review.');
      onSaved();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : 'Could not save the determination.');
    } finally {
      setBusy(false);
    }
  }

  return (
    <Card>
      <UnsavedPayrollChangesGuard dirty={open && draft !== (record ?? blank)} blockSearchChanges
        message="You have unsaved deposit evidence. Leave without saving?" />
      <CardHeader>
        <CardTitle className="text-base">Federal deposit determination · {year}</CardTitle>
        <CardDescription>Enter the originally filed amounts and source references for this client.</CardDescription>
      </CardHeader>
      <CardContent className="space-y-4">
        {!open && <Button variant="outline" disabled={busy} onClick={load}>{busy ? 'Loading…' : 'Open deposit evidence'}</Button>}
        {open && <>
          <p className="text-sm [overflow-wrap:anywhere]">
            {record?.confirmed ? `Confirmed · ${record.schedule} · ${record.reviewed_by} · ${record.reviewed_at?.slice(0, 10)}` : 'Unconfirmed'}
          </p>
          <fieldset disabled={busy} className="grid min-w-0 gap-4">
            <label className="min-w-0 text-sm">
              Lookback basis
              <select className={fieldClass} value={draft.basis} onChange={(event) => {
                const basis = event.target.value as FederalDepositBasis;
                setDraft((current) => ({ ...current, basis }));
              }}>
                <option value="filed_941">Filed Forms 941</option>
                <option value="form_944">Form 944 lookback</option>
                <option value="new_employer">New employer</option>
              </select>
            </label>
            {draft.basis !== 'filed_941' && <label className="min-w-0 text-sm">
              Basis source reference
              <input className={fieldClass} maxLength={500} value={draft.basis_source ?? ''}
                onChange={(event) => setDraft({ ...draft, basis_source: event.target.value })} />
            </label>}
            {draft.basis === 'form_944' && <label className="min-w-0 text-sm">
              {year - 2} Form 944 line 9 ($)
              <input className={fieldClass} inputMode="decimal" maxLength={13} value={draft.form_944_line9 ?? ''}
                onChange={(event) => setDraft({ ...draft, form_944_line9: event.target.value })} />
              <span className="mt-1 block text-neutral-600">Leave blank if using all four filed Forms 941 for that calendar year.</span>
            </label>}
            {draft.basis === 'new_employer' && <label className="min-w-0 text-sm">
              Business start or acquisition date
              <input type="date" className={fieldClass} value={draft.employer_started_on ?? ''}
                onChange={(event) => setDraft({ ...draft, employer_started_on: event.target.value })} />
              <span className="mt-1 block text-neutral-600">Quarters ending before this date count as documented zeroes.</span>
            </label>}
            {!(draft.basis === 'form_944' && draft.form_944_line9) && (
              <EvidenceRows keys={lookback} entries={draft.lookback_quarters} update={updateEntry('lookback_quarters')} />
            )}
            <fieldset className="grid min-w-0 gap-2">
              <legend className="mb-1 font-medium">{year - 1} next-day deposit obligation</legend>
              <label className="min-w-0 text-sm">
                Earliest prior-year $100,000 trigger date
                <input type="date" className={fieldClass} disabled={draft.prior_year_no_trigger}
                  min={`${year - 1}-01-01`} max={`${year - 1}-12-31`} value={draft.prior_year_trigger_on ?? ''}
                  onChange={(event) => setDraft({ ...draft, prior_year_trigger_on: event.target.value })} />
              </label>
              <label className="flex items-start gap-2 text-sm">
                <input type="checkbox" checked={draft.prior_year_no_trigger}
                  onChange={(event) => setDraft({ ...draft, prior_year_no_trigger: event.target.checked, prior_year_trigger_on: '' })} />
                No next-day deposit obligation in {year - 1}
              </label>
              <label className="min-w-0 text-sm">
                Prior-year source reference
                <input className={fieldClass} maxLength={500} value={draft.prior_year_trigger_source ?? ''}
                  onChange={(event) => setDraft({ ...draft, prior_year_trigger_source: event.target.value })} />
              </label>
            </fieldset>
            <details className="rounded-md border p-3">
              <summary className="cursor-pointer font-medium">Next-day trigger and prior-quarter overrides</summary>
              <div className="mt-3 grid min-w-0 gap-3">
                <label className="min-w-0 text-sm">
                  Earliest verified $100,000 trigger date
                  <input type="date" className={fieldClass} value={draft.next_day_trigger_on ?? ''}
                    onChange={(event) => setDraft({ ...draft, next_day_trigger_on: event.target.value })} />
                </label>
                <label className="min-w-0 text-sm">
                  Trigger source reference
                  <input className={fieldClass} maxLength={500} value={draft.next_day_trigger_source ?? ''}
                    onChange={(event) => setDraft({ ...draft, next_day_trigger_source: event.target.value })} />
                </label>
                <p className="text-sm text-neutral-600">Enter a reviewed filed amount when line 16 relies on a prior quarter below $2,500.</p>
                <EvidenceRows keys={prior} entries={draft.prior_quarter_overrides} update={updateEntry('prior_quarter_overrides')} />
              </div>
            </details>
            <p className="text-sm text-neutral-600">A manager or admin who did not last edit the evidence confirms the saved schedule.</p>
            <div className="flex flex-wrap gap-2">
              <Button variant="outline" onClick={() => save(false)}>Save for review</Button>
              {canConfirm && <Button disabled={!record || draft !== record || record.confirmed}
                onClick={() => save(true)}>Confirm saved schedule</Button>}
            </div>
          </fieldset>
        </>}
        {error && <p role="alert" className="text-sm text-red-800">{error}</p>}
        {notice && !error && <p role="status" className="text-sm text-neutral-700">{notice}</p>}
      </CardContent>
    </Card>
  );
}
