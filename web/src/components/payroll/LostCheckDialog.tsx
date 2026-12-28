import type { RefObject } from 'react';
import type { CheckItem } from '@/types';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { lostCheckState } from '@/components/checks/lostCheck';
import { InAppLink } from '@/components/checks/InAppLink';
import { ReprintCheckModal } from './ReprintCheckModal';
import { payrollSourceHoldCode, SOURCE_HOLD_BODY } from '@/lib/payrollSourceHold';

interface LostCheckDialogProps {
  item: CheckItem;
  readOnly?: boolean;
  onClose: () => void;
  returnFocusRef?: RefObject<HTMLElement | null>;
  onComplete: () => Promise<void>;
  /** Opens Print checks for this pay run, when the page has it. */
  onPrintChecks?: () => void;
}

const REGISTER_HREF = '/checks-payments?tab=register';

export function LostCheckDialog({ item, readOnly = false, onClose, onComplete, onPrintChecks, returnFocusRef }: LostCheckDialogProps) {
  const state = lostCheckState(item);

  const wouldReplace = state.kind === 'replace' || state.kind === 'no_print_record';
  // The server makes no new check while the pay run's payment is on hold.
  const holdCode = payrollSourceHoldCode(item.source_payment_blocker, item.source_payment_hold_code);
  const hold = wouldReplace && item.source_payment_hold_code && item.source_payment_blocker
    ? (holdCode ? SOURCE_HOLD_BODY[holdCode] : item.source_payment_blocker)
    : null;
  if (wouldReplace && !hold) {
    return <ReprintCheckModal purpose="lost" returnFocusRef={returnFocusRef} readOnly={readOnly} item={item} onClose={onClose} onComplete={onComplete} onPrintChecks={onPrintChecks} />;
  }
  if (state.kind === 'none') return null;

  const title = hold
    ? `Check #${item.check_number} can’t be replaced yet`
    : state.kind === 'cleared'
    ? `Check #${item.check_number} is recorded as cleared`
    : `Check #${item.check_number} is already voided`;

  return (
    <Dialog open returnFocusRef={returnFocusRef} onOpenChange={(open) => { if (!open) onClose(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>{item.employee_name}</DialogDescription>
        </DialogHeader>
        <div className="space-y-3 text-sm leading-6 text-neutral-700">
          {hold && (
            <>
              <p>Payment for this payroll is on hold. {hold}</p>
              <p>If this check was lost or stolen, ask the bank to stop payment on it now. You can also choose <strong>Void</strong> on this check. Once the hold is cleared, choose <strong>Reissue</strong> to make the new one.</p>
            </>
          )}
          {state.kind === 'cleared' && (
            <p>The check register shows check #{item.check_number} as cleared by the bank, so Payroll won&apos;t make a second check for it. If that record is wrong, correct it on the <InAppLink className="font-semibold text-primary-700 underline" to={REGISTER_HREF}>Check register</InAppLink> first, then come back.</p>
          )}
          {state.kind === 'voided' && (
            <p>The wages are still owed. Choose <strong>Reissue</strong> on this check to make the new one.</p>
          )}
        </div>
        <DialogFooter>
          <Button variant="outline" onClick={onClose}>Close</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
