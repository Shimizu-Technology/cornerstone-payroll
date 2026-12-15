import type { ReactElement } from 'react';
import { X } from 'lucide-react';
import { Dialog, DialogContent, DialogTitle } from '@/components/ui/dialog';
import { DemoBadge } from '@/components/ui/demo-badge';
import { FulfillmentChecklist } from './FulfillmentChecklist';

export type FulfillmentDrawerTarget = {
  companyId: number;
  companyName: string;
  payPeriodId: number;
  periodLabel: string;
  isDemo?: boolean;
};

interface FulfillmentDrawerProps {
  target: FulfillmentDrawerTarget | null;
  onClose: () => void;
  onChanged: () => void;
  onOpenLink: (path: string) => void;
}

/** Slide-over on wide screens, full-width sheet on phones (Run Board, C-03). */
export function FulfillmentDrawer({ target, onClose, onChanged, onOpenLink }: FulfillmentDrawerProps): ReactElement {
  return (
    <Dialog open={Boolean(target)} onOpenChange={open => { if (!open) onClose(); }} placement="right">
      <DialogContent variant="drawer" className="flex-col shadow-xl" data-testid="fulfillment-drawer">
        {target && <>
          <div className="sticky top-0 z-10 flex items-start justify-between gap-3 border-b border-neutral-200 bg-white px-4 py-3 sm:px-6">
            <div className="min-w-0">
              <DialogTitle className="text-lg font-semibold text-neutral-950 [overflow-wrap:anywhere]">Fulfillment · {target.periodLabel}</DialogTitle>
              <p className="flex flex-wrap items-center gap-1.5 text-sm text-neutral-700 [overflow-wrap:anywhere]">{target.companyName}{target.isDemo && <DemoBadge />}</p>
            </div>
            <button type="button" onClick={onClose} aria-label="Close fulfillment drawer"
              className="inline-flex min-h-11 min-w-11 shrink-0 items-center justify-center rounded-full text-neutral-700 hover:bg-neutral-100 focus-visible:outline-2 focus-visible:outline-offset-2">
              <X className="h-5 w-5" aria-hidden="true" />
            </button>
          </div>
          <div className="min-w-0 flex-1 px-4 py-4 sm:px-6">
            <FulfillmentChecklist key={`${target.companyId}:${target.payPeriodId}`} companyId={target.companyId} payPeriodId={target.payPeriodId}
              onChanged={onChanged} onOpenLink={onOpenLink} />
          </div>
        </>}
      </DialogContent>
    </Dialog>
  );
}
