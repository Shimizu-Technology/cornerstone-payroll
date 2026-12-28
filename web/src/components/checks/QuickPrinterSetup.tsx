import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Printer } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { useOptionalAuth } from '@/contexts/AuthContext';
import type { PrinterProfile } from '@/services/api';
import { saveQuickPrinter } from './saveQuickPrinter';
import type { CheckStockType } from '@/types';

/** Printer names are unique across every paper type, so the default names its paper. */
function defaultPrinterName(stockType: CheckStockType): string {
  if (stockType === 'first_hawaiian_4up') return 'Office printer (First Hawaiian 4-up)';
  return stockType === 'top_check' ? 'Office printer (top check)' : 'Office printer (bottom check)';
}

interface QuickPrinterSetupProps {
  stockType: CheckStockType;
  /** The print window is busy; nothing can be set up until it finishes. */
  disabled?: boolean;
  /** Called once with the saved printer, to use it straight away. */
  onCreated?: (profile: PrinterProfile) => void;
  onSave?: typeof saveQuickPrinter;
  /** Why the last try failed, when it failed after this form was closed. */
  lastError?: string | null;
}

/**
 * Sets up a printer with standard alignment from inside the print window,
 * for the first time someone prints on this paper. Lining it up comes later,
 * on the Check printing setup page.
 */
export function QuickPrinterSetup({ stockType, disabled = false, onCreated, onSave = saveQuickPrinter, lastError = null }: QuickPrinterSetupProps) {
  const auth = useOptionalAuth();
  const [name, setName] = useState(() => defaultPrinterName(stockType));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(lastError);
  // A try started before this form was reopened can still fail while it's open.
  const [shownLastError, setShownLastError] = useState(lastError);
  if (lastError !== shownLastError) {
    setShownLastError(lastError);
    if (lastError) setError(lastError);
  }
  const mountedRef = useRef(false);
  useEffect(() => {
    mountedRef.current = true;
    return () => { mountedRef.current = false; };
  }, []);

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
    try {
      const profile = await onSave(stockType, trimmed);
      if (mountedRef.current) onCreated?.(profile);
    } catch (err) {
      if (mountedRef.current) setError(err instanceof Error ? err.message : 'The printer was not saved.');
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
          <p className="mt-1 text-sm leading-6 text-slate-700">Set one up here with standard alignment and carry on. Checks you picked stay picked if their details are still the same.</p>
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
          disabled={disabled || saving}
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
