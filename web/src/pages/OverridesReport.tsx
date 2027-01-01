import { useEffect, useState } from 'react';
import { Link, useSearchParams } from 'react-router';
import { Button } from '@/components/ui/button';
import { controlClassName } from '@/components/ui/field-styles';
import { saveBlob } from '@/lib/save-blob';
import { overridesReportApi, type OverrideReportPage } from '@/services/api';

const dateTime = new Intl.DateTimeFormat('en-US', {
  dateStyle: 'medium', timeStyle: 'short', timeZone: 'Pacific/Guam',
});
const filterKeys = ['company_id', 'type', 'status', 'from', 'through', 'include_test_workspaces'] as const;
const control = controlClassName('mt-1 w-full min-w-0');

export default function OverridesReport() {
  const [search, setSearch] = useSearchParams();
  const query = search.toString();
  const [result, setResult] = useState<{ query: string; data?: OverrideReportPage; error?: string }>();
  const [options, setOptions] = useState<Pick<OverrideReportPage, 'clients' | 'types' | 'statuses' | 'from' | 'through'>>();
  const [exporting, setExporting] = useState(false);
  const [exportError, setExportError] = useState('');
  const data = result?.query === query ? result.data : undefined;
  const error = result?.query === query ? result.error : undefined;
  const pageCount = data ? Math.max(1, Math.ceil(data.total / data.per_page)) : 1;

  useEffect(() => {
    let cancelled = false;
    overridesReportApi.list(Object.fromEntries(new URLSearchParams(query))).then((data) => {
      if (cancelled) return;
      setResult({ query, data });
      setOptions({ clients: data.clients, types: data.types, statuses: data.statuses, from: data.from, through: data.through });
    }).catch((cause: unknown) => {
      if (!cancelled) setResult({ query, error: cause instanceof Error ? cause.message : 'Could not load the report.' });
    });
    return () => { cancelled = true; };
  }, [query]);

  function filter(key: typeof filterKeys[number], value: string) {
    const next = new URLSearchParams(search);
    if (value) next.set(key, value);
    else next.delete(key);
    next.delete('page');
    setExportError('');
    setSearch(next);
  }

  function goToPage(page: number) {
    const next = new URLSearchParams(search);
    next.set('page', String(page));
    setSearch(next);
  }

  async function exportCsv() {
    setExporting(true);
    setExportError('');
    try {
      const filters = Object.fromEntries(filterKeys.flatMap((key) => {
        const value = search.get(key);
        return value ? [[key, value]] : [];
      }));
      const file = await overridesReportApi.export(filters);
      saveBlob(file.blob, file.filename ?? 'overrides.csv');
    } catch (cause) {
      setExportError(cause instanceof Error ? cause.message : 'Could not export the report.');
    } finally {
      setExporting(false);
    }
  }

  return (
    <div className="mx-auto max-w-7xl space-y-5 p-4 sm:p-6 lg:p-8">
      <header className="flex flex-wrap items-end justify-between gap-4">
        <div>
          <Link className="text-sm font-medium text-primary-700 underline" to="/reports">Reports</Link>
          <h1 className="mt-1 text-2xl font-bold text-neutral-950">Rules skipped, and who allowed it</h1>
          <p className="text-sm text-neutral-600">Each time someone allowed something Payroll normally stops or warns about: what it was, who allowed it and why.</p>
        </div>
        <Button variant="outline" disabled={!data || exporting} onClick={() => void exportCsv()}>
          {exporting ? 'Exporting…' : 'Export CSV'}
        </Button>
      </header>
      <section aria-label="Report filters" className="grid gap-3 rounded-xl border bg-white p-4 sm:grid-cols-2 xl:grid-cols-5">
        <label className="min-w-0 text-sm font-medium">Client
          <select className={control} value={search.get('company_id') ?? ''} onChange={(event) => filter('company_id', event.target.value)}>
            <option value="">All clients</option>
            {options?.clients.map(({ id, name }) => <option key={id} value={id}>{name}</option>)}
          </select>
        </label>
        <label className="min-w-0 text-sm font-medium">Type
          <select className={control} value={search.get('type') ?? ''} onChange={(event) => filter('type', event.target.value)}>
            <option value="">All types</option>
            {Object.entries(options?.types ?? {}).map(([id, name]) => <option key={id} value={id}>{name}</option>)}
          </select>
        </label>
        <label className="min-w-0 text-sm font-medium">Status
          <select className={control} value={search.get('status') ?? ''} onChange={(event) => filter('status', event.target.value)}>
            <option value="">All statuses</option>
            {Object.entries(options?.statuses ?? {}).map(([id, name]) => <option key={id} value={id}>{name}</option>)}
          </select>
        </label>
        <label className="min-w-0 text-sm font-medium">From
          <input type="date" className={control} value={search.get('from') ?? options?.from ?? ''} onChange={(event) => filter('from', event.target.value)} />
        </label>
        <label className="min-w-0 text-sm font-medium">Through
          <input type="date" className={control} value={search.get('through') ?? options?.through ?? ''} onChange={(event) => filter('through', event.target.value)} />
        </label>
        <label className="flex min-h-10 items-center gap-2 text-sm font-medium sm:col-span-2">
          <input type="checkbox" checked={search.get('include_test_workspaces') === 'true'}
            onChange={(event) => {
              const next = new URLSearchParams(search);
              next.delete('company_id');
              next.delete('page');
              if (event.target.checked) next.set('include_test_workspaces', 'true');
              else next.delete('include_test_workspaces');
              setExportError('');
              setSearch(next);
            }} />
          Include practice clients
        </label>
      </section>
      {exportError && <p role="alert" className="text-sm text-red-800">{exportError}</p>}
      {error && <p role="alert" className="text-sm text-red-800">{error}</p>}
      {!data && !error && <p role="status" className="text-sm text-neutral-600">Loading…</p>}
      {data && (
        <section aria-label="Override results" className="space-y-3">
          <p role="status" className="text-sm text-neutral-600">{data.total === 1 ? '1 record' : `${data.total} records`}</p>
          {data.rows.length === 0 && (
            <div className="rounded-xl border bg-white p-4 text-sm text-neutral-700">
              <p className="font-semibold text-neutral-950">Nothing was skipped in these dates.</p>
              <p className="mt-1">To see more, pick earlier dates, or choose All clients and All types.</p>
            </div>
          )}
          {data.rows.length > 0 && (
            <div className="rounded-xl border bg-white">
            <div aria-hidden="true" className="hidden gap-3 border-b bg-neutral-50 px-4 py-2 text-xs font-semibold text-neutral-700 lg:grid lg:grid-cols-[1.2fr_1.3fr_2fr_1fr]">
              <span>Client and rule</span><span>What was allowed, and by who</span><span>Why</span><span>Status</span>
            </div>
            <ul className="divide-y">
              {data.rows.map((row) => (
                <li key={row.id} className="grid min-w-0 gap-3 p-4 text-sm [overflow-wrap:anywhere] lg:grid-cols-[1.2fr_1.3fr_2fr_1fr]">
                  <div>
                    <p className="font-semibold text-neutral-950">{row.client}</p>
                    <p className="text-neutral-600">{data.types[row.type]}</p>
                    {row.path && <Link className="mt-2 inline-block font-medium text-primary-700 underline" to={row.path}
                      aria-label={`Open record for ${row.client}, ${row.description}`}>Open record</Link>}
                  </div>
                  <div>
                    <p className="font-medium">{row.description}</p>
                    <p className="mt-1 text-neutral-600">{row.actor ? `Allowed by ${row.actor}` : 'Who allowed it wasn’t recorded'}</p>
                    <time className="text-neutral-600" dateTime={row.occurred_at}>{dateTime.format(new Date(row.occurred_at))} ChST</time>
                  </div>
                  <div>
                    <p className="font-medium lg:hidden">Why</p>
                    <p className="whitespace-pre-wrap text-neutral-700">{row.reason || 'No reason was written down'}</p>
                  </div>
                  <div>
                    <p className={row.status === 'needs_review' ? 'font-semibold text-amber-900' : 'font-semibold'}>{data.statuses[row.status]}</p>
                    {row.expires_on && <p className="mt-1 text-neutral-600">Expires {row.expires_on}</p>}
                    {row.second_reviewed_at && <p className="mt-1 text-neutral-600">
                      {row.second_reviewer} · {dateTime.format(new Date(row.second_reviewed_at))} ChST
                    </p>}
                  </div>
                </li>
              ))}
            </ul>
            </div>
          )}
          {(pageCount > 1 || data.page > 1) && (
            <nav aria-label="Override pages" className="flex flex-wrap items-center gap-3 text-sm">
              <Button variant="outline" disabled={data.page <= 1} onClick={() => goToPage(data.page - 1)}>Previous</Button>
              <span>Page {data.page} of {pageCount}</span>
              <Button variant="outline" disabled={data.page >= pageCount} onClick={() => goToPage(data.page + 1)}>Next</Button>
            </nav>
          )}
        </section>
      )}
    </div>
  );
}
