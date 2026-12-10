import { useEffect, useId, useState, type FormEvent } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatGuamDateTimeShort } from '@/lib/utils';
import { payPeriodsApi } from '@/services/api';
import type { PayPeriod, SupplementalWithholdingMethod } from '@/types';

type Props = {
  payPeriod: PayPeriod;
  canEdit: boolean;
  // Applies the saved run (when given) to the pay run on screen, then reloads
  // it; 'failed' when the reload didn't complete. The panel always shows the
  // pay run it's given, so the caller must apply the saved run.
  onChanged: (saved?: PayPeriod) => Promise<unknown> | void;
};

const purposeTitles: Record<string, string> = {
  bonus: 'Bonus withholding',
  commission: 'Commission withholding',
  adjustment: 'Back-pay withholding',
  off_cycle_tips: 'Tips withholding',
};

function methodLabel(method: SupplementalWithholdingMethod, flatRate?: string | null) {
  if (method === 'aggregate') return 'Aggregate with regular pay';
  const percent = flatRate ? `${Number((Number(flatRate) * 100).toFixed(2))}%` : null;
  return percent ? `Flat rate ${percent}` : 'Flat rate';
}

function provenance(resolution: NonNullable<PayPeriod['supplemental_withholding']>['resolution']) {
  if (resolution.source === 'run') {
    const who = resolution.set_by ? ` by ${resolution.set_by}` : '';
    return `set on this run${who}${resolution.reason ? `: ${resolution.reason}` : ''}`;
  }
  const label = resolution.source_label.toLowerCase();
  return resolution.since ? `${label} since ${resolution.since}` : label;
}

