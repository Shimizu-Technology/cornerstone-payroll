import { useState } from 'react';
import type { CheckItem } from '@/types';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { lostCheckState } from '@/components/checks/lostCheck';
import { InAppLink } from '@/components/checks/InAppLink';
import { ReprintCheckModal } from './ReprintCheckModal';

interface LostCheckDialogProps {
  item: CheckItem;
  readOnly?: boolean;
  onClose: () => void;
  onComplete: () => Promise<void>;
  /** Opens Print checks for this pay run, when the page has it. */
  onPrintChecks?: () => void;
}

const REGISTER_HREF = '/checks-payments?tab=register';

/**
 * The one Lost check window. A check that was printed or issued goes straight
 * to the existing reissue, starting with the stop-payment reason. Any other
 * check says why there is nothing to replace yet and offers the next step.
 */
export function LostCheckDialog({ item, readOnly = false, onClose, onComplete, onPrintChecks }: LostCheckDialogProps) {
  const state = lostCheckState(item);
  const [closing, setClosing] = useState(false);

  if (state.kind === 'replace') {
    return <ReprintCheckModal purpose="lost" readOnly={readOnly} item={item} onClose={onClose} onComplete={onComplete} />;
  }

  const printChecks = (): void => {
    if (closing) return;
    setClosing(true);
    onClose();
    onPrintChecks?.();
  };

  const title = state.kind === 'cleared'
    ? `Check #${item.check_number} is recorded as cleared`
    : state.kind === 'voided'
      ? `Check #${item.check_number} is already voided`
      : `Check #${item.check_number} was never printed`;

  return (
    <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>{item.employee_name}</DialogDescription>
        </DialogHeader>
        <div className="space-y-3 text-sm leading-6 text-neutral-700">
          {state.kind === 'not_printed' && (
            <>
              <p>Payroll has no saved print package for check #{item.check_number}, so there is no paper check to replace.</p>
              <p>{onPrintChecks ? <>Print it now with <strong>Print checks</strong>.</> : <>Print it from this payday&apos;s <strong>Paychecks</strong> tab with <strong>Print checks</strong>.</>}</p>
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
          {state.kind === 'not_printed' && onPrintChecks && !readOnly && <Button onClick={printChecks}>Print checks</Button>}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
