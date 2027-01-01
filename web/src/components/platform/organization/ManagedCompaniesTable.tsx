import { useEffect, useId, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { Link, useLocation, useSearchParams } from 'react-router';
import { LockKeyhole, Search } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Table, TableBody, TableCell, TableHeader, TableRow } from '@/components/ui/table';
import { companyPackagePath } from '@/lib/routes';
import { cn } from '@/lib/utils';
import {
  PAYER_LABELS, PLAN_LABELS, moduleLabel,
  type ManagedCompanyEntitlement, type PlatformCatalog,
} from '@/services/platform-entitlements';

const COMPANY_FILTERS = [
  { id: 'all', label: 'All' },
  { id: 'live', label: 'Your clients' },
  { id: 'no_plan', label: 'No plan yet' },
  { id: 'demo_practice', label: 'Practice clients' },
  { id: 'inactive', label: 'Inactive' },
] as const;
type CompanyFilter = typeof COMPANY_FILTERS[number]['id'];

const SEARCH_DELAY_MS = 250;
// Opaque on every header cell, so rows scrolling underneath never show through.
const HEADER_CELL = 'sticky top-0 whitespace-nowrap bg-neutral-50 px-4 py-3 text-left text-xs font-medium text-neutral-600';
const STICKY_COLUMN_EDGE = 'border-r border-neutral-200 shadow-[12px_0_18px_-14px_rgba(15,23,42,0.45)]';

/** Counted against the client limit: active, live payroll, not a demo or practice copy. */
const countsAsLiveClient = (company: ManagedCompanyEntitlement) =>
  company.active && company.live_payroll && !company.demo && !company.practice_copy;

function matchesFilter(company: ManagedCompanyEntitlement, filter: CompanyFilter): boolean {
  if (filter === 'live') return countsAsLiveClient(company);
  if (filter === 'no_plan') return company.legacy && !company.practice_copy;
  if (filter === 'demo_practice') return company.demo || company.practice_copy;
  if (filter === 'inactive') return !company.active;
  return true;
}

type Status = { label: string; variant: 'success' | 'info' | 'outline' | 'default' };

/** One badge per filter a company matches, so each chip's count equals the rows showing its badge (an inactive demo is both). */
function statusesOf(company: ManagedCompanyEntitlement): Status[] {
  const statuses: Status[] = [];
  if (company.practice_copy) statuses.push({ label: 'Practice copy', variant: 'outline' });
  else if (company.demo) statuses.push({ label: 'Demo', variant: 'info' });
  if (!company.active) statuses.push({ label: 'Inactive', variant: 'default' });
  if (statuses.length) return statuses;
  return [company.live_payroll ? { label: 'Running payroll', variant: 'success' } : { label: 'Not live yet', variant: 'default' }];
}

const PHONE = '(max-width: 639px)';
const onPhoneChange = (changed: () => void) => {
  const media = window.matchMedia?.(PHONE);
  media?.addEventListener('change', changed);
  return () => media?.removeEventListener('change', changed);
};
/** On a phone each client is a card; the table's last columns would be off screen. */
const usePhone = () => useSyncExternalStore(onPhoneChange, () => window.matchMedia?.(PHONE).matches ?? false);

function planOf(company: ManagedCompanyEntitlement): string {
  if (company.practice_copy) return 'No plan needed';
  return company.legacy || !company.plan_key ? 'No plan yet' : `${PLAN_LABELS[company.plan_key]} plan`;
}

function readCompanyFilter(value: string | null): CompanyFilter {
  return COMPANY_FILTERS.some((item) => item.id === value) ? value as CompanyFilter : 'all';
}

// The address bar's params right now. react-router hands a functional update
// the params from the render that created it, so a write landing after a newer
// one (the search box's debounced q after a filter click on a slow device)
// would otherwise drop that newer change.
function currentParams(): URLSearchParams {
  return new URLSearchParams(window.location.search);
}

/**
 * Every company the organization manages, with its plan, add-ons, payer and
 * enforcement. Search and filter live in the URL (q, show) so they survive
 * reload and Back; each name opens that company's package and offers a way
 * back here.
 */
