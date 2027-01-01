import { useEffect, useRef, useState } from 'react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { employeesApi, type RevealableTaxId } from '@/services/api';

interface SavedTaxIdFieldProps {
  id: string;
  employeeId: number;
  companyId: number;
  field: RevealableTaxId;
  /** "Social Security number", for the button names. */
  name: string;
  lastFour: string;
  format: (digits: string) => string;
  /** What a refused save said about this field. */
  saveError?: string;
  onChange: () => void;
}

/**
 * A saved tax ID on the staff edit page: last four only. Show asks the server
 * for the whole number, which records who looked. The number stays in this
 * component and goes away with it, so it can never be saved by accident.
 */
export function SavedTaxIdField({ id, employeeId, companyId, field, name, lastFour, format, saveError, onChange }: SavedTaxIdFieldProps) {
  const [number, setNumber] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string>();
  const requestRef = useRef<AbortController | null>(null);

  useEffect(() => {
    // A page the browser keeps for Back must not come back with the number on it.
    const forget = (): void => {
      requestRef.current?.abort();
      setNumber(null);
      setLoading(false);
    };
    window.addEventListener('pagehide', forget);
    return () => {
      window.removeEventListener('pagehide', forget);
      requestRef.current?.abort();
    };
  }, []);

  const show = async (): Promise<void> => {
    if (loading) return;
    const controller = new AbortController();
    requestRef.current = controller;
    setLoading(true);
    setError(undefined);
    try {
      const { data } = await employeesApi.revealTaxId(employeeId, field, companyId, controller.signal);
      if (!controller.signal.aborted) setNumber(format(data.tax_id));
    } catch (err) {
      if (!controller.signal.aborted) setError(err instanceof Error ? err.message : `Could not show the ${name}. Try again.`);
    } finally {
      if (!controller.signal.aborted) setLoading(false);
    }
  };

  const mask = field === 'ssn' ? '•••-••-' : '••-•••';
  return (
    <div className="flex max-w-md flex-wrap items-start gap-2 [&>div]:min-w-36 [&>div]:flex-1">
      <Input id={id} name={field} readOnly value={number ?? `${mask}${lastFour}`} error={error ?? saveError} autoComplete="off" />
      <Button type="button" variant="outline" className="min-h-11 shrink-0" aria-controls={id} aria-busy={loading}
        aria-label={`${number ? 'Hide' : 'Show'} ${name}`} onClick={() => (number ? setNumber(null) : void show())}>
        {number ? 'Hide' : loading ? 'Showing…' : 'Show'}
      </Button>
      <Button type="button" variant="outline" className="min-h-11 shrink-0" aria-label={`Change ${name}`} onClick={onChange}>
        Change
      </Button>
    </div>
  );
}
