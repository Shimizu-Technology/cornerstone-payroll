import { useCallback, useEffect, useMemo, useState, type ReactElement } from 'react';
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router';
import { Building2, ChevronLeft, ChevronRight, FileSpreadsheet, MailPlus, Plus, Search, UserRound, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxClientFormDialog } from '@/components/tax/TaxClientFormDialog';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { PortalInviteDialog } from '@/components/tax/portal-invites/PortalInviteDialog';
import { PortalInviteProgress } from '@/components/tax/portal-invites/PortalInviteProgress';
import { PortalStatusBadge } from '@/components/tax/portal-invites/PortalStatusBadge';
import { PORTAL_STATUS_CHOICES, readPortalStatus } from '@/lib/tax-portal-invites';
import type { PortalInviteBatch } from '@/services/tax-portal-invites';
import {
  CLIENT_TYPE_LABELS, clientListReturnKey, FILING_STATUS_LABELS, isReturnLate, taxClientPath, taxReturnPath,
} from '@/lib/tax-practice';
import { fetchTaxReturnsUpToCap } from '@/lib/tax-returns-loader';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  taxPracticeApi, type Paged, type TaxArchiveFilter, type TaxClientSummary, type TaxClientType, type TaxReturnSummary,
} from '@/services/tax-practice';

const PER_PAGE = 50;

type TypeFilter = TaxClientType | 'all';
const STATUS_CHOICES: { value: TaxArchiveFilter; label: string }[] = [
  { value: 'active', label: 'Active' }, { value: 'archived', label: 'Archived' }, { value: 'all', label: 'Everyone' },
];

function readType(value: string | null): TypeFilter {
  return value === 'individual' || value === 'business' ? value : 'all';
}

function readStatus(value: string | null): TaxArchiveFilter {
  return value === 'archived' || value === 'all' ? value : 'active';
}

function readPage(value: string | null): number {
  const page = Number(value);
  return Number.isInteger(page) && page > 0 ? page : 1;
}

/** A 40px target around a 16px checkbox, pulled left so the column stays put. */
const CHECKBOX_HIT_AREA = '-my-1 -ml-3 flex h-10 w-10 shrink-0 cursor-pointer items-center justify-center rounded-lg hover:bg-neutral-100';

function pickedText(count: number): string {
  return count === 1 ? '1 client picked' : `${count.toLocaleString()} clients picked`;
}

function ClientIcon({ type }: { type: TaxClientType }): ReactElement {
  const Icon = type === 'business' ? Building2 : UserRound;
  return <Icon aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-500" />;
}

function StatusBadge({ client }: { client: TaxClientSummary }): ReactElement {
  if (client.archived) return <Badge variant="default">Archived</Badge>;
  if (client.internal) return <Badge variant="info">Firm’s own work</Badge>;
  return <Badge variant="success">Active</Badge>;
}

