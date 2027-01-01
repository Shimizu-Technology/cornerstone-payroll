import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { taxClientPath } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { taxPracticeApi, type TaxClientMatch, type TaxClientSummary, type TaxClientType, type TaxPersonReference } from '@/services/tax-practice';

/** "Nobody yet", "Me", the person already chosen, plus any known staff members from the workspace. */
export function PersonSelect({ label, value, current, userId, onChange, people = [], disabled = false, ariaLabel }: {
  label?: string;
  value: string;
  current?: TaxPersonReference | null;
  userId: number;
  onChange: (value: string) => void;
  people?: TaxPersonReference[];
  disabled?: boolean;
  ariaLabel?: string;
}): ReactElement {
  const seen = new Map<number, string>();
  people.forEach((person) => {
    if (person.id && person.id !== userId && !seen.has(person.id)) seen.set(person.id, person.name);
  });
  if (current?.id && current.id !== userId && !seen.has(current.id)) {
    seen.set(current.id, current.name);
  }
  const meRecord = (current?.id === userId ? current : null) ?? people.find((person) => person.id === userId) ?? null;
  const others = Array.from(seen.entries())
    .map(([id, name]) => ({ id, name }))
    .sort((a, b) => a.name.localeCompare(b.name));

  return (
    <Select label={label} aria-label={ariaLabel} value={value} disabled={disabled} onChange={(event) => onChange(event.target.value)}>
      <option value="">Nobody yet</option>
      <option value={userId}>{meRecord ? `${meRecord.name} (Me)` : 'Me'}</option>
      {others.map((person) => <option key={person.id} value={person.id}>{person.name}</option>)}
    </Select>
  );
}

function ClientDetails({ client }: { client: TaxClientSummary }): ReactElement | null {
  const details = [client.business_name !== client.display_name && client.business_name, client.phone].filter(Boolean).join(' · ');
  return details ? <span className="block truncate text-xs font-normal text-neutral-600">{details}</span> : null;
}

/** Searches active Tax clients; once one is chosen it shows with a way to change it. */
export function ClientPicker({ value, name, onPick, error, label = 'Client', emptyHint = 'No active client matches. Add the client first, then create the return.', clientType, eligible, showDetails = false, wrapName = false }: {
  value: number | null; name: string; onPick: (client: TaxClientSummary | null) => void; error?: string; label?: string; emptyHint?: string;
  /** Only this kind of client. */
  clientType?: TaxClientType;
  /** Leaves out clients that can't be chosen here (the server still checks). */
  eligible?: (client: TaxClientSummary) => boolean;
  /** Adds each client's business and phone, to tell two people with one name apart. */
  showDetails?: boolean;
  wrapName?: boolean;
}): ReactElement {
  const [query, setQuery] = useState('');
  const [results, setResults] = useState<TaxClientSummary[]>();
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    if (value) return;
    const controller = new AbortController();
    const timer = globalThis.setTimeout(() => {
      setFailed(false);
      taxPracticeApi.listClients({ q: query.trim(), archived: 'active', client_type: clientType, per_page: 8 }, controller.signal)
        .then((page) => setResults(eligible ? page.items.filter(eligible) : page.items))
        .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    }, query ? 250 : 0);
    return () => { globalThis.clearTimeout(timer); controller.abort(); };
  }, [query, value, clientType, eligible]);

  if (value) {
    return (
      <div className="flex min-h-11 items-center justify-between gap-3 rounded-xl border border-neutral-200 bg-neutral-50 px-3.5 py-2">
        <span className="min-w-0">
          <span className="block text-xs font-semibold text-neutral-600">{label}</span>
          <span className={cn('block text-sm font-semibold text-neutral-950', wrapName ? '[overflow-wrap:anywhere]' : 'truncate')}>{name || 'Chosen client'}</span>
        </span>
        <Button type="button" variant="ghost" onClick={() => onPick(null)}>Change</Button>
      </div>
    );
  }
  return (
    <div className="space-y-2">
      <Input label={label} type="search" placeholder="Search by name, business, email or phone" value={query} error={error} onChange={(event) => setQuery(event.target.value)} />
      {failed ? (
        <p className="text-sm text-danger-700">Clients couldn’t be searched. Check your connection and type again.</p>
      ) : results && results.length === 0 ? (
        <p className="text-sm text-neutral-600">{emptyHint}</p>
      ) : results ? (
        <ul aria-label="Matching clients" className="max-h-56 divide-y divide-neutral-200 overflow-y-auto rounded-xl border border-neutral-200">
          {results.map((client) => (
            <li key={client.id}>
              <button type="button" className="flex min-h-11 w-full items-center px-3.5 text-left text-sm font-semibold text-neutral-900 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300" onClick={() => onPick(client)}>
                <span className="min-w-0 py-1.5">
                  <span className="block truncate">{client.display_name}</span>
                  {showDetails && <ClientDetails client={client} />}
                </span>
              </button>
            </li>
          ))}
        </ul>
      ) : null}
    </div>
  );
}

/** The firm already has someone by this name, phone or business: use them, or say it's someone else. */
export function KnownClients({ message, matches, name, busy, onUse, onAddAnother }: {
  message: string; matches: TaxClientMatch[]; name: string; busy: boolean; onUse: (match: TaxClientMatch) => void; onAddAnother: () => void;
}): ReactElement {
  return (
    <Alert role="alert" className="space-y-3">
      <p><span className="font-semibold">{message}</span> Nothing was saved yet.</p>
      <ul aria-label="Clients we have" className="space-y-2">
        {matches.map((match) => (
          <li key={match.id} className="flex flex-col gap-2 rounded-xl border border-warning-200 bg-white p-3 sm:flex-row sm:items-center sm:justify-between">
            <span className="min-w-0">
              <span className="block break-words font-semibold text-neutral-950">{match.name}</span>
              <span className="block break-words text-xs text-neutral-600">
                {[match.business_name !== match.name && match.business_name, match.phone, match.archived && 'Archived'].filter(Boolean).join(' · ') || 'No phone saved'}
              </span>
            </span>
            {match.archived ? (
              <Link to={taxClientPath(match.id)} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-4">
                Open to make active
              </Link>
            ) : (
              <Button type="button" variant="outline" disabled={busy} onClick={() => onUse(match)}>Use this client</Button>
            )}
          </li>
        ))}
      </ul>
      <Button type="button" variant="outline" wrap disabled={busy} onClick={onAddAnother}>It’s someone else. Add another {name}</Button>
    </Alert>
  );
}
