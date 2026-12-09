import { useCallback, useEffect, useMemo, useState, type ReactElement } from 'react';
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router';
import { ChevronLeft, ChevronRight, FilePlus2, Mail, Search, Settings2, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxReturnFormDialog } from '@/components/tax/TaxReturnFormDialog';
import { Segmented } from '@/components/tax/TaxFormParts';
import {
  formatCents, guamDueLabel, guamToday, JURISDICTION_LABELS, PAYMENT_STATUS_LABELS, RETURN_TYPE_LABELS, returnListReturnKey,
  SIGNATURE_STATUS_LABELS, signatureComplete, TAX_STAGES_PATH, taxClientPath, taxReturnPath, writeTaxSession,
} from '@/lib/tax-practice';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import {
  taxPracticeApi, type Paged, type TaxPaymentStatus, type TaxReturnSummary, type TaxWorkflowStage,
} from '@/services/tax-practice';

const PER_PAGE = 50;

function positiveId(value: string | null): number | undefined {
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : undefined;
}

function oneOf<T extends string>(value: string | null, allowed: readonly T[]): T | undefined {
  return allowed.includes(value as T) ? value as T : undefined;
}

const RETURN_TYPES = Object.keys(RETURN_TYPE_LABELS);
const JURISDICTIONS = Object.keys(JURISDICTION_LABELS);
const PAYMENT_STATUSES = Object.keys(PAYMENT_STATUS_LABELS) as TaxPaymentStatus[];

function returnTitle(item: TaxReturnSummary): string {
  return `${item.tax_year} ${RETURN_TYPE_LABELS[item.return_type] ?? 'Return'}${item.form_type && item.form_type !== 'general' ? ` · Form ${item.form_type}` : ''}`;
}

function StageBadge({ item }: { item: TaxReturnSummary }): ReactElement {
  return <Badge variant={item.stage?.is_terminal ? 'success' : item.stage ? 'info' : 'default'}>{item.stage?.name ?? 'No stage yet'}</Badge>;
}

function SignatureBadge({ item }: { item: TaxReturnSummary }): ReactElement | null {
  if (!item.signature_status || item.signature_status === 'not_needed') return null;
  return <Badge variant={signatureComplete(item.signature_status) ? 'success' : 'warning'}>{SIGNATURE_STATUS_LABELS[item.signature_status]}</Badge>;
}

