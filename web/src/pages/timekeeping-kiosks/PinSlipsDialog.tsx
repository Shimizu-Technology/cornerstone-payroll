import { useState } from 'react';
import { Copy, Printer } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import type { KioskPinSlip } from '@/services/timekeeping-kiosks';
import { formatPin, pinSlipText, printPinSlips } from './kiosk-admin';

interface PinSlipsDialogProps {
  slips: KioskPinSlip[] | null;
  onClose: () => void;
}

// The PINs are shown once (spec 6.2). They live only in the parent's state,
// which is cleared when this closes; nothing is written to browser storage.
export function PinSlipsDialog({ slips, onClose }: PinSlipsDialogProps) {
  const [copyStatus, setCopyStatus] = useState('');
  const open = Boolean(slips && slips.length > 0);
  const list = slips ?? [];
  const title = list.length === 1 ? `PIN slip for ${list[0].full_name}` : `${list.length} PIN slips`;

  async function handleCopy() {
    const text = list.map((slip) => `${slip.full_name}${slip.worker_code ? ` (worker number ${slip.worker_code})` : ''}: ${pinSlipText(slip.pin)}`).join('\n');
    try {
      await navigator.clipboard.writeText(text);
      setCopyStatus('Copied. Paste it only where the worker will see it.');
    } catch {
      setCopyStatus('Couldn’t copy. Print the slips instead.');
    }
  }

  function close() {
    setCopyStatus('');
    onClose();
  }

  return (
    <Dialog open={open} onOpenChange={(next) => { if (!next) close(); }} dismissOnEscape={false}>
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>
            Shown once. Print or copy {list.length === 1 ? 'it' : 'them'} now and hand each slip to its worker. After you close this, only a reset makes a new PIN.
          </DialogDescription>
        </DialogHeader>
        <ul className="mt-4 max-h-[50dvh] space-y-3 overflow-y-auto" aria-label="PIN slips">
          {list.map((slip) => (
            <li key={`${slip.employee_id}-${slip.credential_id ?? ''}`} className="rounded-lg border border-dashed border-neutral-400 p-3">
              <p className="font-semibold text-neutral-900">{slip.full_name}</p>
              {slip.worker_code && <p className="text-xs text-neutral-600">Worker number {slip.worker_code}</p>}
              <p className="mt-2 text-sm text-neutral-800">
                Your time clock PIN: <span className="font-mono text-lg font-bold tracking-widest">{formatPin(slip.pin)}</span>. Keep it private. If you forget it, ask your manager.
              </p>
            </li>
          ))}
        </ul>
        {/* Reserved so the copy result never moves the buttons (UI-07). */}
        <p role="status" aria-live="polite" className="mt-3 min-h-5 text-xs text-neutral-600" data-testid="pin-slip-status">{copyStatus}</p>
        <DialogFooter className="gap-2">
          <Button type="button" variant="outline" onClick={() => { void handleCopy(); }}>
            <Copy aria-hidden="true" className="mr-2 h-4 w-4" />Copy
          </Button>
          <Button type="button" variant="outline" onClick={() => printPinSlips(list)}>
            <Printer aria-hidden="true" className="mr-2 h-4 w-4" />Print slips
          </Button>
          <Button type="button" onClick={close}>Done</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
