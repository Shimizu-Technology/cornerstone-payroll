import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { useSearchParams } from 'react-router';
import { Download, FileJson, Search, ShieldAlert, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { DetailItem, TaxDialog } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { saveBlob } from '@/lib/save-blob';
import { describeTaxAuditAction, TAX_AUDIT_AREAS } from '@/lib/tax-audit-copy';
import {
  AUDIT_CATEGORY_LABELS, AUDIT_OUTCOME_LABELS, errorCode, featureUnavailable, guamDateTime, validDay, validationMessage,
} from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import { taxWorkApi, type TaxAuditCategory, type TaxAuditEntry, type TaxAuditFilters, type TaxAuditOutcome } from '@/services/tax-practice-work';

const CATEGORIES = Object.keys(AUDIT_CATEGORY_LABELS) as TaxAuditCategory[];
const OUTCOME_CHOICES: { value: TaxAuditOutcome | null; label: string }[] = [
  { value: null, label: 'Everything' }, { value: 'denied', label: 'Refused attempts' }, { value: 'error', label: 'Failures' }, { value: 'success', label: 'Allowed' },
];
const OUTCOME_VARIANT: Record<TaxAuditOutcome, 'success' | 'danger' | 'warning'> = { success: 'success', denied: 'danger', error: 'warning' };

function positiveId(value: string | null): number | undefined {
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : undefined;
}

const actionLabel = describeTaxAuditAction;

const actorLabel = (entry: TaxAuditEntry) =>
  entry.actor_name ?? (entry.actor_user_id ? `User #${entry.actor_user_id}` : entry.actor_type === 'system' ? 'System' : 'Not signed in');

function exportProblem(error: unknown): string {
  switch (errorCode(error)) {
    case 'audit_export_too_large':
      return 'More than 5,000 entries match. Narrow the dates or filters, then export again.';
    case 'tax_audit_unavailable':
      return 'The export couldn’t be recorded in the audit log, so it wasn’t downloaded. Nothing is lost; try again shortly.';
    case 'invalid_filter':
      return 'One of the filters isn’t valid. Check the dates and try again.';
    case 'tax_admin_required':
      return 'Only Tax admins can export the audit log.';
    default:
      return error instanceof ApiError && error.status === 0 ? error.message : `${validationMessage(error, 'The export didn’t download.')}`;
  }
}

/**
 * The Tax audit log, for Tax admins only (the route checks the role before
 * this page mounts, so nobody else ever asks the server). Every read and
 * every export is itself recorded. Filters live in the URL; times are Guam
 * (ChST).
 */
export function TaxAuditLogs(): ReactElement {
  const [params, setParams] = useSearchParams();
  const outcome = (['success', 'denied', 'error'] as TaxAuditOutcome[]).includes(params.get('outcome') as TaxAuditOutcome) ? params.get('outcome') as TaxAuditOutcome : undefined;
  const category = CATEGORIES.includes(params.get('category') as TaxAuditCategory) ? params.get('category') as TaxAuditCategory : undefined;
  const from = validDay(params.get('from')) ? params.get('from') as string : undefined;
  const to = validDay(params.get('to')) ? params.get('to') as string : undefined;
  const action = params.get('action') ?? '';
  const actor = positiveId(params.get('actor'));
  const client = positiveId(params.get('client'));
  const [searchText, setSearchText] = useState('');
  const [entries, setEntries] = useState<TaxAuditEntry[]>();
  const [cursor, setCursor] = useState<string | null>(null);
  const [hasMore, setHasMore] = useState(false);
  const [loadError, setLoadError] = useState<string>();
  const [unavailable, setUnavailable] = useState(false);
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);
  const [selected, setSelected] = useState<TaxAuditEntry | null>(null);
  const [exportNotice, setExportNotice] = useState<{ tone: 'success' | 'error'; text: string }>();
  const [loadingMore, setLoadingMore] = useState(false);
  // The "Load more" request in flight; a filter change or retry aborts it so
  // a page for the old filters never lands on the new list.
  const moreRequest = useRef<AbortController | null>(null);
  const [exporting, runExport] = useSingleFlight();

  const filters: TaxAuditFilters = {
    outcome, event_category: category, from, to, action_prefix: action || undefined, actor_user_id: actor, tax_client_id: client,
  };
  const filterKey = JSON.stringify(filters);

  const setParam = useCallback((updates: Record<string, string | null>) => {
    setParams((current) => {
      const next = new URLSearchParams(current);
      Object.entries(updates).forEach(([key, value]) => (value ? next.set(key, value) : next.delete(key)));
      return next;
    }, { replace: true });
  }, [setParams]);


  useEffect(() => {
    const controller = new AbortController();
    moreRequest.current?.abort();
    moreRequest.current = null;
    setLoadingMore(false);
    setCursor(null);
    setHasMore(false);
    setLoading(true);
    setLoadError(undefined);
    taxWorkApi.listAuditLogs(JSON.parse(filterKey) as TaxAuditFilters, null, controller.signal)
      .then((page) => {
        if (controller.signal.aborted) return;
        setEntries(page.entries);
        setCursor(page.nextCursor);
        setHasMore(page.hasMore);
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) {
          setUnavailable(true);
          return;
        }
        setEntries(undefined);
        setLoadError(errorCode(error) === 'invalid_filter'
          ? 'One of the filters isn’t valid. Check the dates; the range can be up to a year.'
          : errorCode(error) === 'tax_audit_unavailable'
            ? 'The audit log can’t be read right now because reading it couldn’t be recorded. Try again shortly.'
            : 'The audit log couldn’t be loaded. Check your connection and try again.');
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => {
      controller.abort();
      moreRequest.current?.abort();
    };
  }, [filterKey, attempt]);

  function more(): void {
    if (!cursor || loading || moreRequest.current) return;
    const controller = new AbortController();
    moreRequest.current = controller;
    setLoadingMore(true);
    taxWorkApi.listAuditLogs(filters, cursor, controller.signal)
      .then((page) => {
        if (controller.signal.aborted) return;
        setEntries((current) => [...(current ?? []), ...page.entries]);
        setCursor(page.nextCursor);
        setHasMore(page.hasMore);
      })
      .catch(() => {
        if (!controller.signal.aborted) setLoadError('More entries couldn’t be loaded. Try again.');
      })
      .finally(() => {
        if (moreRequest.current !== controller) return;
        moreRequest.current = null;
        setLoadingMore(false);
      });
  }

  function exportAs(format: 'csv' | 'json'): void {
    void runExport(async () => {
      setExportNotice(undefined);
      try {
        const file = await taxWorkApi.exportAuditLogs(filters, format);
        const name = file.filename ?? `tax-audit-log.${format}`;
        saveBlob(file.blob, name);
        setExportNotice({ tone: 'success', text: `Downloaded ${name}. The export itself is now in the audit log.` });
      } catch (error) {
        setExportNotice({ tone: 'error', text: exportProblem(error) });
      }
    });
  }

  const search = searchText.trim().toLowerCase();
  const filtered = Boolean(outcome || category || from || to || action || actor || client || search);
  const activeMoreCount = [category, action, from, to].filter(Boolean).length;
  const clearFilters = () => { setSearchText(''); setParams(new URLSearchParams(), { replace: true }); };
  // The search narrows the entries already loaded, by who, what (in plain words) and which client.
  const shownEntries = useMemo(() => (search && entries
    ? entries.filter((entry) => [actorLabel(entry), actionLabel(entry.action), entry.tax_client_name ?? '', entry.reason ?? '']
      .some((text) => text.toLowerCase().includes(search)))
    : entries), [entries, search]);
  const customArea = action && !TAX_AUDIT_AREAS.some((area) => area.prefix === action) ? action : undefined;

  if (unavailable) {
    return (
      <div className="mx-auto max-w-6xl">
        <section className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-8">
          <h1 className="text-lg font-bold text-neutral-950">The Tax audit log isn’t available yet</h1>
          <p className="mt-2 text-sm leading-6 text-neutral-700">This part of Tax Practice is still being switched on for your organization. Check back after the next update.</p>
        </section>
      </div>
    );
  }

  return (
    <div className="mx-auto max-w-7xl space-y-5">
      <div className="flex flex-col gap-4 lg:flex-row lg:items-end lg:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Tax audit log</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
            Every view, download, change and refused attempt in Tax Practice, kept apart from Payroll’s log. All dates and times are Guam time. Only Tax admins see this page.
          </p>
        </div>
        <div className="flex flex-col gap-2 sm:flex-row">
          <Button type="button" variant="outline" loading={exporting} onClick={() => exportAs('json')}><FileJson aria-hidden="true" className="mr-2 h-4 w-4" />Export JSON</Button>
          <Button type="button" loading={exporting} onClick={() => exportAs('csv')}><Download aria-hidden="true" className="mr-2 h-4 w-4" />Export CSV</Button>
        </div>
      </div>

      <div aria-live="polite">
        {exportNotice && <Alert tone={exportNotice.tone}>{exportNotice.text}</Alert>}
      </div>

      <div className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-3 sm:p-4">
        <div className="relative min-w-0">
          <Search aria-hidden="true" className="pointer-events-none absolute left-3.5 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
          <Input aria-label="Search the audit log" type="search" placeholder="Search by person, action, or client" className="pl-10" value={searchText} onChange={(event) => setSearchText(event.target.value)} />
        </div>
        <FilterChipRow
          ariaLabel="Outcome"
          activeMoreCount={activeMoreCount}
          moreFilters={(
            <>
              <div className="sm:w-48">
                <Select label="Kind" value={category ?? ''} onChange={(event) => setParam({ category: event.target.value || null })}>
                  <option value="">Every kind</option>
                  {CATEGORIES.map((value) => <option key={value} value={value}>{AUDIT_CATEGORY_LABELS[value]}</option>)}
                </Select>
              </div>
              <div className="sm:w-56">
                <Select label="Part of Tax Practice" value={action} onChange={(event) => setParam({ action: event.target.value || null })}>
                  <option value="">Everywhere</option>
                  {TAX_AUDIT_AREAS.map((area) => <option key={area.prefix} value={area.prefix}>{area.label}</option>)}
                  {customArea && <option value={customArea}>{describeTaxAuditAction(customArea)}</option>}
                </Select>
              </div>
              <div className="sm:w-44"><Input label="From" type="date" value={from ?? ''} onChange={(event) => setParam({ from: event.target.value || null })} /></div>
              <div className="sm:w-44"><Input label="To" type="date" value={to ?? ''} onChange={(event) => setParam({ to: event.target.value || null })} /></div>
            </>
          )}
        >
          {OUTCOME_CHOICES.map((choice) => (
            <FilterChip key={choice.label} label={choice.label} active={(outcome ?? null) === choice.value} onClick={() => setParam({ outcome: choice.value })} />
          ))}
          {filtered && (
            <button type="button" onClick={clearFilters} className="inline-flex min-h-11 shrink-0 items-center gap-1 whitespace-nowrap rounded-full px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10">
              <X aria-hidden="true" className="h-4 w-4" />Clear filters
            </button>
          )}
        </FilterChipRow>
        {(actor || client || search) && (
          <p className="text-sm text-neutral-700">
            {actor && 'One person’s activity. '}
            {client && 'One client’s records. '}
            {search && 'The search looks through the entries loaded below; use Load more to search further back.'}
          </p>
        )}
      </div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <span className="flex flex-col gap-2 sm:flex-row">
            {filtered && <Button type="button" variant="ghost" onClick={clearFilters}>Clear filters</Button>}
            <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
          </span>
        </Alert>
      ) : loading && !entries ? (
        <div className="space-y-2" role="status" aria-label="Loading the audit log">
          {[0, 1, 2, 3].map((row) => <Skeleton key={row} className="h-12 w-full rounded-xl" />)}
        </div>
      ) : shownEntries && shownEntries.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h2 className="text-base font-bold text-neutral-950">No entries match</h2>
          <p className="mt-1 text-sm text-neutral-600">{search && hasMore ? 'Nothing loaded so far matches. Load more to search further back, or change the search.' : 'Try a wider date range or fewer filters.'}</p>
          {search && hasMore && <Button type="button" variant="outline" className="mt-3" loading={loadingMore} onClick={more}>Load more</Button>}
        </div>
      ) : entries && shownEntries ? (
        <div aria-busy={loading || undefined} className={loading ? 'opacity-60' : undefined}>
          <ul aria-label="Audit entries" className="space-y-2 sm:hidden">
            {shownEntries.map((entry) => (
              <li key={entry.id}>
                <button type="button" onClick={() => setSelected(entry)} className="block w-full rounded-2xl border border-neutral-200 bg-white p-4 text-left focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                  <span className="flex items-start justify-between gap-3">
                    <span className="min-w-0">
                      <span className="block break-words font-semibold text-neutral-950">{actionLabel(entry.action)}</span>
                      <span className="block truncate text-sm text-neutral-700">{actorLabel(entry)}</span>
                    </span>
                    <Badge variant={OUTCOME_VARIANT[entry.outcome]}>{AUDIT_OUTCOME_LABELS[entry.outcome] ?? entry.outcome}</Badge>
                  </span>
                  <span className="mt-1 block text-sm text-neutral-600">{guamDateTime(entry.occurred_at)}</span>
                  {entry.reason && <span className="mt-1 block break-words text-sm text-neutral-600">{entry.reason}</span>}
                </button>
              </li>
            ))}
          </ul>
          <div className="hidden overflow-hidden rounded-2xl border border-neutral-200 bg-white sm:block">
            <Table stickyHeader containerClassName="max-h-[calc(100dvh-24rem)] min-h-64" aria-label="Audit entries">
              <TableHeader>
                <TableRow>
                  <TableHead stickyLeft className="z-30 min-w-52 bg-neutral-50">When</TableHead>
                  <TableHead className="bg-neutral-50">Who</TableHead>
                  <TableHead className="bg-neutral-50">What</TableHead>
                  <TableHead className="bg-neutral-50">Outcome</TableHead>
                  <TableHead className="bg-neutral-50">Client</TableHead>
                  <TableHead className="min-w-56 bg-neutral-50">Reason</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody className="bg-white">
                {shownEntries.map((entry) => (
                  <TableRow key={entry.id} className="bg-white">
                    <TableCell stickyLeft className="bg-white py-2">
                      <button type="button" onClick={() => setSelected(entry)} className="min-h-10 whitespace-nowrap text-left font-semibold text-primary-800 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                        {guamDateTime(entry.occurred_at)}
                      </button>
                    </TableCell>
                    <TableCell className="py-2">
                      {entry.actor_user_id ? (
                        <button type="button" onClick={() => setParam({ actor: String(entry.actor_user_id) })} className="max-w-[12rem] truncate text-left text-neutral-800 hover:underline" title="Show only this person">{actorLabel(entry)}</button>
                      ) : <span className="text-neutral-600">{actorLabel(entry)}</span>}
                    </TableCell>
                    <TableCell className="py-2">
                      <span className="block whitespace-nowrap text-neutral-900">{actionLabel(entry.action)}</span>
                      <span className="block text-xs text-neutral-500">{AUDIT_CATEGORY_LABELS[entry.event_category] ?? entry.event_category}</span>
                    </TableCell>
                    <TableCell className="py-2">
                      <Badge variant={OUTCOME_VARIANT[entry.outcome]}>{AUDIT_OUTCOME_LABELS[entry.outcome] ?? entry.outcome}</Badge>
                    </TableCell>
                    <TableCell className="py-2">
                      {entry.tax_client_id ? (
                        <button type="button" onClick={() => setParam({ client: String(entry.tax_client_id) })} className="max-w-[12rem] truncate text-left text-neutral-800 hover:underline" title="Show only this client">{entry.tax_client_name ?? `Client #${entry.tax_client_id}`}</button>
                      ) : <span className="text-neutral-400">—</span>}
                    </TableCell>
                    <TableCell className="py-2 text-neutral-700"><span className="line-clamp-2 break-words">{entry.reason ?? '—'}</span></TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
          <div className="mt-3 flex items-center justify-between gap-3 text-sm text-neutral-600">
            <span>{shownEntries.length} entr{shownEntries.length === 1 ? 'y' : 'ies'} shown, newest first.</span>
            {hasMore && <Button type="button" variant="outline" loading={loadingMore} disabled={loading} onClick={more}>Load more</Button>}
          </div>
        </div>
      ) : null}

      <TaxDialog
        open={selected !== null}
        onOpenChange={(next) => { if (!next) setSelected(null); }}
        wide
        title={selected ? actionLabel(selected.action) : 'Audit entry'}
        description={selected ? guamDateTime(selected.occurred_at) : undefined}
        footer={<Button type="button" variant="ghost" onClick={() => setSelected(null)}>Close</Button>}
      >
        {selected && (
          <div className="space-y-4">
            {selected.outcome !== 'success' && (
              <Alert tone={selected.outcome === 'denied' ? 'error' : 'warning'} className="flex gap-2">
                <ShieldAlert aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />
                <span>{selected.outcome === 'denied' ? 'This attempt was refused.' : 'This request failed.'}{selected.reason ? ` ${selected.reason}` : ''}</span>
              </Alert>
            )}
            <dl className="grid gap-4 sm:grid-cols-2">
              <DetailItem label="Who" value={actorLabel(selected)} />
              <DetailItem label="Kind" value={AUDIT_CATEGORY_LABELS[selected.event_category] ?? selected.event_category} />
              <DetailItem label="Outcome" value={`${AUDIT_OUTCOME_LABELS[selected.outcome]}${selected.http_status ? ` (${selected.http_status})` : ''}`} />
              <DetailItem label="Technical action" value={<code className="break-all text-xs">{selected.action}</code>} />
              <DetailItem label="Record" value={selected.resource_type ? `${selected.resource_type}${selected.resource_id ? ` #${selected.resource_id}` : ''}` : 'None'} />
              <DetailItem label="Client" value={selected.tax_client_name ?? (selected.tax_client_id ? `Client #${selected.tax_client_id}` : 'None')} />
              <DetailItem label="IP address" value={selected.ip_address ?? 'Not recorded'} />
              <DetailItem label="Request" value={<code className="break-all text-xs">{selected.request_id ?? 'Not recorded'}</code>} />
            </dl>
            {selected.user_agent && <DetailItem label="Browser" value={<span className="break-all text-xs">{selected.user_agent}</span>} />}
            <div>
              <p className="text-xs font-semibold text-neutral-600">Details recorded</p>
              <pre className="mt-1 max-h-64 overflow-auto rounded-xl bg-neutral-50 p-3 text-xs leading-5 text-neutral-800">{JSON.stringify(selected.metadata ?? {}, null, 2)}</pre>
            </div>
          </div>
        )}
      </TaxDialog>
    </div>
  );
}
