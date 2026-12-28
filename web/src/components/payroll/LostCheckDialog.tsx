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

export function LostCheckDialog({ item, readOnly = false, onClose, onComplete, onPrintChecks }: LostCheckDialogProps) {
  const state = lostCheckState(item);

  if (state.kind === 'replace' || state.kind === 'no_print_record') {
    return <ReprintCheckModal purpose="lost" readOnly={readOnly} item={item} onClose={onClose} onComplete={onComplete} onPrintChecks={onPrintChecks} />;
  }
  if (state.kind === 'none') return null;

  const title = state.kind === 'cleared'
    ? `Check #${item.check_number} is recorded as cleared`
    : `Check #${item.check_number} is already voided`;

  return (
    <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>{item.employee_name}</DialogDescription>
        </DialogHeader>
        <div className="space-y-3 text-sm leading-6 text-neutral-700">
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
