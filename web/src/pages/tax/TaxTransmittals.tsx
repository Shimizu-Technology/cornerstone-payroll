import { useCallback, useEffect, useMemo, useState, type ReactElement } from 'react';
import { Link, useNavigate, useSearchParams } from 'react-router';
import { ChevronLeft, ChevronRight, FilePlus2, Search, X } from 'lucide-react';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { TransmittalFormDialog } from '@/components/tax/transmittals/TransmittalFormDialog';
import { TransmittalStatusBadge } from '@/components/tax/transmittals/TransmittalStatusBadge';
import { transmittalProblem } from '@/components/tax/transmittals/transmittalCopy';
import { returnLabel } from '@/components/tax/daily/dailyCopy';
import { formatDate } from '@/lib/display-date';
import { featureUnavailable, formatCents, taxClientPath, taxReturnPath, taxTransmittalPath, TRANSMITTAL_STATUS_LABELS } from '@/lib/tax-practice';
import { taxPracticeApi, type Paged } from '@/services/tax-practice';
import { taxWorkApi, type TransmittalStatus, type TransmittalSummary } from '@/services/tax-practice-work';

const PER_PAGE = 50;
const STATUSES: TransmittalStatus[] = ['draft', 'sent', 'acknowledged'];
/** The quick views: Open (draft and sent, the default) hides what the client already acknowledged. */
type TransmittalView = 'open' | 'acknowledged' | 'all';

function positiveId(value: string | null): number | undefined {
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : undefined;
}

/**
 * Numbered Tax transmittals (PREFIX-YYYY-NNNN): what was handed to or
 * received from each client, with its status. Filters live in the URL.
 */
