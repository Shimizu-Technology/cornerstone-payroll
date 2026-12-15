import { useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { payrollItemsApi } from '@/services/api';
import type { PayPeriod, PayrollItem } from '@/types';

type Action = 'reset' | 'discard';

interface Props {
  companyId: number;
  payRun: PayPeriod;
  payrollItem: PayrollItem;
  employeeName: string;
  canWrite: boolean;
  onDone: () => void;
}

const COPY: Record<Action, { button: string; confirm: string; done: string }> = {
  reset: {
    button: 'Reset certified pay',
    confirm: 'This clears the certified pay on this paycheck: its regular and overtime hours, pay and certified lines go to zero, and the payroll goes back to draft. Certified hours stay entered. Continue?',
    done: 'Certified pay was reset. Calculate the payroll again.',
  },
  discard: {
    button: 'Remove certified hours',
    confirm: 'This removes this worker\'s certified hours from this payroll. The paycheck stays; if it was paid from certified hours, reset certified pay too. Continue?',
    done: 'Certified hours were removed from this payroll.',
  },
};

/**
 * Staff removals for certified payroll (docs/certified-payroll/CALCULATION_DESIGN.md §1.4 steps 3 and 8).
 * Both work with certified payroll on or off, need a reason, and are recorded in the audit log.
 */
export function CertifiedPayControls({ companyId, payRun, payrollItem, employeeName, canWrite, onDone }: Props): ReactElement | null {
  const [action, setAction] = useState<Action | null>(null);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');

  const editable = payRun.status !== 'committed' && payRun.status !== 'retired_history' && payRun.correction_status !== 'voided';
  const canReset = Boolean(payrollItem.certified_hours) && editable;
  const canDiscard = Boolean(payrollItem.certified_hours_entered) && (payRun.status === 'draft' || payRun.status === 'calculated');
  if (!canReset && !canDiscard && !notice) return null;

  async function confirm(): Promise<void> {
    if (!action || reason.trim() === '') return;
    setBusy(true);
    setError('');
    try {
      if (action === 'reset') {
        await payrollItemsApi.resetCertifiedPay(payRun.id, payrollItem.id, reason.trim(), companyId);
      } else {
        await payrollItemsApi.discardCertifiedHours(payRun.id, [ payrollItem.employee_id ], reason.trim(), companyId);
      }
      setNotice(COPY[action].done);
      setAction(null);
      setReason('');
      onDone();
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : 'That didn\'t work. Try again.');
    } finally {
      setBusy(false);
    }
  }

  return (
    <Card>
      <CardHeader><CardTitle>Certified pay</CardTitle></CardHeader>
      <CardContent className="space-y-3">
        <p className="text-sm text-neutral-700">
          {payrollItem.certified_hours
            ? `${employeeName}'s regular and overtime hours on this paycheck come from certified hours.`
            : `${employeeName} has certified hours entered on this payroll.`}
        </p>
        {notice && <Alert tone="success">{notice}</Alert>}
        {error && <Alert tone="error">{error}</Alert>}
        {canWrite && action === null && (
          <div className="flex flex-wrap gap-2">
            {canReset && <Button type="button" variant="outline" className="min-h-11" onClick={() => setAction('reset')}>{COPY.reset.button}</Button>}
            {canDiscard && <Button type="button" variant="outline" className="min-h-11" onClick={() => setAction('discard')}>{COPY.discard.button}</Button>}
          </div>
        )}
        {action && (
          <div className="space-y-3 rounded-xl border border-warning-200 bg-warning-50 p-3" role="group" aria-label={COPY[action].button}>
            <p className="text-sm text-neutral-800">{COPY[action].confirm}</p>
            <label className="block text-sm font-medium text-neutral-800">
              Reason (required)
              <textarea className="mt-1 block min-h-20 w-full rounded-md border border-neutral-300 p-2 text-sm" value={reason}
                onChange={(event) => setReason(event.target.value)} aria-label="Reason" />
            </label>
            <div className="flex flex-wrap gap-2">
              <Button type="button" className="min-h-11" disabled={busy || reason.trim() === ''} onClick={() => void confirm()}>
                {busy ? 'Working…' : COPY[action].button}
              </Button>
              <Button type="button" variant="outline" className="min-h-11" disabled={busy} onClick={() => { setAction(null); setReason(''); }}>Cancel</Button>
            </div>
          </div>
        )}
      </CardContent>
    </Card>
  );
}
