import { useRef } from 'react';
import { ExternalLink } from 'lucide-react';
import { Link, useLocation } from 'react-router';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { checkPrintingSetupPath } from '@/lib/routes';
import { QuickPrinterSetup } from './QuickPrinterSetup';
import type { saveQuickPrinter } from './saveQuickPrinter';
import type { PrinterProfile } from '@/services/api';
import type { CheckStockType } from '@/types';

interface PrinterProfileManagerDialogProps {
  open: boolean;
  stockType: CheckStockType;
  profiles: PrinterProfile[];
  selectedProfileId: number | null;
  /** The print window is switching printers or saving numbers; nothing can be chosen until it finishes. */
  busy?: boolean;
  onOpenChange: (open: boolean) => void;
  /**
   * Hands the choice to the print window, which closes this dialog first and
   * shows the switch itself. Nothing here waits on it, so a late answer can't
   * reach a reopened copy of this dialog.
   */
  onSelected: (profile: PrinterProfile) => void;
  setupPending: boolean;
  onSetup: typeof saveQuickPrinter;
  setupError?: string | null;
  /** Return false to stay (for example, to keep unsaved check numbers). */
  onBeforeNavigate?: () => boolean;
}

function stockLabel(stockType: CheckStockType): string {
  if (stockType === 'first_hawaiian_4up') return 'First Hawaiian 4-up check';
  return stockType === 'top_check' ? 'top-of-page check' : 'bottom-of-page check';
}

/**
 * Chooses an existing, calibrated printer for this person. With none for this
 * paper yet, sets one up here with standard alignment; lining a printer up
 * stays on the Check printing setup page.
 */
export function PrinterProfileManagerDialog({
  open,
  stockType,
  profiles,
  selectedProfileId,
  busy = false,
  onOpenChange,
  onSelected,
  setupPending,
  onSetup,
  setupError = null,
  onBeforeNavigate,
}: PrinterProfileManagerDialogProps) {
  // One choice per opening: the first closes the dialog, and nothing else in
  // it can act before it unmounts.
  const actedRef = useRef(false);
  const location = useLocation();

  const selectProfile = (profile: PrinterProfile): void => {
    if (actedRef.current || busy) return;
    actedRef.current = true;
    onOpenChange(false);
    onSelected(profile);
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="dialog-wide dialog-center-mobile flex w-full max-h-[calc(100dvh-2rem)] max-w-xl flex-col overflow-hidden p-0 sm:max-h-[94dvh]" style={{ marginInline: 'auto' }}>
        <DialogHeader className="shrink-0 border-b border-slate-200 bg-slate-950 px-4 py-4 text-white sm:px-6 sm:py-5">
          <DialogTitle className="text-xl text-white">{profiles.length === 0 ? 'Set up a printer' : 'Choose a printer'}</DialogTitle>
          <DialogDescription className="mt-1 text-slate-300">
            {profiles.length === 0 ? `For ${stockLabel(stockType)} paper. Your choice applies only to you.` : `Printers lined up for ${stockLabel(stockType)} paper. Your choice applies only to you.`}
          </DialogDescription>
        </DialogHeader>

        <div className="min-h-0 flex-1 overflow-y-auto p-4 sm:p-6">
          {(busy || setupPending) && <p role="status" className="mb-3 rounded-lg border border-blue-200 bg-blue-50 px-3 py-2 text-xs font-medium text-blue-950">{setupPending ? 'Setting up your printer…' : 'Print checks is switching printers or saving check numbers. You can choose a printer when it finishes.'}</p>}
          <div className="space-y-2">
            {profiles.map((profile) => (
              <div key={profile.id} className={`rounded-xl border p-3 ${selectedProfileId === profile.id ? 'border-blue-300 bg-blue-50' : 'border-slate-200 bg-white'}`}>
                <div className="flex flex-col items-start justify-between gap-3 sm:flex-row sm:items-center">
                  <div className="min-w-0">
                    <p className="truncate text-sm font-semibold text-slate-950">{profile.name}</p>
                    <p className="mt-1 text-xs text-slate-500">X {Number(profile.check_offset_x).toFixed(3)} in · Y {Number(profile.check_offset_y).toFixed(3)} in · Version {profile.lock_version + 1}</p>
                  </div>
                  <Button
                    size="sm"
                    variant={selectedProfileId === profile.id ? 'secondary' : 'outline'}
                    aria-label={selectedProfileId === profile.id ? `${profile.name} selected` : `Use ${profile.name}`}
                    disabled={selectedProfileId === profile.id || busy}
                    onClick={() => selectProfile(profile)}
                  >
                    {selectedProfileId === profile.id ? 'Selected' : 'Use profile'}
                  </Button>
                </div>
                {profile.description && <p className="mt-2 text-xs leading-5 text-slate-600"><span className="font-semibold text-slate-700">Note:</span> {profile.description}</p>}
              </div>
            ))}
            {profiles.length === 0 && <QuickPrinterSetup stockType={stockType} disabled={busy || setupPending} onSave={onSetup} lastError={setupError} />}
          </div>
          <Link
            to={checkPrintingSetupPath(`${location.pathname}${location.search}${location.hash}`)}
            onClick={(event) => { if (onBeforeNavigate && !onBeforeNavigate()) event.preventDefault(); }}
            className="mt-4 inline-flex min-h-11 items-center gap-1.5 text-sm font-semibold text-blue-700 hover:underline"
          >
            Add or adjust a printer on the Check printing setup page <ExternalLink aria-hidden="true" className="h-4 w-4" />
          </Link>
        </div>

        <DialogFooter className="shrink-0 border-t border-slate-200 bg-white px-4 py-3 sm:px-6 sm:py-4">
          <Button variant="outline" onClick={() => onOpenChange(false)}>Done</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
