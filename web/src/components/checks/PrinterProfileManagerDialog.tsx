import { useRef, useState } from 'react';
import { ExternalLink, Printer, Plus } from 'lucide-react';
import { Link } from 'react-router';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import type { PrinterProfile } from '@/services/api';
import type { CheckStockType } from '@/types';

interface PrinterProfileManagerDialogProps {
  open: boolean;
  stockType: CheckStockType;
  profiles: PrinterProfile[];
  selectedProfileId: number | null;
  /** The print window is switching printers or saving numbers; nothing can be chosen until it finishes. */
  busy?: boolean;
  /** What was typed for a printer the server refused to add, to fix and send again. */
  draft?: Partial<PrinterProfile> | null;
  onOpenChange: (open: boolean) => void;
  /**
   * Hands the choice to the print window, which closes this dialog first and
   * shows the switch itself. Nothing here waits on it, so a late answer can't
   * reach a reopened copy of this dialog.
   */
  onSelected: (profile: PrinterProfile) => void;
  /** Creates the printer and chooses it, as one printer switch in the print window. */
  onCreate: (profile: Partial<PrinterProfile>) => void;
  /** Return false to stay (for example, to keep unsaved check numbers). */
  onBeforeNavigate?: () => boolean;
}

function stockLabel(stockType: CheckStockType): string {
  if (stockType === 'first_hawaiian_4up') return 'First Hawaiian 4-up';
  return stockType === 'top_check' ? 'Top check' : 'Bottom check';
}

