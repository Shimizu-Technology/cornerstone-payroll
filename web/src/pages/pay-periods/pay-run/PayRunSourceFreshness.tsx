import { useCallback, useEffect, useId, useState, type FormEvent } from 'react';
import { AlertTriangle, CheckCircle2, Clock } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { apiErrorCode } from '@/lib/api-error-code';
import { formatDate } from '@/lib/utils';
import { payPeriodsApi } from '@/services/api';
import type { PayPeriod, PayrollSourceChange, PayrollSourceFreshness } from '@/types';

type Props = {
  payPeriod: Pick<PayPeriod, 'id' | 'company_id' | 'status' | 'updated_at'>;
  // Approving a late-correction plan needs admin authority on a writable client.
  canApprovePlan: boolean;
  placement: 'work' | 'release';
  onChanged?: () => void;
};

const CHANGE_WORDS: Record<PayrollSourceChange['change'], string> = { added: 'added', changed: 'changed', removed: 'removed' };

function describeChange(change: PayrollSourceChange) {
  const who = change.employee_name ?? 'A worker';
  const when = change.work_date ? formatDate(change.work_date) : 'an unknown day';
  return `${who} · ${when} · ${change.label} ${CHANGE_WORDS[change.change]}`;
}

export function PayRunSourceFreshness({ payPeriod, canApprovePlan, placement, onChanged }: Props) {
  const [freshness, setFreshness] = useState<PayrollSourceFreshness | null>(null);
  const [loadError, setLoadError] = useState('');

  const load = useCallback(async () => {
    try {
      const response = await payPeriodsApi.sourceFreshness(payPeriod.id, payPeriod.company_id ?? undefined);
      setFreshness(response.source_freshness);
      setLoadError('');
    } catch (err) {
      setLoadError(err instanceof Error ? err.message : 'Could not check time changes for this payroll.');
    }
  }, [payPeriod.id, payPeriod.company_id]);

  useEffect(() => {
    void load();
  }, [load, payPeriod.status, payPeriod.updated_at]);

  if (loadError) {
    return <p role="alert" className="rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-800">{loadError}</p>;
  }
  if (!freshness?.applies) return null;

  const awaiting = freshness.accepted_corrections_awaiting_delivery ?? [];
  const committed = payPeriod.status === 'committed';
  if (placement === 'release' && !committed) return null;

  return (
    <section aria-labelledby={`source-freshness-${placement}`} className="space-y-3">
      <h2 id={`source-freshness-${placement}`} className="sr-only">
        {placement === 'release' ? 'Time check before payment release' : 'Time check for approval and commit'}
      </h2>
      <FreshnessStatus freshness={freshness} committed={committed} placement={placement} />
      {freshness.state === 'stale' && (
        <StalePanel freshness={freshness} committed={committed} canApprovePlan={canApprovePlan} payPeriod={payPeriod}
          onRecorded={(next) => { setFreshness(next); onChanged?.(); }} onConflict={() => void load()} />
      )}
      {awaiting.length > 0 && (
        <div role="status" className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-900">
          <p className="flex items-center gap-2 font-semibold">
            <Clock className="h-4 w-4" aria-hidden="true" />
            Accepted corrections awaiting delivery ({awaiting.length})
          </p>
          <p className="mt-1">These corrections are approved but not paid yet. Check them before you release payment.</p>
          <ul className="mt-2 list-disc space-y-1 pl-5">
            {awaiting.map((row) => (
              <li key={`${row.source}:${row.id}`}>
                {row.label}
                {row.employee_names.length > 0 && ` · ${row.employee_names.join(', ')}`}
                {row.paying_path_label && row.deliver_by && ` · ${row.paying_path_label} by ${formatDate(row.deliver_by)}`}
                {row.status && ` · source delivery ${row.status}`}
              </li>
            ))}
          </ul>
        </div>
      )}
    </section>
  );
}

function FreshnessStatus({ freshness, committed, placement }: { freshness: PayrollSourceFreshness; committed: boolean; placement: Props['placement'] }) {
  if (freshness.state === 'fresh' || freshness.state === 'covered') {
    const releaseLine = committed ? ' Payment can be released.' : '';
    return (
      <p role="status" className="flex items-start gap-2 rounded-xl border border-success-200 bg-success-50 p-3 text-sm text-success-900">
        <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
        <span>{freshness.message}{placement === 'release' ? releaseLine : ''}</span>
      </p>
    );
  }
  if (freshness.state === 'unsealed' || (freshness.state === 'stale' && freshness.code !== 'payroll_source_changed')) {
    return (
      <div role="alert" className="rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-900">
        <p className="flex items-center gap-2 font-semibold"><AlertTriangle className="h-4 w-4" aria-hidden="true" />{committed ? 'Payment release is on hold' : 'Commit is on hold'}</p>
        <p className="mt-1">{freshness.message}</p>
      </div>
    );
  }
  return null;
}