export function TaxReturns(): ReactElement {
  const context = useTaxPractice();
  const navigate = useNavigate();
  const location = useLocation();
  const [params, setParams] = useSearchParams();
  const query = params.get('q') ?? '';
  const year = positiveId(params.get('year'));
  const stageId = positiveId(params.get('stage'));
  const returnType = oneOf(params.get('type'), RETURN_TYPES);
  const jurisdiction = oneOf(params.get('agency'), JURISDICTIONS);
  const payment = oneOf(params.get('payment'), PAYMENT_STATUSES);
  const mine = params.get('assigned') === 'me';
  const clientId = positiveId(params.get('client'));
  const page = positiveId(params.get('page')) ?? 1;
  const creating = params.get('new') === 'return' || params.get('new') === 'notice';
  const [searchText, setSearchText] = useState(query);
  const [result, setResult] = useState<Paged<TaxReturnSummary>>();
  const [loadError, setLoadError] = useState<string>();
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);
  const [stages, setStages] = useState<TaxWorkflowStage[]>([]);
  const [clientName, setClientName] = useState<{ id: number; name: string }>();

  // Filters live in the URL, so back, reload and a shared link land on the same list (UX-05).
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
  useEffect(() => {
    if (searchText.trim() === query) return;
    const timer = globalThis.setTimeout(() => setParam({ q: searchText.trim() || null, page: null }), 300);
    return () => globalThis.clearTimeout(timer);
  }, [searchText, query, setParam]);

  useEffect(() => {
    const search = new URLSearchParams(location.search);
    search.delete('new');
    const value = search.toString();
    writeTaxSession(returnListReturnKey(context), value ? `?${value}` : '');
  }, [location.search, context]);

  useEffect(() => {
    const controller = new AbortController();
    taxPracticeApi.listWorkflowStages(controller.signal)
      .then((next) => { if (!controller.signal.aborted) setStages(next); })
      .catch(() => undefined);
    return () => controller.abort();
  }, []);

  useEffect(() => {
    if (!clientId) return;
    const controller = new AbortController();
    taxPracticeApi.getClient(clientId, controller.signal)
      .then((client) => { if (!controller.signal.aborted) setClientName({ id: client.id, name: client.display_name }); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [clientId]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    taxPracticeApi.listReturns({
      q: query, tax_year: year, tax_workflow_stage_id: stageId, return_type: returnType, jurisdiction, payment_status: payment,
      assigned_to_id: mine ? context.user_id : undefined, tax_client_id: clientId, page, per_page: PER_PAGE,
    }, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setResult(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setResult(undefined);
        setLoadError(error instanceof ApiError && error.status === 422
          ? 'One of the filters isn’t valid any more. Clear the filters and try again.'
          : 'Returns couldn’t be loaded. Check your connection and try again.');
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [query, year, stageId, returnType, jurisdiction, payment, mine, clientId, page, attempt, context.user_id]);

  const filtered = query !== '' || Boolean(year || stageId || returnType || jurisdiction || payment || mine || clientId);
  const pageCount = result ? Math.max(1, Math.ceil(result.total / PER_PAGE)) : 1;
  const range = useMemo(() => {
    if (!result || result.total === 0) return '';
    const first = (result.page - 1) * PER_PAGE + 1;
    return `${first}–${first + result.items.length - 1} of ${result.total}`;
  }, [result]);
  const years = useMemo(() => {
    const current = Number(guamToday().slice(0, 4));
    return Array.from({ length: 7 }, (_, index) => current - index);
  }, []);
  const shownClient = clientId && clientName?.id === clientId ? clientName.name : result?.items[0]?.client_display_name;

  const clearFilters = () => {
    setSearchText('');
    setParams(new URLSearchParams(), { replace: true });
  };

  return (
    <div className="mx-auto max-w-7xl space-y-5">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Returns and notices</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
            Every return and notice response in your practice, with where it stands and what’s owed. Due dates are Guam time (ChST).
          </p>
        </div>
        <div className="flex flex-col-reverse gap-2 sm:flex-row">
          <Button type="button" variant="outline" onClick={() => setParam({ new: 'notice' }, false)}>
            <Mail aria-hidden="true" className="mr-2 h-4 w-4" />New notice response
          </Button>
          <Button type="button" onClick={() => setParam({ new: 'return' }, false)}>
            <FilePlus2 aria-hidden="true" className="mr-2 h-4 w-4" />New return
          </Button>
        </div>
      </div>

      {clientId && (
        <Alert tone="info" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
          <span>
            Showing returns for{' '}
            <Link to={taxClientPath(clientId, 'returns')} className="font-semibold text-primary-800 underline underline-offset-4">{shownClient ?? 'one client'}</Link>.
          </span>
          <Button type="button" variant="outline" onClick={() => setParam({ client: null, page: null })}>Show every client</Button>
        </Alert>
      )}

      <div className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-3 sm:p-4">
        <div className="relative">
          <Search aria-hidden="true" className="pointer-events-none absolute left-3.5 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-400" />
          <Input aria-label="Search returns" type="search" placeholder="Search by client, form or notice number" className="pl-10" value={searchText} onChange={(event) => setSearchText(event.target.value)} />
        </div>
        <div className="grid grid-cols-2 gap-3 lg:grid-cols-5">
          <Select label="Tax year" value={year ? String(year) : ''} onChange={(event) => setParam({ year: event.target.value || null, page: null })}>
            <option value="">All years</option>
            {years.map((value) => <option key={value} value={value}>{value}</option>)}
          </Select>
          <Select label="Stage" value={stageId ? String(stageId) : ''} onChange={(event) => setParam({ stage: event.target.value || null, page: null })}>
            <option value="">All stages</option>
            {stages.map((stage) => <option key={stage.id} value={stage.id}>{stage.name}{stage.is_active ? '' : ' (turned off)'}</option>)}
          </Select>
          <Select label="Type" value={returnType ?? ''} onChange={(event) => setParam({ type: event.target.value || null, page: null })}>
            <option value="">All types</option>
            {RETURN_TYPES.map((value) => <option key={value} value={value}>{RETURN_TYPE_LABELS[value]}</option>)}
          </Select>
          <Select label="Agency" value={jurisdiction ?? ''} onChange={(event) => setParam({ agency: event.target.value || null, page: null })}>
            <option value="">All agencies</option>
            {JURISDICTIONS.map((value) => <option key={value} value={value}>{JURISDICTION_LABELS[value]}</option>)}
          </Select>
          <Select label="Payment" value={payment ?? ''} onChange={(event) => setParam({ payment: event.target.value || null, page: null })}>
            <option value="">Any payment</option>
            {PAYMENT_STATUSES.map((value) => <option key={value} value={value}>{PAYMENT_STATUS_LABELS[value]}</option>)}
          </Select>
        </div>
        <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
          <Segmented<'anyone' | 'me'>
            label="Preparer"
            value={mine ? 'me' : 'anyone'}
            options={[{ value: 'anyone', label: 'Anyone' }, { value: 'me', label: 'Assigned to me' }]}
            onChange={(value) => setParam({ assigned: value === 'me' ? 'me' : null, page: null })}
          />
          <div className="flex flex-col gap-2 sm:flex-row">
            {filtered && (
              <Button type="button" variant="ghost" onClick={clearFilters}><X aria-hidden="true" className="mr-1.5 h-4 w-4" />Clear filters</Button>
            )}
            <Link to={TAX_STAGES_PATH} className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full px-4 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10">
              <Settings2 aria-hidden="true" className="h-4 w-4" />How stages work
            </Link>
          </div>
        </div>
      </div>

      <div aria-live="polite" className="sr-only">{!loading && result ? `${result.total} returns` : ''}</div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <span className="flex flex-col gap-2 sm:flex-row">
            {filtered && <Button type="button" variant="ghost" onClick={clearFilters}>Clear filters</Button>}
            <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
          </span>
        </Alert>
      ) : loading && !result ? (
        <div className="space-y-2" role="status" aria-label="Loading returns">
          {[0, 1, 2, 3].map((row) => <Skeleton key={row} className="h-14 w-full rounded-xl" />)}
        </div>
      ) : result && result.items.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          {result.total > 0 ? (
            <>
              <h2 className="text-base font-bold text-neutral-950">This page is past the end of the list</h2>
              <Button type="button" variant="outline" className="mt-4" onClick={() => setParam({ page: null })}>Back to page 1</Button>
            </>
          ) : filtered ? (
            <>
              <h2 className="text-base font-bold text-neutral-950">No returns match</h2>
              <p className="mt-1 text-sm text-neutral-600">Try another search, or clear the filters.</p>
              <Button type="button" variant="outline" className="mt-4" onClick={clearFilters}>Clear filters</Button>
            </>
          ) : (
            <>
              <h2 className="text-base font-bold text-neutral-950">No returns yet</h2>
              <p className="mt-1 text-sm text-neutral-600">Create a return or a notice response for one of your clients.</p>
              <Button type="button" className="mt-4" onClick={() => setParam({ new: 'return' }, false)}>
                <FilePlus2 aria-hidden="true" className="mr-2 h-4 w-4" />New return
              </Button>
            </>
          )}
        </div>
      ) : result ? (
        <div className={loading ? 'opacity-60 transition-opacity motion-reduce:transition-none' : undefined} aria-busy={loading || undefined}>
          <ul className="space-y-2 sm:hidden" aria-label="Returns">
            {result.items.map((item) => (
              <li key={item.id}>
                <Link to={taxReturnPath(item.id)} className="block rounded-2xl border border-neutral-200 bg-white p-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                  <span className="flex items-start justify-between gap-3">
                    <span className="min-w-0">
                      <span className="block truncate font-semibold text-neutral-950">{item.client_display_name ?? 'Tax client'}</span>
                      <span className="block truncate text-sm text-neutral-700">{returnTitle(item)}</span>
                    </span>
                    <StageBadge item={item} />
                  </span>
                  <span className="mt-2 block text-sm text-neutral-600">Due {guamDueLabel(item.due_on)}</span>
                  <span className="mt-2 flex flex-wrap gap-1.5">
                    <SignatureBadge item={item} />
                    {item.payment_status && <Badge variant={item.payment_status === 'paid' || item.payment_status === 'waived' ? 'success' : 'outline'}>{PAYMENT_STATUS_LABELS[item.payment_status]}</Badge>}
                  </span>
                </Link>
              </li>
            ))}
          </ul>
          <div className="hidden overflow-hidden rounded-2xl border border-neutral-200 bg-white sm:block">
            <Table stickyHeader containerClassName="max-h-[calc(100dvh-22rem)] min-h-64" aria-label="Returns">
              <TableHeader>
                <TableRow>
                  <TableHead stickyLeft className="z-30 min-w-60 bg-neutral-50">Client and return</TableHead>
                  <TableHead className="bg-neutral-50">Stage</TableHead>
                  <TableHead className="whitespace-nowrap bg-neutral-50">Due (Guam, ChST)</TableHead>
                  <TableHead className="bg-neutral-50">Agency</TableHead>
                  <TableHead className="bg-neutral-50">Preparer</TableHead>
                  <TableHead className="bg-neutral-50">Signature</TableHead>
                  <TableHead className="bg-neutral-50">Payment</TableHead>
                  <TableHead className="whitespace-nowrap bg-neutral-50 text-right">Balance due</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody className="bg-white">
                {result.items.map((item) => (
                  <TableRow key={item.id} className="bg-white">
                    <TableCell stickyLeft className="bg-white py-3">
                      <Link to={taxReturnPath(item.id)} className="block min-h-10 rounded focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                        <span className="block max-w-[18rem] truncate font-semibold text-primary-800 underline-offset-4 hover:underline">{item.client_display_name ?? 'Tax client'}</span>
                        <span className="block max-w-[18rem] truncate text-xs text-neutral-600">{returnTitle(item)}</span>
                      </Link>
                    </TableCell>
                    <TableCell className="py-3"><StageBadge item={item} /></TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-neutral-700">{item.due_on ? formatDate(item.due_on) : '—'}</TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-neutral-700">{JURISDICTION_LABELS[item.jurisdiction] ?? 'Agency'}</TableCell>
                    <TableCell className="py-3 text-neutral-700">{item.assigned_to?.name ?? '—'}</TableCell>
                    <TableCell className="py-3"><SignatureBadge item={item} /></TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-neutral-700">{item.payment_status ? PAYMENT_STATUS_LABELS[item.payment_status] : '—'}</TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-right tabular-nums text-neutral-900">{formatCents(item.balance_due_cents)}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
          <nav aria-label="Return pages" className="mt-3 flex items-center justify-between gap-3 text-sm text-neutral-600">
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

      <TaxReturnFormDialog
        open={creating}
        stages={stages}
        startAsNotice={params.get('new') === 'notice'}
        clientId={clientId ?? null}
        clientName={clientId && clientName?.id === clientId ? clientName.name : undefined}
        onClose={() => setParam({ new: null })}
        onSaved={(saved) => navigate(taxReturnPath(saved.id), { replace: true })}
      />
    </div>
  );
}
