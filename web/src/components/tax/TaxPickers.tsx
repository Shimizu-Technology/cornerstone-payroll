import { useEffect, useState, type ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { taxPracticeApi, type TaxClientSummary, type TaxPersonReference } from '@/services/tax-practice';

/** "Nobody yet", "Me", or the person already chosen: the Tax staff list isn’t open to every role. */
export function PersonSelect({ label, value, current, userId, onChange }: {
  label: string; value: string; current?: TaxPersonReference | null; userId: number; onChange: (value: string) => void;
}): ReactElement {
  const other = current?.id && current.id !== userId ? current : null;
  return (
    <Select label={label} value={value} onChange={(event) => onChange(event.target.value)}>
      <option value="">Nobody yet</option>
      <option value={userId}>Me</option>
      {other && <option value={other.id ?? ''}>{other.name}</option>}
    </Select>
  );
}

/** Searches active Tax clients; once one is chosen it shows with a way to change it. */
export function ClientPicker({ value, name, onPick, error, label = 'Client', emptyHint = 'No active client matches. Add the client first, then create the return.' }: {
  value: number | null; name: string; onPick: (client: TaxClientSummary | null) => void; error?: string; label?: string; emptyHint?: string;
}): ReactElement {
  const [query, setQuery] = useState('');
  const [results, setResults] = useState<TaxClientSummary[]>();
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    if (value) return;
    const controller = new AbortController();
    const timer = globalThis.setTimeout(() => {
      setFailed(false);
      taxPracticeApi.listClients({ q: query.trim(), archived: 'active', per_page: 8 }, controller.signal)
        .then((page) => setResults(page.items))
        .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    }, query ? 250 : 0);
    return () => { globalThis.clearTimeout(timer); controller.abort(); };
  }, [query, value]);

  if (value) {
    return (
      <div className="flex min-h-11 items-center justify-between gap-3 rounded-xl border border-neutral-200 bg-neutral-50 px-3.5 py-2">
        <span className="min-w-0">
          <span className="block text-xs font-semibold text-neutral-600">{label}</span>
          <span className="block truncate text-sm font-semibold text-neutral-950">{name || 'Chosen client'}</span>
        </span>
        <Button type="button" variant="ghost" onClick={() => onPick(null)}>Change</Button>
      </div>
    );
  }
  return (
    <div className="space-y-2">
      <Input label={label} type="search" placeholder="Search by name or email" value={query} error={error} onChange={(event) => setQuery(event.target.value)} />
      {failed ? (
        <p className="text-sm text-danger-700">Clients couldn’t be searched. Check your connection and type again.</p>
      ) : results && results.length === 0 ? (
        <p className="text-sm text-neutral-600">{emptyHint}</p>
      ) : results ? (
        <ul aria-label="Matching clients" className="max-h-56 divide-y divide-neutral-200 overflow-y-auto rounded-xl border border-neutral-200">
          {results.map((client) => (
            <li key={client.id}>
              <button type="button" className="flex min-h-11 w-full items-center px-3.5 text-left text-sm font-semibold text-neutral-900 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300" onClick={() => onPick(client)}>
                <span className="truncate">{client.display_name}</span>
              </button>
            </li>
          ))}
        </ul>
      ) : null}
    </div>
  );
}