function StalePanel({ freshness, committed, canApprovePlan, payPeriod, onRecorded, onConflict }: {
  freshness: PayrollSourceFreshness;
  committed: boolean;
  canApprovePlan: boolean;
  payPeriod: Props['payPeriod'];
  onRecorded: (next: PayrollSourceFreshness) => void;
  onConflict: () => void;
}) {
  if (freshness.code !== 'payroll_source_changed') return null;
  const changes = freshness.changes ?? [];

  return (
    <div role="alert" className="rounded-xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-900">
      <p className="flex items-center gap-2 font-semibold">
        <AlertTriangle className="h-4 w-4" aria-hidden="true" />
        Time changed after {freshness.stage_label}
      </p>
      <p className="mt-1">{freshness.message}</p>
      {changes.length > 0 && (
        <ul className="mt-2 list-disc space-y-1 pl-5" aria-label="Time changes">
          {changes.map((change) => <li key={change.key}>{describeChange(change)}</li>)}
        </ul>
      )}
      <div className="mt-3 space-y-3 border-t border-danger-200 pt-3">
        {!committed && (
          <p><span className="font-semibold">Recalculate and approve again:</span> unapprove this payroll, recalculate it with the new time, then approve it again.</p>
        )}
        {freshness.disposition_allowed && canApprovePlan && (
          <LateCorrectionForm freshness={freshness} payPeriod={payPeriod} onRecorded={onRecorded} onConflict={onConflict} />
        )}
        {freshness.disposition_allowed && !canApprovePlan && (
          <p>An admin can instead approve a plan that pays this change through one later payroll.</p>
        )}
      </div>
    </div>
  );
}

function LateCorrectionForm({ freshness, payPeriod, onRecorded, onConflict }: {
  freshness: PayrollSourceFreshness;
  payPeriod: Props['payPeriod'];
  onRecorded: (next: PayrollSourceFreshness) => void;
  onConflict: () => void;
}) {
  const reasonId = useId();
  const paths = freshness.paying_paths ?? [];
  const [path, setPath] = useState(paths[0]?.key ?? 'next_regular_payroll');
  const [deliverBy, setDeliverBy] = useState(freshness.latest_deliver_by ?? '');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (saving || !payPeriod.company_id || !freshness.expected_source_digest) return;
    if (reason.trim().length < 10) {
      setError('Explain the plan in at least 10 characters.');
      return;
    }

    setSaving(true);
    setError('');
    try {
      const response = await payPeriodsApi.recordLateCorrection(payPeriod.id, payPeriod.company_id, {
        expected_source_digest: freshness.expected_source_digest,
        paying_path: path,
        deliver_by: deliverBy,
        reason: reason.trim(),
      });
      onRecorded(response.source_freshness);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not record the late-correction plan.');
      if (apiErrorCode(err) === 'payroll_source_changed_again') onConflict();
    } finally {
      setSaving(false);
    }
  }

  return (
    <form onSubmit={submit} className="space-y-3 rounded-lg border border-danger-200 bg-white p-3 text-neutral-900">
      <p className="font-semibold">Or pay it through one later payroll</p>
      <p className="text-neutral-700">This payroll keeps its approved amounts. The change is paid once, by the payroll you choose, no later than the next regular payday.</p>
      <Select label="Which payroll pays the change" value={path} onChange={(event) => setPath(event.target.value as typeof path)}
        options={paths.map((option) => ({ value: option.key, label: option.label }))} className="min-h-11" />
      <Input label="Pay the change by" type="date" value={deliverBy} max={freshness.latest_deliver_by} required
        onChange={(event) => setDeliverBy(event.target.value)} className="min-h-11"
        helperText={freshness.latest_deliver_by ? `Latest timely date: ${formatDate(freshness.latest_deliver_by)}` : undefined} />
      <div className="space-y-1.5">
        <Label htmlFor={reasonId}>Why this plan</Label>
        <Textarea id={reasonId} value={reason} onChange={(event) => setReason(event.target.value)} maxLength={1000} rows={3} required />
      </div>
      {error && <p role="alert" className="text-danger-700">{error}</p>}
      <Button type="submit" loading={saving} loadingLabel="Approving plan" className="min-h-11">Approve late-correction plan</Button>
    </form>
  );
}
