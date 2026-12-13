import { useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import type {
  CertifiedPayrollClassificationRecord,
  ConformanceStatus,
  WdRateInput,
  WdRateRecord,
} from '@/services/certified-payroll';
import { conformanceStatusLabels } from './labels';

interface Props {
  /** The rate being edited; omit to add one. */
  rate?: WdRateRecord;
  /** Trades that don't have a rate on this revision yet (adding only). */
  classifications?: CertifiedPayrollClassificationRecord[];
  revisionLabel: string;
  onSubmit: (payload: WdRateInput) => Promise<void>;
  onCancel: () => void;
}

/** Add or change one trade's basic and fringe rate, with the conformance details for a trade the determination doesn't list. */
export function WdRateForm({ rate, classifications = [], revisionLabel, onSubmit, onCancel }: Props) {
  const [classificationId, setClassificationId] = useState('');
  const [basic, setBasic] = useState(rate?.basic_hourly_rate ?? '');
  const [fringe, setFringe] = useState(rate?.fringe_hourly_rate ?? '0.00');
  const [conformance, setConformance] = useState(rate?.is_conformance ?? false);
  const [status, setStatus] = useState<ConformanceStatus>(rate?.conformance_sf1444_status ?? 'none');
  const [retroactiveFrom, setRetroactiveFrom] = useState(rate?.conformance_retroactive_from ?? '');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const formLabel = rate ? `Edit rate for ${rate.classification_name} on ${revisionLabel}` : `Add rate to ${revisionLabel}`;

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setSaving(true);
    setError('');
    try {
      await onSubmit({
        ...(rate ? {} : { classification_id: Number(classificationId) }),
        basic_hourly_rate: basic.trim(),
        fringe_hourly_rate: fringe.trim() || '0',
        is_conformance: conformance,
        conformance_sf1444_status: conformance ? status : 'none',
        conformance_retroactive_from: conformance ? retroactiveFrom || null : null,
      });
    } catch (problem) {
      setError(problem instanceof Error && problem.message ? problem.message : 'The rate could not be saved.');
      setSaving(false);
    }
  }

  return (
    <form onSubmit={(event) => void submit(event)} className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4" aria-label={formLabel}>
      {error && <Alert tone="error">{error}</Alert>}
      <div className="grid gap-3 sm:grid-cols-3">
        {rate ? (
          <div className="min-w-0 [overflow-wrap:anywhere]">
            <p className="text-xs font-medium text-neutral-600">Trade</p>
            <p className="text-sm text-neutral-950">{rate.classification_name}</p>
          </div>
        ) : (
          <Select label="Trade" required value={classificationId} onChange={(event) => setClassificationId(event.target.value)}>
            <option value="" disabled>Choose a classification</option>
            {classifications.map((classification) => <option key={classification.id} value={classification.id}>{classification.name}</option>)}
          </Select>
        )}
        <Input label="Basic hourly rate" required inputMode="decimal" value={basic} onChange={(event) => setBasic(event.target.value)}
          helperText="Dollars, up to four decimal places." />
        <Input label="Fringe hourly rate" inputMode="decimal" value={fringe} onChange={(event) => setFringe(event.target.value)} />
      </div>
      <label className="flex min-h-11 items-center gap-2 text-sm text-neutral-900">
        <input type="checkbox" className="size-4" checked={conformance} onChange={(event) => setConformance(event.target.checked)} />
        This trade isn’t on the wage determination (a conformed rate)
      </label>
      {conformance && (
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="SF-1444 status" value={status} onChange={(event) => setStatus(event.target.value as ConformanceStatus)}>
            {(Object.keys(conformanceStatusLabels) as ConformanceStatus[]).map((key) => (
              <option key={key} value={key}>{conformanceStatusLabels[key]}</option>
            ))}
          </Select>
          <Input label="Retroactive from (optional)" type="date" value={retroactiveFrom} onChange={(event) => setRetroactiveFrom(event.target.value)}
            helperText="The date to pay back to if DOL approves a different rate." />
        </div>
      )}
      <div className="flex flex-wrap gap-2">
        <Button type="submit" className="min-h-11" disabled={saving || (!rate && classificationId === '')}>{saving ? 'Saving…' : 'Save rate'}</Button>
        <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={saving}>Cancel</Button>
      </div>
    </form>
  );
}
