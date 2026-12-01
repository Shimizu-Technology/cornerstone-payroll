import { useState } from 'react';
import { NumericInput } from '@/components/ui/numeric-input';
import { Button } from '@/components/ui/button';
import type { TaxConfig, TaxConfigBracket } from '@/services/api';

type DraftBracket = {
  min_income: number | null;
  max_income: number | null;
  rate: number | null;
  base_tax?: number | null;
  excess_threshold?: number | null;
};
type Schedule = 'brackets' | 'step2_brackets';
export type DraftFiling = { filing_status: string; standard_deduction: number; brackets: DraftBracket[]; step2_brackets?: DraftBracket[] };

const scheduleLabels = { brackets: 'Standard schedule', step2_brackets: 'Step 2(c) checkbox schedule' };
const fields = {
  min_income: 'At least (A)',
  max_income: 'Less than (B)',
  base_tax: 'Base tax (C)',
  rate: 'Rate (D)',
  excess_threshold: 'Excess over (E)',
} as const;

export function TaxWithholdingEditor({ config, saving, onSave, onCancel }: {
  config: TaxConfig; saving: boolean; onSave: (tables: DraftFiling[]) => void; onCancel: () => void;
}) {
  const worksheet = config.tax_year >= 2027;
  const schedules: Schedule[] = worksheet ? ['brackets', 'step2_brackets'] : ['brackets'];
  const columns: (keyof DraftBracket)[] = worksheet ? Object.keys(fields) as (keyof DraftBracket)[] : ['min_income', 'max_income', 'rate'];
  const [tables, setTables] = useState<DraftFiling[]>(() => ['single', 'married', 'head_of_household'].map(status => {
    const current = config.filing_statuses.find(filing => filing.filing_status === status);
    const draftRows = (rows: TaxConfigBracket[] = []) => rows.map(({ min_income, max_income, rate, base_tax, excess_threshold }) => ({
      min_income, max_income, rate, ...(worksheet ? { base_tax, excess_threshold } : {}),
    }));
    return {
      filing_status: status, standard_deduction: current?.standard_deduction ?? 0,
      brackets: draftRows(current?.brackets),
      ...(worksheet ? { step2_brackets: draftRows(current?.step2_brackets) } : {}),
    };
  }));
  const update = (status: string, change: Partial<DraftFiling>) => setTables(current => current.map(filing => filing.filing_status === status ? { ...filing, ...change } : filing));
  const inputClass = 'w-full min-w-24 rounded border border-neutral-300 p-2 text-base sm:text-sm';
  return <div className="space-y-4">
    <p className="text-sm">Enter annual amounts and decimal rates (0.10 = 10%). Leave the final upper limit empty. Saving keeps the year in draft.</p>
    {tables.map(filing => {
      const status = filing.filing_status.replaceAll('_', ' ');
      return <fieldset key={filing.filing_status} disabled={saving} className="min-w-0 space-y-3 rounded border border-neutral-200 p-3">
        <legend className="px-1 font-medium">{status}</legend>
        <label className="block text-xs font-medium text-neutral-600">{worksheet ? 'Annual worksheet adjustment (standard schedule)' : 'Annual deduction / worksheet adjustment'}
          <NumericInput aria-label={`${status} annual deduction`} min={0} value={filing.standard_deduction} className={inputClass} notifyEmptyOnChange
            onValueChange={value => update(filing.filing_status, { standard_deduction: value ?? 0 })} />
        </label>
        {schedules.map(schedule => {
          const rows = filing[schedule] ?? [];
          const label = `${status} ${scheduleLabels[schedule]}`;
          const updateRows = (next: DraftBracket[]) => update(filing.filing_status, { [schedule]: next });
          return <div className="space-y-2" key={schedule}>
            <div className="overflow-x-auto" tabIndex={0} role="region" aria-label={label}>
              <table className="w-full text-left text-sm">
                <caption className="p-1 text-left font-medium">{scheduleLabels[schedule]}</caption>
                <thead><tr>{columns.map(key => <th key={key} scope="col" className="p-1">{fields[key]}</th>)}<th scope="col"><span className="sr-only">Actions</span></th></tr></thead>
                <tbody>{rows.map((bracket, index) => <tr key={index}>
                  {columns.map(key => <td className="p-1" key={key}>
                    <NumericInput aria-label={`${label} bracket ${index + 1} ${fields[key]}`} min={0} value={bracket[key]} className={inputClass}
                      placeholder={key === 'max_income' ? 'No limit' : undefined} emptyValue={worksheet || key === 'max_income' ? null : 0} notifyEmptyOnChange
                      onValueChange={amount => updateRows(rows.map((row, rowIndex) => rowIndex === index ? { ...row, [key]: amount } : row))} />
                  </td>)}
                  <td><Button variant="ghost" size="sm" aria-label={`Remove ${label} bracket ${index + 1}`} onClick={() => updateRows(rows.filter((_, rowIndex) => rowIndex !== index))}>Remove</Button></td>
                </tr>)}</tbody>
              </table>
            </div>
            <Button variant="outline" size="sm" onClick={() => updateRows([...rows,
              { min_income: rows.at(-1)?.max_income ?? 0, max_income: null, rate: worksheet ? null : 0 },
            ])}>{schedule === 'step2_brackets' ? 'Add Step 2(c) bracket' : 'Add standard bracket'}</Button>
          </div>;
        })}
      </fieldset>;
    })}
    <div className="flex flex-wrap gap-2"><Button disabled={saving} onClick={() => onSave(tables)}>Save draft tables</Button><Button variant="ghost" disabled={saving} onClick={onCancel}>Cancel</Button></div>
  </div>;
}
