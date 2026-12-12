import { useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import type {
  WageDeterminationInput,
  WageDeterminationRecord,
  WdChangeReason,
  WdConstructionType,
} from '@/services/certified-payroll';
import { wdChangeReasonLabels, wdConstructionTypeLabels } from './labels';

interface Props {
  /** The revision being edited; omit to add one. */
  wageDetermination?: WageDeterminationRecord;
  /** Added revisions end the open-ended one before them, so say so. */
  hasEarlierOpenRevision?: boolean;
  submitLabel: string;
  onSubmit: (payload: WageDeterminationInput) => Promise<void>;
  onCancel: () => void;
}

/** Add or correct one wage determination revision (a modification with its own effective date). */
export function WageDeterminationForm({ wageDetermination, hasEarlierOpenRevision = false, submitLabel, onSubmit, onCancel }: Props) {
  const [wdNumber, setWdNumber] = useState(wageDetermination?.wd_number ?? '');
  const [modification, setModification] = useState(wageDetermination?.modification_number ?? '');
  const [effectiveOn, setEffectiveOn] = useState(wageDetermination?.effective_on ?? '');
  const [endsOn, setEndsOn] = useState(wageDetermination?.ends_on ?? '');
  const [reason, setReason] = useState<WdChangeReason>(wageDetermination?.change_reason ?? 'initial_award');
  const [construction, setConstruction] = useState<WdConstructionType | ''>(wageDetermination?.construction_type ?? '');
  const [sourceUrl, setSourceUrl] = useState(wageDetermination?.source_url ?? '');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const formLabel = wageDetermination ? `Edit ${wageDetermination.label}` : 'Add wage determination revision';

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setSaving(true);
    setError('');
    try {
      await onSubmit({
        wd_number: wdNumber.trim(),
        modification_number: modification.trim(),
        effective_on: effectiveOn,
        ends_on: endsOn || null,
        change_reason: reason,
        construction_type: construction || null,
        source_url: sourceUrl.trim() || null,
      });
    } catch (problem) {
      setError(problem instanceof Error && problem.message ? problem.message : 'The revision could not be saved.');
      setSaving(false);
    }
  }

  return (
    <form onSubmit={(event) => void submit(event)} className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4" aria-label={formLabel}>
      {error && <Alert tone="error">{error}</Alert>}
      <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
        <Input label="Wage determination number" required maxLength={80} value={wdNumber} onChange={(event) => setWdNumber(event.target.value)}
          helperText="For example GU20260002 or 2015-5693." />
        <Input label="Modification" required maxLength={40} value={modification} onChange={(event) => setModification(event.target.value)}
          helperText="For example 0, 1, or Rev 27." />
        <Input label="Takes effect on" type="date" required value={effectiveOn} onChange={(event) => setEffectiveOn(event.target.value)} />
        <Input label="Ends on (optional)" type="date" value={endsOn} onChange={(event) => setEndsOn(event.target.value)}
          helperText={wageDetermination
            ? 'Leave blank to run to the end of the regime layer.'
            : hasEarlierOpenRevision
              ? 'Leave blank to run to the end of the regime layer. The earlier revision with no end date ends the day before this one starts.'
              : 'Leave blank to run to the end of the regime layer.'} />
        <Select label="Why it changed" value={reason} onChange={(event) => setReason(event.target.value as WdChangeReason)}>
          {(Object.keys(wdChangeReasonLabels) as WdChangeReason[]).map((key) => <option key={key} value={key}>{wdChangeReasonLabels[key]}</option>)}
        </Select>
        <Select label="Construction type (optional)" value={construction} onChange={(event) => setConstruction(event.target.value as WdConstructionType | '')}>
          <option value="">Not stated</option>
          {(Object.keys(wdConstructionTypeLabels) as WdConstructionType[]).map((key) => <option key={key} value={key}>{wdConstructionTypeLabels[key]}</option>)}
        </Select>
        <Input label="Published at (optional web address)" type="url" maxLength={500} value={sourceUrl} onChange={(event) => setSourceUrl(event.target.value)}
          helperText="Where the determination was published, such as its SAM.gov page." />
      </div>
      <div className="flex flex-wrap gap-2">
        <Button type="submit" className="min-h-11" disabled={saving}>{saving ? 'Saving…' : submitLabel}</Button>
        <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={saving}>Cancel</Button>
      </div>
    </form>
  );
}
