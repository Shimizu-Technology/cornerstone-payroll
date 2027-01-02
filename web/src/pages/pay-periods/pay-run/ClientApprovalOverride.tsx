import { useEffect, useId, useState, type FormEvent } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { Button } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';
import { notifyPayrollSourceFreshness } from '@/lib/payroll-source-freshness-event';

const acknowledgement = 'I am approving this exact payroll revision for the client under Cornerstone authority.';

export function ClientApprovalOverride({ companyId, periodId, revisionId, onDone, onOpenChange }: {
  companyId: number;
  periodId: number;
  revisionId: number;
  onDone: () => void | Promise<unknown>;
  /** Open until the payday has reloaded, so nothing else reloads it under the form. */
  onOpenChange?: (open: boolean) => void;
}) {
  const reasonId = useId();
  const [open, setOpen] = useState(false);
  useEffect(() => {
    if (!open) return undefined;
    onOpenChange?.(true);
    return () => onOpenChange?.(false);
  }, [open, onOpenChange]);
  const [reason, setReason] = useState('');
  const [confirmed, setConfirmed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const reasonLength = Array.from(reason.trim()).length;
  const valid = reasonLength >= 10 && reasonLength <= 500;
  const request = useOptionalStepUpRequest((token: string) => sendPayrollApprovalRequest(
    token, companyId, `/admin/pay_periods/${periodId}/override_client_approval`, 'POST',
    { revision_id: revisionId, acknowledgement, override_reason: reason.trim() },
  ));

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (busy || !valid || !confirmed) return;
    setBusy(true);
    setError('');
    try {
      const response = await request();
      if (!response.ok) {
        const data = await response.json().catch(() => null);
        if (data?.code === 'stale_payroll_review_revision') await onDone();
        // Time changed after Cornerstone approved: the pay run's time check
        // shows the changes and how to resolve them (p2.10).
        if (data?.code === 'payroll_time_changed') notifyPayrollSourceFreshness();
        throw new Error(stepUpErrorMessage(data, 'Could not approve for the client.'));
      }
      await onDone();
      setOpen(false);
      setReason('');
      setConfirmed(false);
    } catch (cause) {
      if (!isReverificationCancelledError(cause)) {
        setError(cause instanceof Error ? cause.message : 'Could not approve for the client.');
      }
    } finally {
      setBusy(false);
    }
  };

  if (!open) return <Button variant="outline" onClick={() => setOpen(true)}>Approve for client</Button>;

  return <form onSubmit={submit} className="space-y-3">
    <label htmlFor={reasonId} className="block text-sm font-medium">Override reason (10–500 characters)</label>
    <Textarea id={reasonId} required maxLength={500} value={reason} onChange={event => setReason(event.target.value)} disabled={busy} />
    <p className="text-sm">{reason.length} / 500 characters</p>
    <p className="text-sm">The client will see this reason in their portal.</p>
    <label className="flex items-start gap-2 text-sm">
      <input type="checkbox" checked={confirmed} onChange={event => setConfirmed(event.target.checked)} disabled={busy} />
      {acknowledgement}
    </label>
    {error && <p role="alert">{error}</p>}
    <div className="flex flex-wrap gap-2">
      <Button type="submit" disabled={busy || !valid || !confirmed}>{busy ? 'Approving…' : 'Confirm approval'}</Button>
      <Button type="button" variant="outline" disabled={busy} onClick={() => {
        setOpen(false);
        setReason('');
        setConfirmed(false);
        setError('');
      }}>Cancel</Button>
    </div>
  </form>;
}