export function ManagedCompaniesTable({ companies, catalog }: { companies: ManagedCompanyEntitlement[]; catalog: PlatformCatalog | null }) {
  const [params, setParams] = useSearchParams();
  const location = useLocation();
  const phone = usePhone();
  const searchId = useId();
  const captionId = useId();
  const query = params.get('q') ?? '';
  const filter = readCompanyFilter(params.get('show'));
  const [search, setSearch] = useState(query);
  // The q this box last wrote, so its own debounced write landing never overwrites what's being typed.
  const written = useRef<string | null>(null);

  // Back and Forward change the URL under the box; follow it.
  useEffect(() => {
    if (query === written.current) return;
    written.current = null;
    setSearch(query);
  }, [query]);

  // Typing replaces the history entry instead of adding one per letter.
  useEffect(() => {
    if (search === query) return;
    const timer = window.setTimeout(() => {
      written.current = search.trim() ? search : '';
      setParams(() => {
        const next = currentParams();
        if (search.trim()) next.set('q', search); else next.delete('q');
        return next;
      }, { replace: true });
    }, SEARCH_DELAY_MS);
    return () => window.clearTimeout(timer);
  }, [query, search, setParams]);

  function selectFilter(next: CompanyFilter) {
    setParams(() => {
      const updated = currentParams();
      if (next === 'all') updated.delete('show'); else updated.set('show', next);
      return updated;
    });
  }

  const needle = query.trim().toLowerCase();
  const visible = useMemo(() => companies.filter((company) =>
    matchesFilter(company, filter) && (!needle || company.name.toLowerCase().includes(needle))), [companies, filter, needle]);
  const returnTo = `${location.pathname}${location.search}`;
  const packagePath = (company: ManagedCompanyEntitlement) => `${companyPackagePath(company.id)}?${new URLSearchParams({ return_to: returnTo })}`;
  const counts = useMemo(() => Object.fromEntries(COMPANY_FILTERS.map((item) =>
    [item.id, companies.filter((company) => matchesFilter(company, item.id)).length])) as Record<CompanyFilter, number>, [companies]);

  return (
    <Card>
      <CardHeader className="space-y-1">
        <CardTitle>Each client’s plan</CardTitle>
        <p className="text-sm text-neutral-600">The plan each client is on and who pays for it. Choose a name to open it.</p>
      </CardHeader>
      <CardContent className="min-w-0 space-y-3">
        <div className="relative max-w-md">
          <label htmlFor={searchId} className="sr-only">Search clients</label>
          <Search aria-hidden="true" className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-500" />
          <input id={searchId} type="search" value={search} placeholder="Search clients" autoComplete="off"
            onChange={(event) => setSearch(event.target.value)}
            className="min-h-11 w-full rounded-full border border-neutral-300 bg-white pl-9 pr-4 text-base focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:min-h-10 sm:text-sm" />
        </div>
        {/* A chip row that scrolls sideways on its own, never the page (UI-01). */}
        <div role="group" aria-label="Filter clients" data-scroll-row className="-mx-1 flex flex-nowrap gap-2 overflow-x-auto px-1 pb-1 [scrollbar-width:thin]">
          {COMPANY_FILTERS.map((item) => (
            <button key={item.id} type="button" aria-pressed={filter === item.id} onClick={() => selectFilter(item.id)}
              className={cn('inline-flex min-h-11 flex-none items-center gap-1.5 rounded-full border px-3.5 text-sm font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-9',
                filter === item.id ? 'border-primary-300 bg-primary-50 text-primary-900' : 'border-neutral-300 bg-white text-neutral-700 hover:border-neutral-400')}>
              {item.label}
              <span className="tabular-nums text-neutral-600">{counts[item.id]}</span>
            </button>
          ))}
        </div>
        <p id={captionId} className="text-sm text-neutral-600" aria-live="polite">
          Showing {visible.length} of {companies.length} {companies.length === 1 ? 'client' : 'clients'}
        </p>
        {visible.length === 0
          ? <div className="rounded-xl border border-dashed border-neutral-300 p-6 text-center text-sm text-neutral-700">
            {companies.length === 0
              ? 'Your firm has no clients yet. Add one from All clients.'
              : 'No clients match. Clear the search or choose All.'}
          </div>
          : phone ? (
            <ul aria-describedby={captionId} className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
              {visible.map((company) => (
                <li key={company.id} className="space-y-1.5 p-3 text-sm text-neutral-700">
                  <div className="flex items-start justify-between gap-3">
                    <Link to={packagePath(company)} className="inline-flex min-h-11 min-w-0 items-center font-medium text-primary-800 underline-offset-4 [overflow-wrap:anywhere] hover:underline">{company.name}</Link>
                    <span className="flex flex-none flex-wrap justify-end gap-1 pt-2.5">
                      {statusesOf(company).map((status) => <Badge key={status.label} variant={status.variant}>{status.label}</Badge>)}
                    </span>
                  </div>
                  <p>{planOf(company)}{company.payer_type ? ` · ${PAYER_LABELS[company.payer_type]}` : ''}</p>
                  {company.addon_module_keys.length > 0 && <p>Also has {company.addon_module_keys.map((key) => moduleLabel(key, catalog)).join(', ')}</p>}
                </li>
              ))}
            </ul>
          )
          // The table scrolls inside its own box both ways; its header row and company column stay put (UI-03).
          // Plain cells with their own sticky classes: the corner (30) sits over the header (20), which sits over the company column (10).
          : <Table aria-describedby={captionId} containerClassName="max-h-[28rem] rounded-xl border border-neutral-200">
            <TableHeader>
              <TableRow className="hover:bg-transparent">
                <th scope="col" className={cn(HEADER_CELL, STICKY_COLUMN_EDGE, 'left-0 z-30')}>Client</th>
                {['Status', 'Plan', 'Extras', 'Who pays', 'Blocks what’s not in the plan'].map((label) => (
                  <th key={label} scope="col" className={cn(HEADER_CELL, 'z-20')}>{label}</th>
                ))}
              </TableRow>
            </TableHeader>
            <TableBody>
              {visible.map((company) => {
                return (
                  <TableRow key={company.id} className="bg-white">
                    <th scope="row" className={cn(STICKY_COLUMN_EDGE, 'sticky left-0 z-10 min-w-[150px] max-w-[11rem] whitespace-normal bg-inherit px-4 py-3 text-left text-sm font-medium text-neutral-900 sm:min-w-[190px] sm:max-w-[16rem]')}>
                      <Link to={packagePath(company)}
                        className="inline-flex min-h-11 items-center break-words text-primary-800 underline-offset-4 hover:underline focus-visible:rounded focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-0">
                        {company.name}
                      </Link>
                    </th>
                    <TableCell className="px-4 py-3">
                      <span className="flex flex-wrap gap-1">
                        {statusesOf(company).map((status) => <Badge key={status.label} variant={status.variant}>{status.label}</Badge>)}
                      </span>
                    </TableCell>
                    <TableCell className="px-4 py-3">
                      {company.practice_copy ? <span className="text-neutral-600">No package</span>
                        : company.legacy || !company.plan_key ? <Badge variant="warning">No plan yet</Badge>
                          : <span className="font-medium text-neutral-900">{PLAN_LABELS[company.plan_key]}</span>}
                    </TableCell>
                    <TableCell className="px-4 py-3 text-neutral-700">
                      {company.addon_module_keys.length ? company.addon_module_keys.map((key) => moduleLabel(key, catalog)).join(', ') : 'None'}
                    </TableCell>
                    <TableCell className="px-4 py-3 text-neutral-700">{company.payer_type ? PAYER_LABELS[company.payer_type] : 'Not set'}</TableCell>
                    <TableCell className="px-4 py-3">
                      <span className="inline-flex items-center gap-1 text-neutral-800">
                        {company.enforcement_mode === 'enforced' && <LockKeyhole aria-hidden="true" className="h-3.5 w-3.5" />}
                        {company.enforcement_mode === 'enforced' ? 'Yes' : 'No'}
                      </span>
                    </TableCell>
                  </TableRow>
                );
              })}
            </TableBody>
          </Table>}
      </CardContent>
    </Card>
  );
}