export function TaxTransmittals(): ReactElement {
  const navigate = useNavigate();
  const [params, setParams] = useSearchParams();
  const query = params.get('q') ?? '';
  const rawStatus = params.get('status');
  const status = STATUSES.includes(rawStatus as TransmittalStatus) ? rawStatus as TransmittalStatus : undefined;
  const view: TransmittalView = rawStatus === 'all' ? 'all' : status === 'acknowledged' ? 'acknowledged' : 'open';
  // Draft only or Sent only narrows the Open view (from More filters).
  const openStatus = status === 'draft' || status === 'sent' ? status : undefined;
  const apiStatus: TransmittalStatus | 'open' | undefined = view === 'all' ? undefined : view === 'acknowledged' ? 'acknowledged' : openStatus ?? 'open';
  const clientId = positiveId(params.get('client'));
  const returnId = positiveId(params.get('return'));
  const page = positiveId(params.get('page')) ?? 1;
  const creating = params.get('new') === '1';
  const [searchText, setSearchText] = useState(query);
  const [result, setResult] = useState<Paged<TransmittalSummary>>();
  const [loadError, setLoadError] = useState<string>();
  const [unavailable, setUnavailable] = useState(false);
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);
  const [lookedUpClient, setLookedUpClient] = useState<{ id: number; name: string }>();

  const setParam = useCallback((updates: Record<string, string | null>, replace = true) => {
    setParams((current) => {
      const next = new URLSearchParams(current);
      Object.entries(updates).forEach(([key, value]) => (value ? next.set(key, value) : next.delete(key)));
      return next;
    }, { replace });
  }, [setParams]);

  useEffect(() => { setSearchText(query); }, [query]);
  useEffect(() => {
    if (searchText.trim() === query) return;
    const timer = globalThis.setTimeout(() => setParam({ q: searchText.trim() || null, page: null }), 300);
    return () => globalThis.clearTimeout(timer);
  }, [searchText, query, setParam]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    taxWorkApi.listTransmittals({ q: query || undefined, status: apiStatus, tax_client_id: clientId, tax_return_id: returnId, page, per_page: PER_PAGE }, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setResult(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) {
          setUnavailable(true);
          return;
        }
        setResult(undefined);
        setLoadError(transmittalProblem(error, 'Transmittals couldn’t be loaded.'));
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [query, apiStatus, clientId, returnId, page, attempt]);

  const filtered = Boolean(query || openStatus || clientId || returnId);
  const pageCount = result ? Math.max(1, Math.ceil(result.total / PER_PAGE)) : 1;
  const listedClientName = clientId ? result?.items.find((item) => item.tax_client_id === clientId)?.client_display_name : undefined;
  const clientName = listedClientName ?? (lookedUpClient && lookedUpClient.id === clientId ? lookedUpClient.name : undefined);

  // Opened from a client or return page ("Hand over documents"): the client may have no transmittals yet, so
  // its name comes from the client record.
  useEffect(() => {
    if (!creating || !clientId || listedClientName || lookedUpClient?.id === clientId) return;
    const controller = new AbortController();
    taxPracticeApi.getClient(clientId, controller.signal)
      .then((found) => { if (!controller.signal.aborted) setLookedUpClient({ id: clientId, name: found.display_name }); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [creating, clientId, listedClientName, lookedUpClient?.id]);
  // Always the filtered client, even before its name is known (it has no
  // transmittals yet), so a new transmittal never picks up another client's
  // saved draft.
  const startClient = useMemo(() => (clientId ? { id: clientId, name: clientName ?? '' } : null), [clientId, clientName]);
  const clearFilters = () => {
    setSearchText('');
    setParams(view === 'open' ? new URLSearchParams() : new URLSearchParams({ status: rawStatus ?? '' }), { replace: true });
  };

  if (unavailable) {
    return (
      <div className="mx-auto max-w-6xl">
        <section className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-8">
          <h1 className="text-lg font-bold text-neutral-950">Transmittals aren’t available yet</h1>
          <p className="mt-2 text-sm leading-6 text-neutral-700">This part of Tax Practice is still being switched on for your organization. Nothing is lost; check back after the next update.</p>
        </section>
      </div>
    );
  }

  return (
    <div className="mx-auto max-w-6xl space-y-5">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Transmittals</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
            A signed list of what you handed a client (documents, forms, checks), printed as a PDF. All dates and times are Guam time.
          </p>
        </div>
        <Button type="button" onClick={() => setParam({ new: '1' }, false)}><FilePlus2 aria-hidden="true" className="mr-2 h-4 w-4" />New transmittal</Button>
      </div>

      {clientId && (
        <Alert tone="info" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
          <span>Showing transmittals for <Link to={taxClientPath(clientId)} className="font-semibold text-primary-800 underline underline-offset-4">{clientName ?? 'one client'}</Link>.</span>
          <Button type="button" variant="outline" onClick={() => setParam({ client: null, page: null })}>Show every client</Button>
        </Alert>
      )}

      <div className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-3 sm:p-4">
        <div className="relative min-w-0">
          <Search aria-hidden="true" className="pointer-events-none absolute left-3.5 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
          <Input aria-label="Search transmittals" type="search" placeholder="Search by number or client" className="pl-10" value={searchText} onChange={(event) => setSearchText(event.target.value)} />
        </div>
        <FilterChipRow
          ariaLabel="Which transmittals"
          activeMoreCount={openStatus ? 1 : 0}
          moreFilters={view === 'open' ? (
            <div className="sm:w-56">
              <Select label="Only" value={openStatus ?? ''} onChange={(event) => setParam({ status: event.target.value || null, page: null })}>
                <option value="">Drafts and sent</option>
                <option value="draft">{TRANSMITTAL_STATUS_LABELS.draft} only</option>
                <option value="sent">{TRANSMITTAL_STATUS_LABELS.sent} only</option>
              </Select>
            </div>
          ) : undefined}
        >
          <FilterChip label="Open" active={view === 'open'} onClick={() => setParam({ status: null, page: null })} />
          <FilterChip label="Acknowledged" active={view === 'acknowledged'} onClick={() => setParam({ status: 'acknowledged', page: null })} />
          <FilterChip label="All" active={view === 'all'} onClick={() => setParam({ status: 'all', page: null })} />
          {filtered && (
            <button type="button" onClick={clearFilters} className="inline-flex min-h-11 shrink-0 items-center gap-1 whitespace-nowrap rounded-full px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10">
              <X aria-hidden="true" className="h-4 w-4" />Clear filters
            </button>
          )}
        </FilterChipRow>
      </div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : loading && !result ? (
        <div className="space-y-2" role="status" aria-label="Loading transmittals">
          {[0, 1, 2].map((row) => <Skeleton key={row} className="h-14 w-full rounded-xl" />)}
        </div>
      ) : result && result.items.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h2 className="text-base font-bold text-neutral-950">
            {filtered ? 'No transmittals match' : view === 'open' ? 'Nothing open right now' : view === 'acknowledged' ? 'Nothing acknowledged yet' : 'No transmittals yet'}
          </h2>
          <p className="mt-1 text-sm text-neutral-600">
            {filtered ? 'Try another search, or clear the filters.'
              : view === 'open' ? 'Drafts and sent transmittals show here. Acknowledged ones are under Acknowledged.'
                : 'Create one when you hand documents to a client.'}
          </p>
        </div>
      ) : result ? (
        <div aria-busy={loading || undefined} className={loading ? 'opacity-60' : undefined}>
          <ul aria-label="Transmittals" className="space-y-2 sm:hidden">
            {result.items.map((item) => (
              <li key={item.id}>
                <Link to={taxTransmittalPath(item.id)} className="block rounded-2xl border border-neutral-200 bg-white p-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                  <span className="flex items-start justify-between gap-3">
                    <span className="min-w-0">
                      <span className="block font-semibold tabular-nums text-neutral-950">{item.transmittal_number}</span>
                      <span className="block truncate text-sm text-neutral-700">{item.client_display_name}</span>
                    </span>
                    <TransmittalStatusBadge status={item.status} />
                  </span>
                  <span className="mt-2 block text-sm text-neutral-600">{formatDate(item.transmittal_date)} · {item.item_count} item{item.item_count === 1 ? '' : 's'}</span>
                </Link>
              </li>
            ))}
          </ul>
          <div className="hidden overflow-hidden rounded-2xl border border-neutral-200 bg-white sm:block">
            <Table stickyHeader containerClassName="max-h-[calc(100dvh-22rem)] min-h-64" aria-label="Transmittals">
              <TableHeader>
                <TableRow>
                  <TableHead stickyLeft className="z-30 min-w-44 bg-neutral-50">Number</TableHead>
                  <TableHead className="bg-neutral-50">Client</TableHead>
                  <TableHead className="bg-neutral-50">Return</TableHead>
                  <TableHead className="whitespace-nowrap bg-neutral-50">Date</TableHead>
                  <TableHead className="bg-neutral-50 text-right">Items</TableHead>
                  <TableHead className="bg-neutral-50 text-right">Total</TableHead>
                  <TableHead className="bg-neutral-50">Status</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody className="bg-white">
                {result.items.map((item) => (
                  <TableRow key={item.id} className="bg-white">
                    <TableCell stickyLeft className="bg-white py-3">
                      <Link to={taxTransmittalPath(item.id)} className="inline-flex min-h-10 items-center font-semibold tabular-nums text-primary-800 underline-offset-4 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">{item.transmittal_number}</Link>
                    </TableCell>
                    <TableCell className="py-3"><Link to={taxClientPath(item.tax_client_id)} className="block max-w-[16rem] truncate text-neutral-800 hover:underline">{item.client_display_name}</Link></TableCell>
                    <TableCell className="py-3 text-neutral-700">
                      {item.tax_return ? <Link to={taxReturnPath(item.tax_return.id)} className="whitespace-nowrap hover:underline">{returnLabel(item.tax_return)}</Link> : '—'}
                    </TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-neutral-700">{formatDate(item.transmittal_date)}</TableCell>
                    <TableCell className="py-3 text-right tabular-nums text-neutral-700">{item.item_count}</TableCell>
                    <TableCell className="py-3 text-right tabular-nums text-neutral-700">{item.items_total_cents ? formatCents(item.items_total_cents) : '—'}</TableCell>
                    <TableCell className="py-3"><TransmittalStatusBadge status={item.status} /></TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
          {pageCount > 1 && (
            <nav aria-label="Transmittal pages" className="mt-3 flex items-center justify-end gap-2">
              <Button type="button" variant="outline" aria-label="Previous page" disabled={page <= 1} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null }, false)}><ChevronLeft aria-hidden="true" className="h-4 w-4" /></Button>
              <Button type="button" variant="outline" aria-label="Next page" disabled={page >= pageCount} onClick={() => setParam({ page: String(page + 1) }, false)}><ChevronRight aria-hidden="true" className="h-4 w-4" /></Button>
            </nav>
          )}
        </div>
      ) : null}

      <TransmittalFormDialog
        transmittal={creating ? 'new' : null}
        client={startClient}
        returnId={returnId ?? null}
        onClose={() => setParam({ new: null })}
        onSaved={(saved) => navigate(taxTransmittalPath(saved.id), { replace: true, state: { created: true } })}
      />
    </div>
  );
}
