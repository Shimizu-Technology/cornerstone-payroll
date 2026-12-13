import { useEffect, useRef, useState } from 'react';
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
  // Kept through the exit fade so the title never flashes "0 PIN slips".
  const [shownTitle, setShownTitle] = useState(title);
  if (open && title !== shownTitle) setShownTitle(title);
  const stopPrintRef = useRef<(() => void) | null>(null);
  // Bumped when the slips close, so a copy still pending can't write into the next batch.
  const sessionRef = useRef(0);

  // The print frame holds the plaintext PINs, so it goes as soon as the slips do.
  function wipePrintFrame() {
    stopPrintRef.current?.();
    stopPrintRef.current = null;
  }
  useEffect(() => {
    if (!open) wipePrintFrame();
  }, [open]);
  useEffect(() => wipePrintFrame, []);

  async function handleCopy() {
    const text = list.map((slip) => `${slip.full_name}${slip.worker_code ? ` (worker number ${slip.worker_code})` : ''}: ${pinSlipText(slip.pin)}`).join('\n');
    const session = sessionRef.current;
    try {
      await navigator.clipboard.writeText(text);
      if (session === sessionRef.current) setCopyStatus('Copied. Paste it only where the worker will see it.');
    } catch {
      if (session === sessionRef.current) setCopyStatus('Couldn’t copy. Print the slips instead.');
    }
  }

  function handlePrint() {
    wipePrintFrame();
    stopPrintRef.current = printPinSlips(list);
  }

  function close() {
    wipePrintFrame();
    sessionRef.current += 1;
    setCopyStatus('');
    onClose();
  }

  return (
    // Only Done closes this: a stray backdrop tap would throw away PINs that can't be shown again.
    <Dialog open={open} onOpenChange={() => {}} dismissOnEscape={false}>
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>{shownTitle}</DialogTitle>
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
        <DialogFooter className="gap-2">
          <Button type="button" variant="outline" onClick={() => { void handleCopy(); }}>
            <Copy aria-hidden="true" className="mr-2 h-4 w-4" />Copy
          </Button>
          <Button type="button" variant="outline" onClick={handlePrint}>
            <Printer aria-hidden="true" className="mr-2 h-4 w-4" />Print slips
          </Button>
          <Button type="button" onClick={close}>Done</Button>
        </DialogFooter>
        {/* Below the buttons and always mounted, so the copy result never moves them (UI-07). */}
        <p role="status" aria-live="polite" className="mt-2 min-h-5 text-xs text-neutral-600" data-testid="pin-slip-status">{copyStatus}</p>
      </DialogContent>
    </Dialog>
  );
}
