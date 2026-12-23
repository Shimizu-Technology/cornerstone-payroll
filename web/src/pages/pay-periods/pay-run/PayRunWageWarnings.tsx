import { useId, useState, type FormEvent } from 'react';
import { AlertTriangle } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Label } from '@/components/ui/label';
import { Textarea } from '@/components/ui/textarea';
import { formatGuamDateTimeShort } from '@/lib/utils';
import { payPeriodsApi } from '@/services/api';
import type { PayPeriod, PayrollWageWarning } from '@/types';

type Props = {
  payPeriod: PayPeriod;
  canReview: boolean;
};

export function PayRunWageWarnings({ payPeriod, canReview }: Props) {
  if (!payPeriod.wage_warnings?.length) return null;

  return (
    <section aria-labelledby="wage-warnings-heading" className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-900">
      <h2 id="wage-warnings-heading" className="flex items-center gap-2 font-semibold">
        <AlertTriangle className="h-4 w-4" aria-hidden="true" />
        {warningHeading(payPeriod.wage_warnings)}
      </h2>
      <ul className="mt-2 divide-y divide-warning-200">
        {payPeriod.wage_warnings.map((warning) => (
          <WageWarning key={`${payPeriod.id}:${warning.key}`} payPeriod={payPeriod} warning={warning} canReview={canReview} />
        ))}
      </ul>
    </section>
  );
}

function warningHeading(warnings: PayrollWageWarning[]) {
  if (warnings.every((warning) => warning.code === 'supplemental_standalone')) return 'Bonus withholding warnings';
  if (warnings.every((warning) => warning.code.startsWith('certified_'))) return 'Certified payroll warnings';
  return 'Guam wage-law warnings';
}

function WageWarning({ payPeriod, warning, canReview }: Props & { warning: PayrollWageWarning }) {
  const reasonId = useId();
  const [editing, setEditing] = useState(false);
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [savedReview, setSavedReview] = useState<PayrollWageWarning['review']>(null);
  const review = warning.review ?? savedReview;

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!canReview || !payPeriod.company_id || saving || !reason.trim()) return;

    setSaving(true);
    setError('');
    try {
      const response = await payPeriodsApi.reviewWageWarning(payPeriod.id, payPeriod.company_id, warning.key, reason.trim());
      const result = response.wage_warnings.find((entry) => entry.key === warning.key)?.review;
      if (!result) throw new Error('The warning changed. Reload the pay run to continue.');
      setSavedReview(result);
      setEditing(false);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not record the wage warning review.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <li className="break-words py-3 last:pb-0">
      <p>{warning.message}</p>
      {review ? (
        <div role="status" className="mt-1">
          <p className="font-semibold">Reviewed by {review.owner} · {formatGuamDateTimeShort(review.reviewed_at)}</p>
          <p className="whitespace-pre-wrap">{review.reason}</p>
        </div>
      ) : canReview && (
        editing ? (
          <form onSubmit={(event) => void save(event)} className="mt-2 max-w-xl space-y-2">
            <Label htmlFor={reasonId}>Review reason</Label>
            <Textarea id={reasonId} value={reason} onChange={(event) => setReason(event.target.value)} required maxLength={1000} disabled={saving} />
            {error && <p role="alert" className="font-medium text-danger-800">{error}</p>}
            <div className="flex flex-wrap gap-2">
              <Button type="submit" variant="outline" loading={saving} disabled={!reason.trim()}>Save review</Button>
              <Button type="button" variant="ghost" disabled={saving} onClick={() => { setEditing(false); setError(''); }}>Cancel</Button>
            </div>
          </form>
        ) : <Button type="button" variant="outline" size="sm" className="mt-2 min-h-11 sm:min-h-9" onClick={() => setEditing(true)}>Record review</Button>
      )}
    </li>
  );
}
