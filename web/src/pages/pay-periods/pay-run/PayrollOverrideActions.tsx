import { useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { apiClient } from '@/services/api';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';

type Props = {
  companyId: number;
  periodId: number;
  reviewId?: string | null;
  canRetry?: boolean;
  onReviewComplete: () => void;
};

export function PayrollOverrideActions({ companyId, periodId, reviewId, canRetry, onReviewComplete }: Props) {
  const [action, setAction] = useState<'review' | 'retry' | null>(null);
  const [job, setJob] = useState('stub_posting');
  const [reason, setReason] = useState('');
  const [error, setError] = useState('');
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const sendRetry = useOptionalStepUpRequest((token: string, body: object) =>
    sendPayrollApprovalRequest(token, companyId, '/admin/payroll_job_retry', 'POST', body));

  if (!reviewId && !canRetry && !message) return null;

  function open(next: typeof action) {
    setAction(next);
    setReason('');
    setError('');
    setMessage('');
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    setBusy(true);
    setError('');
    try {
      if (action === 'review') {
        await apiClient.post(`/admin/pay_periods/${periodId}/complete_rollback_review`,
          { review_id: reviewId, reason: reason.trim() }, { companyId });
        onReviewComplete();
        setMessage('Rollback review marked complete.');
      } else {
        const response = await sendRetry({ job, reason: reason.trim() });
        if (!response.ok) {
          const body = await response.json().catch(() => ({}));
          throw new Error(body.error || 'We couldn’t send them again. Try once more in a few minutes.');
        }
        setMessage('We’re sending them again for this client. It can take a few minutes.');
      }
      setAction(null);
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : 'The change could not be saved.');
    } finally {
      setBusy(false);
    }
  }

  return <section aria-label="Payroll recovery" className="space-y-3 px-4 py-3">
    <div className="flex flex-wrap gap-2">
      {reviewId && <Button variant="outline" disabled={busy} onClick={() => open('review')}>Mark rollback review complete</Button>}
    </div>
    {canRetry && action !== 'retry' && <details className="text-sm">
      <summary className="inline-flex min-h-11 cursor-pointer items-center font-semibold text-neutral-700 underline underline-offset-4">Pay stubs or alerts didn’t go out?</summary>
      <p className="mb-2 max-w-lg text-neutral-700">If people say they can’t see a pay stub, or an email or app alert never came, send them again. It changes no pay.</p>
      <Button variant="outline" disabled={busy} onClick={() => open('retry')}>Send them again</Button>
    </details>}
    {action && <form onSubmit={submit} className="max-w-lg space-y-3">
      {action === 'retry' && <label className="block">What to send again
        <select value={job} onChange={event => setJob(event.target.value)} disabled={busy} className="ml-2 rounded border p-1">
          <option value="stub_posting">Pay stubs</option>
          <option value="notification_dispatch">Emails and app alerts</option>
        </select>
      </label>}
      <label className="block">Reason
        <textarea required minLength={10} maxLength={1000} value={reason} disabled={busy}
          onChange={event => setReason(event.target.value)} className="mt-1 block w-full rounded border p-2" rows={3} />
      </label>
      <div className="flex gap-2">
        <Button type="submit" disabled={busy || reason.trim().length < 10}>{action === 'retry' ? 'Send again' : 'Complete review'}</Button>
        <Button type="button" variant="outline" disabled={busy} onClick={() => open(null)}>Cancel</Button>
      </div>
      {error && <p role="alert">{error}</p>}
    </form>}
    {message && <p role="status">{message}</p>}
  </section>;
}