export function PrinterProfileManagerDialog({
  open,
  stockType,
  profiles,
  selectedProfileId,
  busy = false,
  draft = null,
  onOpenChange,
  onSelected,
  onCreate,
  onBeforeNavigate,
}: PrinterProfileManagerDialogProps) {
  // Print checks mounts this only while it is open, so each opening is its own form.
  const [creating, setCreating] = useState(() => Boolean(draft) || profiles.length === 0);
  const [name, setName] = useState(draft?.name ?? '');
  const [description, setDescription] = useState(draft?.description ?? '');
  const [offsetX, setOffsetX] = useState(String(draft?.check_offset_x ?? 0));
  const [offsetY, setOffsetY] = useState(String(draft?.check_offset_y ?? 0));

  // One action per opening: the first choice closes the dialog, and nothing
  // else in it can act before it unmounts.
  const actedRef = useRef(false);
  const act = (): boolean => {
    if (actedRef.current || busy) return false;
    actedRef.current = true;
    onOpenChange(false);
    return true;
  };

  const selectProfile = (profile: PrinterProfile): void => {
    if (act()) onSelected(profile);
  };

  const createProfile = (): void => {
    if (!name.trim() || !act()) return;
    onCreate({
      name: name.trim(),
      description: description.trim() || null,
      check_stock_type: stockType,
      check_offset_x: Number(offsetX),
      check_offset_y: Number(offsetY),
    });
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="dialog-wide dialog-center-mobile flex w-full max-h-[calc(100dvh-2rem)] max-w-3xl flex-col overflow-hidden p-0 sm:max-h-[94dvh]" style={{ marginInline: 'auto' }}>
        <DialogHeader className="shrink-0 border-b border-slate-200 bg-slate-950 px-4 py-4 text-white sm:px-6 sm:py-5">
          <DialogTitle className="text-xl text-white">Printer profiles</DialogTitle>
          <DialogDescription className="mt-1 text-slate-300">
            Shared calibrations for {stockLabel(stockType)} stock. Your selection is personal; creating a profile makes it available to the payroll team.
          </DialogDescription>
        </DialogHeader>

        <div className="grid min-h-0 flex-1 gap-6 overflow-y-auto p-4 sm:p-6 md:grid-cols-[1fr_0.9fr]">
          <section>
            <div className="flex flex-col items-start justify-between gap-3 sm:flex-row sm:items-center">
              <div>
                <h3 className="text-sm font-semibold text-slate-950">Available profiles</h3>
                <p className="mt-1 text-xs text-slate-500">Choose the physical printer you will use for this package.</p>
              </div>
              <Button size="sm" variant="outline" className="gap-1.5" onClick={() => setCreating(true)} disabled={busy}>
                <Plus className="h-3.5 w-3.5" /> New profile
              </Button>
            </div>
            {busy && <p role="status" className="mt-3 rounded-lg border border-blue-200 bg-blue-50 px-3 py-2 text-xs font-medium text-blue-950">Print checks is switching printers or saving check numbers. You can choose a printer when it finishes.</p>}
            <div className="mt-4 space-y-2">
              {profiles.map((profile) => (
                <div key={profile.id} className={`rounded-xl border p-3 ${selectedProfileId === profile.id ? 'border-blue-300 bg-blue-50' : 'border-slate-200 bg-white'}`}>
                  <div className="flex flex-col items-start justify-between gap-3 sm:flex-row sm:items-center">
                    <div className="min-w-0">
                      <p className="truncate text-sm font-semibold text-slate-950">{profile.name}</p>
                      <p className="mt-1 text-xs text-slate-500">X {Number(profile.check_offset_x).toFixed(3)} in · Y {Number(profile.check_offset_y).toFixed(3)} in · Version {profile.lock_version}</p>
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
                  {profile.description && <p className="mt-2 text-xs leading-5 text-slate-600">{profile.description}</p>}
                </div>
              ))}
              {profiles.length === 0 && (
                <div className="rounded-xl border border-dashed border-slate-300 px-4 py-8 text-center">
                  <Printer className="mx-auto h-6 w-6 text-slate-400" />
                  <p className="mt-2 text-sm font-medium text-slate-700">No profile for this stock yet</p>
                  <p className="mt-1 text-xs text-slate-500">Create one here so the package uses a named, versioned calibration.</p>
                </div>
              )}
            </div>
            <Link to="/check-settings" onClick={(event) => { if (onBeforeNavigate && !onBeforeNavigate()) event.preventDefault(); }} className="mt-4 inline-flex items-center gap-1.5 text-xs font-semibold text-blue-700 hover:underline">
              Open printer calibration and profile library <ExternalLink className="h-3.5 w-3.5" />
            </Link>
          </section>

          <section className={`rounded-2xl border border-slate-200 bg-slate-50 p-4 ${creating ? '' : 'opacity-70'}`}>
            <h3 className="text-sm font-semibold text-slate-950">Create a shared profile</h3>
            <p className="mt-1 text-xs leading-5 text-slate-500">Start at zero offsets. Use positive or negative inches only if this printer needs alignment correction.</p>
            <div className="mt-4 space-y-4">
              <Input label="Profile name" value={name} onChange={(event) => setName(event.target.value)} placeholder="Payroll room LaserJet" disabled={!creating || busy} />
              <Input label="Description (optional)" value={description} onChange={(event) => setDescription(event.target.value)} placeholder="Tray 2, accounting office" disabled={!creating || busy} />
              <Input label="Check stock" value={stockLabel(stockType)} disabled />
              <div className="grid grid-cols-1 gap-3 min-[420px]:grid-cols-2">
                <Input label="Horizontal offset" type="number" step="0.001" min="-2" max="2" value={offsetX} onChange={(event) => setOffsetX(event.target.value)} disabled={!creating || busy} />
                <Input label="Vertical offset" type="number" step="0.001" min="-2" max="2" value={offsetY} onChange={(event) => setOffsetY(event.target.value)} disabled={!creating || busy} />
              </div>
              <p className="text-xs text-slate-500">Offsets are measured in inches. You can manage profiles you create and copy a teammate’s profile when you need your own calibration.</p>
              <Button className="w-full" disabled={!creating || !name.trim() || busy} onClick={createProfile}>
                Create and use profile
              </Button>
            </div>
          </section>
        </div>

        <DialogFooter className="shrink-0 border-t border-slate-200 bg-white px-4 py-3 sm:px-6 sm:py-4">
          <Button variant="outline" onClick={() => onOpenChange(false)}>Done</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