// Issue #1057: the run's supplemental withholding method, where it came from,
// a draft-only override with a reason, and each employee's method line.
export function PayRunSupplementalWithholding({ payPeriod, canEdit, onChanged }: Props) {
  const info = payPeriod.supplemental_withholding;
  // The run on screen when a reload after saving failed. A failed load leaves
  // that run in place; any later reload or workspace step (Calculate, Approve)
  // hands over a new one and the notice goes. The failure is pinned after the
  // render that applied the saved run, so it names the run actually shown.
  const [failurePending, setFailurePending] = useState(false);
  const [failedFor, setFailedFor] = useState<PayPeriod | null>(null);
  useEffect(() => {
    if (!failurePending) return;
    setFailedFor(payPeriod);
    setFailurePending(false);
  }, [failurePending, payPeriod]);
  const reloadFailed = failedFor !== null && failedFor === payPeriod;
  const methodId = useId();
  const reasonId = useId();
  const [editing, setEditing] = useState(false);
  const [method, setMethod] = useState('');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const { notify } = useFeedback();
  // A draft run's method lines are from its last calculation, before any
  // method change, so they show only once it's calculated again.
  const lines = payPeriod.status === 'draft' ? [] : (payPeriod.payroll_items ?? []).filter((item) => item.supplemental_withholding?.lines.length);
  if (!info && !lines.length) return null;
  if (!info) {
    // A regular run: only a bonus crossing the $1M limit has a method line.
    return (
      <section aria-labelledby="supplemental-withholding-heading" className="rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-800">
        <h2 id="supplemental-withholding-heading" className="font-semibold text-neutral-900">Bonus withholding over the $1 million limit</h2>
        <EmployeeLines items={lines} />
      </section>
    );
  }
  const title = purposeTitles[info.run_purpose] ?? 'Supplemental withholding';

  async function reload(saved?: PayPeriod) {
    const result = await onChanged(saved);
    if (result === 'failed') {
      setFailurePending(true);
    } else if (result !== 'superseded') {
      // A superseded load says nothing: the newer one decides. A load that
      // succeeds also hands over a new run, which clears the notice anyway.
      setFailurePending(false);
      setFailedFor(null);
    }
  }

  function startEditing() {
    setMethod(info?.resolution.source === 'run' ? info.resolution.method : '');
    setEditing(true);
  }

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!payPeriod.company_id || saving || !reason.trim()) return;

    setSaving(true);
    try {
      const response = await payPeriodsApi.setSupplementalWithholdingMethod(payPeriod.id, payPeriod.company_id,
        (method || null) as SupplementalWithholdingMethod | null, reason.trim());
      setEditing(false);
      setReason('');
      notify({ tone: 'success', message: 'Supplemental withholding method changed.' });
      await reload(response.pay_period);
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Could not change the withholding method.' });
    } finally {
      setSaving(false);
    }
  }

  return (
    <section aria-labelledby="supplemental-withholding-heading" className="rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-800">
      <h2 id="supplemental-withholding-heading" className="font-semibold text-neutral-900">
        {title}: {methodLabel(info.resolution.method, info.flat_rate)}{' '}
        <span className="font-normal text-neutral-600">({provenance(info.resolution)})</span>
      </h2>
      {info.resolution.source === 'run' && info.resolution.set_at && (
        <p className="text-neutral-600">Changed {formatGuamDateTimeShort(info.resolution.set_at)}</p>
      )}
      {info.method_choice && (
        <p className="mt-1 text-neutral-700">
          Employees with no income tax withheld from regular pay this year or last fall back to aggregate. 37% applies above $1 million of supplemental wages in a year.
        </p>
      )}
      <p className={`mt-2 ${info.guam_confirmation.confirmed ? 'text-neutral-700' : 'text-warning-900'}`}>{info.guam_confirmation.message}</p>
      {reloadFailed && (
        <div role="alert" className="mt-2 text-danger-800">
          <p>{payPeriod.status === 'draft'
            ? 'The method was saved and the run is back in draft, but the pay run didn’t reload.'
            : 'The method was saved, but the pay run didn’t reload.'}</p>
          <Button type="button" variant="outline" size="sm" className="mt-1 min-h-11 sm:min-h-9" onClick={() => void reload()}>Reload pay run</Button>
        </div>
      )}

      {info.editable && canEdit && (
        editing ? (
          <form onSubmit={(event) => void save(event)} className="mt-3 max-w-xl space-y-2">
            <Select id={methodId} label="Method for this run" value={method} onChange={(event) => setMethod(event.target.value)} disabled={saving}
              options={[
                { value: '', label: 'Use the company setting' },
                { value: 'flat_rate', label: methodLabel('flat_rate', info.flat_rate) },
                { value: 'aggregate', label: methodLabel('aggregate') },
              ]} />
            <Label htmlFor={reasonId}>Reason</Label>
            <Textarea id={reasonId} value={reason} onChange={(event) => setReason(event.target.value)} required maxLength={1000} disabled={saving} />
            {payPeriod.status === 'calculated' && <p className="text-neutral-600">Changing the method returns this run to draft. Calculate it again afterwards.</p>}
            <div className="flex flex-wrap gap-2">
              <Button type="submit" variant="outline" loading={saving} disabled={!reason.trim()}>Save method</Button>
              <Button type="button" variant="ghost" disabled={saving} onClick={() => { setEditing(false); }}>Cancel</Button>
            </div>
          </form>
        ) : (
          <Button type="button" variant="outline" size="sm" className="mt-3 min-h-11 sm:min-h-9" onClick={startEditing}>Change method for this run</Button>
        )
      )}

      {lines.length > 0 && <EmployeeLines items={lines} />}
    </section>
  );
}

function EmployeeLines({ items }: { items: NonNullable<PayPeriod['payroll_items']> }) {
  return (
    <ul aria-label="Withholding method by employee" className="mt-3 divide-y divide-neutral-100 border-t border-neutral-100">
      {items.map((item) => (
        <li key={item.id} className="break-words py-2">
          <p className="font-medium text-neutral-900">{item.employee_name ?? `${item.employee_first_name ?? ''} ${item.employee_last_name ?? ''}`.trim()}</p>
          {item.supplemental_withholding?.lines.map((line) => <p key={line}>{line}</p>)}
        </li>
      ))}
    </ul>
  );
}
