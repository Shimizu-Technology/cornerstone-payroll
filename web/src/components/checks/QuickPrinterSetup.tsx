import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Printer } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { printerProfilesApi, type PrinterProfile } from '@/services/api';
import type { CheckStockType } from '@/types';

/** Printer names are unique across every paper type, so the default names its paper. */
export function defaultPrinterName(stockType: CheckStockType): string {
  if (stockType === 'first_hawaiian_4up') return 'Office printer (First Hawaiian 4-up)';
  return stockType === 'top_check' ? 'Office printer (top check)' : 'Office printer (bottom check)';
}

/** Standard alignment: no nudge either way, the stock's own layout. */
function isStandardAlignment(profile: PrinterProfile): boolean {
  return Number(profile.check_offset_x) === 0
    && Number(profile.check_offset_y) === 0
    && Object.keys(profile.check_layout_config ?? {}).length === 0;
}

interface QuickPrinterSetupProps {
  stockType: CheckStockType;
  /** The print window is busy; nothing can be set up until it finishes. */
  disabled?: boolean;
  /** Called once with the saved printer, to use it straight away. */
  onCreated: (profile: PrinterProfile) => void;
}

/**
 * Sets up a printer with standard alignment from inside the print window,
 * for the first time someone prints on this paper. Lining it up comes later,
 * on the Check printing setup page.
 */
export function QuickPrinterSetup({ stockType, disabled = false, onCreated }: QuickPrinterSetupProps) {
  const auth = useOptionalAuth();
  const [name, setName] = useState(() => defaultPrinterName(stockType));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const mountedRef = useRef(true);
  useEffect(() => () => { mountedRef.current = false; }, []);

  if (auth && !auth.hasCapability('create_printer_profiles')) {
    return (
      <div className="rounded-xl border border-dashed border-slate-300 px-4 py-8 text-center">
        <Printer aria-hidden="true" className="mx-auto h-6 w-6 text-slate-400" />
        <p className="mt-2 text-sm font-medium text-slate-700">No printer is set up for this paper yet</p>
        <p className="mt-1 text-xs text-slate-500">Ask someone who sets up printers to add one on the Check printing setup page, then come back here.</p>
      </div>
    );
  }

  const handleSubmit = async (event: FormEvent<HTMLFormElement>): Promise<void> => {
    event.preventDefault();
    const trimmed = name.trim();
    if (saving || disabled) return;
    if (!trimmed) { setError('Give the printer a name.'); return; }
    setSaving(true);
    setError(null);
    const finish = (profile: PrinterProfile): void => { if (mountedRef.current) onCreated(profile); };
    try {
      const { printer_profile: created } = await printerProfilesApi.create({
        name: trimmed,
        check_stock_type: stockType,
        check_offset_x: 0,
        check_offset_y: 0,
        check_layout_config: {},
      });
      finish(created);
    } catch (err) {
      const status = (err as { status?: unknown } | null)?.status;
      // A refusal (4xx) means nothing was saved. With no answer it may have
      // been: look, and never send the save again on our own.
      if (typeof status === 'number' && status > 0 && status < 500) {
        const message = err instanceof Error ? err.message : '';
        if (mountedRef.current) {
          setError(/already been taken/i.test(message)
            ? `A printer called “${trimmed}” already exists. Give this one another name.`
            : message || 'The printer was not saved.');
        }
        return;
      }
      let saved: PrinterProfile[] | null = null;
      try {
        saved = (await printerProfilesApi.list()).printer_profiles;
      } catch {
        saved = null;
      }
      const sameName = saved?.find((profile) => profile.name.trim().toLowerCase() === trimmed.toLowerCase());
      if (sameName && sameName.check_stock_type === stockType && isStandardAlignment(sameName)) {
        finish(sameName);
        return;
      }
      if (!mountedRef.current) return;
      if (sameName) setError(`We didn't get an answer. A printer called “${sameName.name}” already exists with other settings, so it may not be the one you just set up. Give this one another name.`);
      else if (saved) setError(`We didn't get an answer, and “${trimmed}” isn't saved. Check your connection, then choose Set up this printer again.`);
      else setError(`We didn't get an answer and couldn't check your printers. Close this window and open it again to see whether “${trimmed}” was saved before you try again.`);
    } finally {
      if (mountedRef.current) setSaving(false);
    }
  };

  return (
    <form onSubmit={(event) => void handleSubmit(event)} className="rounded-xl border border-slate-200 bg-slate-50 p-4" aria-labelledby="quick-printer-setup-title">
      <div className="flex items-start gap-3">
        <Printer aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-blue-700" />
        <div className="min-w-0">
          <p id="quick-printer-setup-title" className="text-sm font-semibold text-slate-950">No printer is set up for this paper yet</p>
          <p className="mt-1 text-sm leading-6 text-slate-700">Set one up here with standard alignment and carry on. The checks you picked stay picked.</p>
        </div>
      </div>
      <div className="mt-4">
        <Input
          label="Printer name"
          value={name}
          maxLength={120}
          onChange={(event) => { setName(event.target.value); setError(null); }}
          aria-invalid={error ? 'true' : 'false'}
          helperText="Everyone in your organization can use this printer."
          disabled={saving}
        />
        {error && <p role="alert" className="mt-2 text-sm text-red-700">{error}</p>}
      </div>
      <Button type="submit" className="mt-3 w-full sm:w-auto" loading={saving} loadingLabel="Setting up…" disabled={disabled || saving}>
        Set up this printer
      </Button>
      <p className="mt-3 text-xs leading-5 text-slate-600">If checks print a little off, line this printer up later with a test print on the Check printing setup page.</p>
    </form>
  );
}