export function TaxClients(): ReactElement {
  const context = useTaxPractice();
  const isAdmin = context.tax_role === 'admin';
  const navigate = useNavigate();
  const location = useLocation();
  const [params, setParams] = useSearchParams();
  const query = params.get('q') ?? '';
  const type = readType(params.get('type'));
  const status = readStatus(params.get('status'));
  const page = readPage(params.get('page'));
  const portalStatus = readPortalStatus(params.get('portal'));
  const creating = params.get('new') === '1';
  const [searchText, setSearchText] = useState(query);
  const [result, setResult] = useState<Paged<TaxClientSummary>>();
  const [loadError, setLoadError] = useState<string>();
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);
  const [latestReturnsByClient, setLatestReturnsByClient] = useState<Map<number, TaxReturnSummary>>(new Map());
  const [latestReturnsSummary, setLatestReturnsSummary] = useState<{ loaded: number; total: number; capped: boolean }>();
  // Portal invites (Tax admins): the clients ticked, the invite dialog, and
  // the group just started.
  const [selected, setSelected] = useState<Set<number>>(new Set());
  const [inviting, setInviting] = useState(false);
  const [startedInvites, setStartedInvites] = useState<PortalInviteBatch | null>(null);

  // The list's search and filters live in the URL, so back, reload and a
  // shared link land on the same list (UX-05).
  const setParam = useCallback((updates: Record<string, string | null>, replace = true) => {
    setParams((current) => {
      const next = new URLSearchParams(current);
      Object.entries(updates).forEach(([key, value]) => {
        if (value === null || value === '') next.delete(key);
        else next.set(key, value);
      });
      return next;
    }, { replace });
  }, [setParams]);

  useEffect(() => { setSearchText(query); }, [query]);

  // Typing searches after a short pause, without a history entry per letter.
  useEffect(() => {
    if (searchText.trim() === query) return;
    const timer = globalThis.setTimeout(() => setParam({ q: searchText.trim() || null, page: null }), 300);
    return () => globalThis.clearTimeout(timer);
  }, [searchText, query, setParam]);

  useEffect(() => {
    try {
      const search = new URLSearchParams(location.search);
      search.delete('new');
      const value = search.toString();
      globalThis.sessionStorage?.setItem(clientListReturnKey(context), value ? `?${value}` : '');
    } catch {
      // Without storage, "Back to clients" opens the default list.
    }
  }, [location.search, context]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    taxPracticeApi.listClients({ q: query, client_type: type === 'all' ? undefined : type, archived: status, page, per_page: PER_PAGE, portal_status: portalStatus ?? undefined }, controller.signal)
      .then((next) => setResult(next))
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setResult(undefined);
        setLoadError(error instanceof ApiError && error.status === 429
          ? 'Too many searches in a short time. Wait a moment, then try again.'
          : 'Tax clients couldn’t be loaded. Check your connection and try again.');
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [query, type, status, page, portalStatus, attempt]);

  // A new search or filter starts a new selection.
  useEffect(() => { setSelected(new Set()); }, [query, type, status, portalStatus]);

  useEffect(() => {
    const controller = new AbortController();
    fetchTaxReturnsUpToCap({}, { signal: controller.signal })
      .then((batch) => {
        if (controller.signal.aborted) return;
        const map = new Map<number, TaxReturnSummary>();
        for (const item of batch.items) {
          const existing = map.get(item.tax_client_id);
          if (!existing || item.tax_year > existing.tax_year || (item.tax_year === existing.tax_year && item.id > existing.id)) {
            map.set(item.tax_client_id, item);
          }
        }
        setLatestReturnsByClient(map);
        setLatestReturnsSummary({ loaded: batch.items.length, total: batch.total, capped: batch.capped });
      })
      .catch(() => undefined);
    return () => controller.abort();
  }, [attempt]);

  const filtered = query !== '' || type !== 'all' || status !== 'active' || portalStatus !== null;
  const pageCount = result ? Math.max(1, Math.ceil(result.total / PER_PAGE)) : 1;
  const range = useMemo(() => {
    if (!result || result.total === 0) return '';
    const first = (result.page - 1) * PER_PAGE + 1;
    return `${first}–${first + result.items.length - 1} of ${result.total}`;
  }, [result]);

  const clearFilters = () => {
    setSearchText('');
    setParams(new URLSearchParams(), { replace: true });
  };

  const pageIds = result?.items.filter((client) => !client.internal).map((client) => client.id) ?? [];
  const allPageSelected = pageIds.length > 0 && pageIds.every((id) => selected.has(id));
  const somePageSelected = !allPageSelected && pageIds.some((id) => selected.has(id));
  const toggleSelected = (id: number) => setSelected((current) => {
    const next = new Set(current);
    if (next.has(id)) next.delete(id); else next.add(id);
    return next;
  });
  // Stable between renders, so the invite dialog's selection (and its request
  // key) only changes when the picks or filters do.
  const selectedIds = useMemo(() => [...selected], [selected]);
  const inviteFilter = useMemo(() => ({
    q: query || undefined, client_type: type === 'all' ? undefined : type, portal_status: portalStatus ?? undefined,
  }), [query, type, portalStatus]);
  const togglePage = () => setSelected((current) => {
    const next = new Set(current);
    pageIds.forEach((id) => { if (allPageSelected) next.delete(id); else next.add(id); });
    return next;
  });

  return (
    <div className="mx-auto max-w-7xl space-y-5">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Tax clients</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">Individuals and businesses your practice prepares returns for. All dates and times are Guam time.</p>
        </div>
        <div className="flex flex-col-reverse gap-2 sm:flex-row">
          {isAdmin && (
            <Button type="button" variant="outline" onClick={() => setInviting(true)}>
              <MailPlus aria-hidden="true" className="mr-2 h-4 w-4" />Invite to portal
            </Button>
          )}
          {isAdmin && (
            <Link to="/tax/import" className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10">
              <FileSpreadsheet aria-hidden="true" className="mr-2 h-4 w-4" />Import from a spreadsheet
            </Link>
          )}
          <Button type="button" onClick={() => setParam({ new: '1' }, false)}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add client</Button>
        </div>
      </div>

      <div className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-3 sm:p-4">
        <div className="relative">
          <Search aria-hidden="true" className="pointer-events-none absolute left-3.5 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
          <Input
            aria-label="Search clients"
            type="search"
            placeholder="Search by name, business, email or phone"
            className="pl-10"
            value={searchText}
            onChange={(event) => setSearchText(event.target.value)}
          />
        </div>
        <FilterChipRow
          ariaLabel="Which clients"
          activeMoreCount={(type === 'all' ? 0 : 1) + (portalStatus ? 1 : 0)}
          moreFilters={(
            <>
              <div className="sm:w-48">
                <Select label="Client type" value={type} onChange={(event) => setParam({ type: event.target.value === 'all' ? null : event.target.value, page: null })}>
                  <option value="all">All types</option>
                  <option value="individual">Individuals</option>
                  <option value="business">Businesses</option>
                </Select>
              </div>
              <div className="sm:w-48">
                <Select label="Portal" value={portalStatus ?? 'all'} onChange={(event) => setParam({ portal: event.target.value === 'all' ? null : event.target.value, page: null })}>
                  <option value="all">Any portal status</option>
                  {PORTAL_STATUS_CHOICES.map((choice) => <option key={choice.value} value={choice.value}>{choice.label}</option>)}
                </Select>
              </div>
            </>
          )}
        >
          {STATUS_CHOICES.map((choice) => (
            <FilterChip
              key={choice.value}
              label={choice.label}
              active={status === choice.value}
              onClick={() => setParam({ status: choice.value === 'active' ? null : choice.value, page: null })}
            />
          ))}
          {filtered && (
            <button type="button" onClick={clearFilters} className="inline-flex min-h-11 shrink-0 items-center gap-1 whitespace-nowrap rounded-full px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10">
              <X aria-hidden="true" className="h-4 w-4" />Clear filters
            </button>
          )}
        </FilterChipRow>
      </div>

      {isAdmin && <PortalInviteProgress started={startedInvites} onChanged={() => setAttempt((value) => value + 1)} />}
      {/* Always mounted, so each change to the selection is announced. */}
      {isAdmin && <p className="sr-only" aria-live="polite">{selected.size > 0 ? pickedText(selected.size) : ''}</p>}
      {isAdmin && selected.size > 0 && (
        <div className="flex flex-col gap-2 rounded-2xl border border-primary-200 bg-primary-50/60 p-3 sm:flex-row sm:items-center sm:justify-between">
          <p className="text-sm font-semibold text-neutral-950">{pickedText(selected.size)}</p>
          <div className="flex flex-col gap-2 sm:flex-row">
            <Button type="button" onClick={() => setInviting(true)}><MailPlus aria-hidden="true" className="mr-2 h-4 w-4" />Invite to portal</Button>
            <Button type="button" variant="ghost" onClick={() => setSelected(new Set())}>Clear</Button>
          </div>
        </div>
      )}

      <div aria-live="polite" className="sr-only">{!loading && result ? `${result.total} clients` : ''}</div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : loading && !result ? (
        <div className="space-y-2" role="status" aria-label="Loading tax clients">
          {[0, 1, 2, 3].map((row) => <Skeleton key={row} className="h-14 w-full rounded-xl" />)}
        </div>
      ) : result && result.items.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          {result.total > 0 ? (
            <>
              <h2 className="text-base font-bold text-neutral-950">This page is past the end of the list</h2>
              <p className="mt-1 text-sm text-neutral-600">{result.total === 1 ? 'There’s 1 client' : `There are ${result.total} clients`} on earlier pages.</p>
              <Button type="button" variant="outline" className="mt-4" onClick={() => setParam({ page: null })}>Back to page 1</Button>
            </>
          ) : filtered ? (
            <>
              <h2 className="text-base font-bold text-neutral-950">No clients match</h2>
              <p className="mt-1 text-sm text-neutral-600">Try another name, business, email or phone, or clear the filters.</p>
              <Button type="button" variant="outline" className="mt-4" onClick={clearFilters}>Clear filters</Button>
            </>
          ) : (
            <>
              <h2 className="text-base font-bold text-neutral-950">No tax clients yet</h2>
              <p className="mt-1 text-sm text-neutral-600">Add your first client, or bring in your client list from a spreadsheet.</p>
              <div className="mt-4 flex flex-col justify-center gap-2 sm:flex-row">
                <Button type="button" onClick={() => setParam({ new: '1' }, false)}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add client</Button>
                {isAdmin && <Button type="button" variant="outline" onClick={() => navigate('/tax/import')}>Import from a spreadsheet</Button>}
              </div>
            </>
          )}
        </div>
      ) : result ? (
        <div className={loading ? 'opacity-60 transition-opacity motion-reduce:transition-none' : undefined} aria-busy={loading || undefined}>
          <ul className="space-y-2 sm:hidden" aria-label="Tax clients">
            {result.items.map((client) => {
              const latest = latestReturnsByClient.get(client.id);
              const late = latest ? isReturnLate(latest) : false;
              return (
                <li key={client.id} className="flex items-stretch gap-2">
                  {isAdmin && !client.internal && (
                    <label className="flex w-11 shrink-0 items-center justify-center rounded-2xl border border-neutral-200 bg-white">
                      <input type="checkbox" className="h-5 w-5" checked={selected.has(client.id)} onChange={() => toggleSelected(client.id)}
                        aria-label={`Pick ${client.display_name}`} />
                    </label>
                  )}
                  <Link to={taxClientPath(client.id)} className="block min-w-0 flex-1 rounded-2xl border border-neutral-200 bg-white p-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                    <span className="flex items-start justify-between gap-3">
                      <span className="flex min-w-0 items-center gap-2">
                        <ClientIcon type={client.client_type} />
                        <span className="truncate font-semibold text-neutral-950">{client.display_name}</span>
                      </span>
                      <StatusBadge client={client} />
                    </span>
                    <span className="mt-1 block truncate text-sm text-neutral-600">
                      {CLIENT_TYPE_LABELS[client.client_type]}{client.email ? ` · ${client.email}` : ''}
                    </span>
                    {client.portal && (
                      <span className="mt-2 flex flex-wrap items-center gap-1.5 text-xs text-neutral-600">
                        <span>Portal:</span><PortalStatusBadge portal={client.portal} />
                      </span>
                    )}
                    {latest && (
                      <span className="mt-2 flex flex-wrap items-center gap-1.5 text-xs text-neutral-600">
                        <span>{latest.tax_year}:</span>
                        <Badge variant={latest.stage?.is_terminal ? 'success' : latest.stage ? 'info' : 'default'}>{latest.stage?.name ?? 'No stage yet'}</Badge>
                        {late && <Badge variant="danger">Late</Badge>}
                      </span>
                    )}
                  </Link>
                </li>
              );
            })}
          </ul>
          <div className="hidden overflow-hidden rounded-2xl border border-neutral-200 bg-white sm:block">
            <Table stickyHeader containerClassName="max-h-[calc(100dvh-20rem)]" aria-label="Tax clients">
              <TableHeader>
                <TableRow>
                  <TableHead stickyLeft className="z-30 min-w-56 bg-neutral-50">
                    {isAdmin ? (
                      <span className="flex items-center gap-1">
                        <label className={CHECKBOX_HIT_AREA}>
                          <input type="checkbox" className="h-4 w-4" checked={allPageSelected} disabled={pageIds.length === 0} onChange={togglePage}
                            ref={(element) => { if (element) element.indeterminate = somePageSelected; }}
                            aria-checked={somePageSelected ? 'mixed' : allPageSelected} aria-label="Pick every client on this page" />
                        </label>
                        Client
                      </span>
                    ) : 'Client'}
                  </TableHead>
                  <TableHead className="bg-neutral-50">Latest return</TableHead>
                  <TableHead className="bg-neutral-50">Email</TableHead>
                  <TableHead className="bg-neutral-50">Phone</TableHead>
                  <TableHead className="hidden bg-neutral-50 2xl:table-cell">Filing status</TableHead>
                  <TableHead className="bg-neutral-50">Portal</TableHead>
                  <TableHead className="bg-neutral-50">Status</TableHead>
                  <TableHead className="bg-neutral-50">Last changed</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody className="bg-white">
                {result.items.map((client) => {
                  const latest = latestReturnsByClient.get(client.id);
                  const late = latest ? isReturnLate(latest) : false;
                  return (
                    <TableRow key={client.id} className="bg-white">
                      <TableCell stickyLeft className="bg-white py-3">
                        <span className="flex items-center gap-1">
                          {isAdmin && (client.internal ? <span aria-hidden="true" className="w-10 shrink-0 -ml-3" /> : (
                            <label className={CHECKBOX_HIT_AREA}>
                              <input type="checkbox" className="h-4 w-4" checked={selected.has(client.id)} onChange={() => toggleSelected(client.id)}
                                aria-label={`Pick ${client.display_name}`} />
                            </label>
                          ))}
                          <Link to={taxClientPath(client.id)} className="flex min-h-10 items-center gap-2 font-semibold text-primary-800 underline-offset-4 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                            <ClientIcon type={client.client_type} />
                            <span className="max-w-[18rem] truncate">{client.display_name}</span>
                          </Link>
                          {/* The icon shows the type; this says it. */}
                          <span className="sr-only">{CLIENT_TYPE_LABELS[client.client_type]}</span>
                        </span>
                      </TableCell>
                      <TableCell className="whitespace-nowrap py-3">
                        {latest ? (
                          <Link to={taxReturnPath(latest.id)} className="inline-flex items-center gap-1.5 rounded focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                            <span className="text-xs font-semibold tabular-nums text-neutral-600">{latest.tax_year}</span>
                            <Badge variant={latest.stage?.is_terminal ? 'success' : latest.stage ? 'info' : 'default'}>{latest.stage?.name ?? 'No stage yet'}</Badge>
                            {late && <Badge variant="danger">Late</Badge>}
                          </Link>
                        ) : <span className="text-neutral-400">—</span>}
                      </TableCell>
                      <TableCell className="py-3 text-neutral-700">{client.email ?? '—'}</TableCell>
                      <TableCell className="py-3 text-neutral-700">{client.phone ?? '—'}</TableCell>
                      <TableCell className="hidden py-3 text-neutral-700 2xl:table-cell">{client.filing_status ? FILING_STATUS_LABELS[client.filing_status] : '—'}</TableCell>
                      <TableCell className="whitespace-nowrap py-3"><PortalStatusBadge portal={client.portal} /></TableCell>
                      <TableCell className="py-3"><StatusBadge client={client} /></TableCell>
                      <TableCell className="py-3 text-neutral-700">{formatGuamDate(client.updated_at)}</TableCell>
                    </TableRow>
                  );
                })}
              </TableBody>
            </Table>
          </div>
          {latestReturnsSummary?.capped && (
            <p className="mt-2 text-xs text-neutral-600">
              Latest return badges reflect the newest {latestReturnsSummary.loaded} of {latestReturnsSummary.total} returns. Open a client to see all of their returns.
            </p>
          )}
          <nav aria-label="Client pages" className="mt-3 flex items-center justify-between gap-3 text-sm text-neutral-600">
            <span>{range}</span>
            {pageCount > 1 && (
              <span className="flex gap-2">
                <Button type="button" variant="outline" disabled={page <= 1} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null }, false)} aria-label="Previous page">
                  <ChevronLeft aria-hidden="true" className="h-4 w-4" />
                </Button>
                <Button type="button" variant="outline" disabled={page >= pageCount} onClick={() => setParam({ page: String(page + 1) }, false)} aria-label="Next page">
                  <ChevronRight aria-hidden="true" className="h-4 w-4" />
                </Button>
              </span>
            )}
          </nav>
        </div>
      ) : null}

      {isAdmin && (
        <PortalInviteDialog
          open={inviting}
          selectedIds={selectedIds}
          filter={inviteFilter}
          onClose={() => setInviting(false)}
          onStarted={(batch) => { setInviting(false); setSelected(new Set()); setStartedInvites(batch); }}
        />
      )}
      <TaxClientFormDialog
        open={creating}
        onClose={() => setParam({ new: null })}
        onSaved={(client) => navigate(taxClientPath(client.id), { replace: true })}
      />
    </div>
  );
}
