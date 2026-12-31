import { useState } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import type { CheckItem } from '@/types';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { CheckNumberReleaseOptions, CHECK_NUMBER_RELEASE_CONFIRMATION, CHECK_NUMBER_RELEASE_FILE_WARNING } from './CheckNumberReleaseOptions';

interface Props {
  item: CheckItem;
  companyId: number;
  onClose: () => void;
  onComplete: () => Promise<void>;
}

export function CheckNumberReleaseDialog({ item, companyId, onClose, onComplete }: Props) {
  const [confirmed, setConfirmed] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const sendRelease = useOptionalStepUpRequest((token: string, body: object) =>
    sendPayrollApprovalRequest(token, companyId, `/admin/payroll_items/${item.id}/check/release_number`, 'POST', body));
  const review = item.number_release_review;

  if (!review || 'unavailable_reason' in review || !item.check_number) return null;
  const submit = async () => {
    if (!confirmed || saving) return;
    setSaving(true);
    setError(null);
    try {
      const response = await sendRelease({ token: review.token, confirmation: CHECK_NUMBER_RELEASE_CONFIRMATION });
      if (!response.ok) throw new Error(stepUpErrorMessage(await response.json().catch(() => null), 'Unable to release the check number.'));
      await onComplete();
    } catch (err) {
      if (!isReverificationCancelledError(err)) setError(err instanceof Error ? err.message : 'Unable to release the check number.');
    } finally {
      setSaving(false);
    }
  };

  return (
    <Dialog open onOpenChange={open => { if (!open && !saving) onClose(); }} dismissOnEscape={!saving}>
      <DialogContent className="max-h-[calc(100dvh-2rem)] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Release check number #{item.check_number}?</DialogTitle>
          <DialogDescription>{item.employee_name}’s old paycheck stays in history.</DialogDescription>
        </DialogHeader>
        <p className="text-sm">{CHECK_NUMBER_RELEASE_FILE_WARNING}</p>
        <CheckNumberReleaseOptions number={item.check_number} review={review} confirmed={confirmed}
          onChange={setConfirmed} disabled={saving} />
        {error && <p role="alert" className="text-sm text-red-800">{error}</p>}
        <DialogFooter>
          <Button variant="outline" disabled={saving} onClick={onClose}>Cancel</Button>
          <Button disabled={!confirmed || saving} loading={saving} onClick={() => void submit()}>Release number</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
