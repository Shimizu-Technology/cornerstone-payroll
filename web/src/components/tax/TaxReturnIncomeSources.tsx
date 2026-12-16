import { useState, type FormEvent, type ReactElement } from 'react';
import { Pencil, Plus, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { INCOME_SOURCE_LABELS, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxIncomeSource } from '@/services/tax-practice';
import { ConfirmDialog, TaxDialog } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

const iconButton = 'inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';

interface SourceForm { source_type: string; payer_name: string; notes: string }
const EMPTY: SourceForm = { source_type: 'w2', payer_name: '', notes: '' };

interface Props {
  returnId: number;
  sources: TaxIncomeSource[];
  onChange: (sources: TaxIncomeSource[]) => void;
}

/** The W-2 employers and 1099 payers on a return. Each change shows in the return’s history. */
export function TaxReturnIncomeSources({ returnId, sources, onChange }: Props): ReactElement {
  const [editing, setEditing] = useState<TaxIncomeSource | 'new' | null>(null);
  const [removing, setRemoving] = useState<TaxIncomeSource | null>(null);
  const [form, setForm] = useState<SourceForm>(EMPTY);
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  function open(source: TaxIncomeSource | 'new'): void {
    setFailure(undefined);
    setForm(source === 'new' ? EMPTY : { source_type: source.source_type ?? 'other', payer_name: source.payer_name, notes: source.notes ?? '' });
    setEditing(source);
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!form.payer_name.trim()) {
      setFailure('Enter the employer or payer’s name.');
      return;
    }
    const input = { source_type: form.source_type || null, payer_name: form.payer_name.trim(), notes: form.notes.trim() || null };
    void run(async () => {
      try {
        const saved = editing === 'new' || !editing
          ? await taxPracticeApi.createIncomeSource(returnId, input)
          : await taxPracticeApi.updateIncomeSource(returnId, editing.id, input);
        onChange([...sources.filter((source) => source.id !== saved.id), saved].sort((a, b) => a.id - b.id));
        setEditing(null);
      } catch (error) {
        setFailure(`${validationMessage(error, 'The income source couldn’t be saved.')} Nothing was saved.`);
      }
    });
  }

  function remove(): void {
    if (!removing) return;
    void run(async () => {
      try {
        await taxPracticeApi.deleteIncomeSource(returnId, removing.id);
        onChange(sources.filter((source) => source.id !== removing.id));
        setRemoving(null);
      } catch (error) {
        setFailure(`${validationMessage(error, 'The income source couldn’t be removed.')} Nothing was removed.`);
      }
    });
  }

  return (
    <section aria-labelledby="tax-income-title" className="space-y-3">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h2 id="tax-income-title" className="text-base font-bold text-neutral-950">Income sources</h2>
          <p className="text-sm text-neutral-600">Employers and payers whose W-2s and 1099s go on this return.</p>
        </div>
        <Button type="button" variant="outline" onClick={() => open('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add income source</Button>
      </div>
      {sources.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 px-4 py-6 text-center text-sm text-neutral-600">No income sources yet.</p>
      ) : (
        <ul className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {sources.map((source) => (
            <li key={source.id} className="flex items-center justify-between gap-3 px-4 py-2">
              <span className="min-w-0">
                <span className="block truncate font-semibold text-neutral-950">{source.payer_name}</span>
                <span className="block truncate text-sm text-neutral-600">
                  {INCOME_SOURCE_LABELS[source.source_type ?? 'other'] ?? 'Other income'}{source.notes ? ` · ${source.notes}` : ''}
                </span>
              </span>
              <span className="flex shrink-0">
                <button type="button" className={iconButton} aria-label={`Edit ${source.payer_name}`} onClick={() => open(source)}><Pencil aria-hidden="true" className="h-4 w-4" /></button>
                <button type="button" className={iconButton} aria-label={`Remove ${source.payer_name}`} onClick={() => { setFailure(undefined); setRemoving(source); }}><Trash2 aria-hidden="true" className="h-4 w-4" /></button>
              </span>
            </li>
          ))}
        </ul>
      )}
      {failure && !editing && !removing && <Alert tone="error">{failure}</Alert>}

      <TaxDialog
        open={editing !== null}
        onOpenChange={(next) => { if (!next) setEditing(null); }}
        busy={busy}
        title={editing === 'new' ? 'Add an income source' : 'Edit income source'}
        footer={<>
          <Button type="button" variant="ghost" onClick={() => setEditing(null)} disabled={busy}>Cancel</Button>
          <Button type="submit" form="tax-income-source-form" loading={busy}>Save</Button>
        </>}
      >
        <form id="tax-income-source-form" noValidate onSubmit={submit} className="space-y-3">
          {failure && <Alert tone="error">{failure}</Alert>}
          <Select label="Kind of income" value={form.source_type} onChange={(event) => setForm({ ...form, source_type: event.target.value })}>
            {Object.entries(INCOME_SOURCE_LABELS).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
          </Select>
          <Input label="Employer or payer" autoComplete="off" value={form.payer_name} onChange={(event) => setForm({ ...form, payer_name: event.target.value })} />
          <Input label="Notes (optional)" autoComplete="off" value={form.notes} onChange={(event) => setForm({ ...form, notes: event.target.value })} />
        </form>
      </TaxDialog>

      <ConfirmDialog
        open={removing !== null}
        title={`Remove ${removing?.payer_name ?? 'this income source'}?`}
        description="It comes off this return. The return’s history keeps a record that it was removed."
        confirmLabel="Remove"
        danger
        busy={busy}
        error={removing ? failure : undefined}
        onCancel={() => setRemoving(null)}
        onConfirm={remove}
      />
    </section>
  );
}
