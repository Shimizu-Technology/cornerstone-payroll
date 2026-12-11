import { useState, type ReactElement } from 'react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { ADDRESS_LINE_LABELS, type YearEndAddressChange, type YearEndSsaAddress } from '@/lib/year-end';
import { useStillMounted } from './useStillMounted';

/** SSA EFW2 Location and Delivery Address fields hold 22 characters each. */
export const SSA_ADDRESS_WIDTH = 22;


/** Collapses runs of whitespace and trims, as the server does before saving and counting. */
function squish(value: string): string {
  return value.replace(/\s+/g, ' ').trim();
}

/** Each stored line next to what the W-2 e-file writes for it. */
export function AddressChangeList({ changes }: { changes: YearEndAddressChange[] }): ReactElement {
  return (
    <ul className="space-y-2 text-sm">
      {changes.map((change) => {
        const tooLong = change.after.length > SSA_ADDRESS_WIDTH;
        return (
          <li key={change.field} className="min-w-0">
            <p className="text-xs font-semibold text-neutral-600">{ADDRESS_LINE_LABELS[change.field]}</p>
            <p className="flex flex-wrap items-baseline gap-x-2 gap-y-1">
              <span className="text-neutral-700 [overflow-wrap:anywhere]">{change.before || 'Blank'}</span>
              <span aria-hidden="true" className="text-neutral-500">→</span>
              <span className="sr-only">e-file writes</span>
              <span className="font-mono text-neutral-950 [overflow-wrap:anywhere]">{change.after}</span>
              {tooLong ? (
                <Badge variant="danger">Too long: {change.after.length} of {SSA_ADDRESS_WIDTH}</Badge>
              ) : (
                <Badge variant={change.source === 'ssa_address' ? 'info' : 'default'}>
                  {change.source === 'ssa_address' ? 'Address for SSA filing' : 'USPS abbreviation'}
                </Badge>
              )}
            </p>
          </li>
        );
      })}
    </ul>
  );
}

/** The short street lines the W-2 e-file uses in place of the stored ones. Blank keeps the stored line. */
export function SsaAddressForm({ name, initial, onSave, onCancel }: {
  name: string;
  initial: YearEndSsaAddress;
  /** Only the lines staff changed, so two open forms for one person don't undo each other. Blank clears a line. */
  onSave: (values: Partial<Record<keyof YearEndSsaAddress, string>>) => Promise<void>;
  onCancel?: () => void;
}): ReactElement {
  const [values, setValues] = useState({
    ssa_address_line1: initial.ssa_address_line1 ?? '',
    ssa_address_line2: initial.ssa_address_line2 ?? '',
  });
  // What the form opened with: a refresh after another form saves must not make this form's untouched line look changed.
  const [opened] = useState(initial);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const stillMounted = useStillMounted();
  const field = (key: keyof typeof values, label: string) => (
    <Input
      label={label}
      value={values[key]}
      onChange={(event) => setValues((current) => ({ ...current, [key]: event.target.value }))}
      maxLength={SSA_ADDRESS_WIDTH}
      helperText={`${squish(values[key]).length} of ${SSA_ADDRESS_WIDTH} characters`}
      disabled={saving}
      autoComplete="off"
    />
  );

  return (
    <form
      aria-label={`Address for SSA filing for ${name}`}
      className="mt-3 space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/70 p-3"
      onSubmit={async (event) => {
        event.preventDefault();
        setSaving(true);
        setError(null);
        try {
          const changed = (Object.keys(values) as (keyof typeof values)[])
            .filter((key) => squish(values[key]) !== squish(opened[key] ?? ''))
            .map((key) => [key, squish(values[key])]);
          await onSave(Object.fromEntries(changed));
        } catch (err) {
          if (stillMounted()) setError(err instanceof Error ? err.message : 'Could not save the address for SSA filing.');
        } finally {
          if (stillMounted()) setSaving(false);
        }
      }}
    >
      <p className="text-sm text-neutral-700">
        Used only in the SSA W-2 e-file. The stored address and printed W-2s don&rsquo;t change. Leave a line blank to use the stored line.
      </p>
      <div className="grid gap-3 sm:grid-cols-2">
        {field('ssa_address_line1', 'Street address for SSA filing')}
        {field('ssa_address_line2', 'Address line 2 for SSA filing')}
      </div>
      {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
      <div className="flex flex-col gap-2 sm:flex-row">
        <Button type="submit" size="sm" loading={saving} loadingLabel="Saving…">Save address for SSA filing</Button>
        {onCancel && <Button type="button" size="sm" variant="ghost" onClick={onCancel} disabled={saving}>Cancel</Button>}
      </div>
    </form>
  );
}
