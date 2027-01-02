import { useLocation, useSearchParams } from 'react-router';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useState, useEffect, useCallback, useMemo, useRef, type ReactElement } from 'react';
import { Header } from '@/components/layout/Header';
import { Card } from '@/components/ui/card';
import { controlClassName } from '@/components/ui/field-styles';
import { ActionMenu } from '@/components/ui/action-menu';
import { AuditEventList } from '@/components/audit/AuditEventList';
import { Input } from '@/components/ui/input';
import { ApiError, auditLogsApi, usersApi } from '@/services/api';
import type { AuditLogEntry, AuditWorkerChoice } from '@/services/api';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import type { User } from '@/types';
import { Button } from '@/components/ui/button';
import { ArrowDownUp, ChevronDown, ClipboardList, Download, RotateCcw, TriangleAlert } from 'lucide-react';
import { groupAuditEntries } from '@/lib/audit-display';

type ActivityView = 'important' | 'documents' | 'all';
const PER_PAGE = 20;
const ACTIVITY_VIEWS: ActivityView[] = ['important', 'documents', 'all'];

export function AuditLogs(): ReactElement {
  const { activeCompanyId } = useCompany();

  // Every filter lives in the link (so it can be sent to a coworker), and
  // plain navigation back to Activity history, with no query, drops them.
  return <CompanyActivityHistory key={activeCompanyId ?? 'unselected'} />;
}

function CompanyActivityHistory(): ReactElement {
  const [searchParams, setSearchParams] = useSearchParams();
  const { isAdmin } = useAuth();
  const { activeCompany, companies } = useCompany();
  const activeCompanyId = activeCompany?.id ?? null;
  const recordIdFilter = Number(searchParams.get('record_id')) || undefined;
  const companyIdFilter = Number(searchParams.get('company_id')) || undefined;
  const workerFilter = Number(searchParams.get('employee_id')) || undefined;
  const actionFilter = searchParams.get('action') || '';
  const recordTypeFilter = searchParams.get('record_type') || '';
  const userFilter = searchParams.get('user_id') || '';
  const fromFilter = searchParams.get('from') || '';
  const toFilter = searchParams.get('to') || '';
  const sortDirection: 'asc' | 'desc' = searchParams.get('sort') === 'asc' ? 'asc' : 'desc';
  const viewParam = searchParams.get('view') as ActivityView | null;
  const activityView: ActivityView = viewParam && ACTIVITY_VIEWS.includes(viewParam) ? viewParam : 'important';
  // The client whose history is shown: the one in the link, else (for people
  // who see one client at a time) the selected client.
  const effectiveCompanyId = companyIdFilter ?? (isAdmin ? undefined : activeCompanyId ?? undefined);
  const [logs, setLogs] = useState<AuditLogEntry[]>([]);
  const [isLoading, setIsLoading] = useState(true);
  const [isLoadingMore, setIsLoadingMore] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [errorCode, setErrorCode] = useState<string | null>(null);
  const [loadMoreError, setLoadMoreError] = useState<string | null>(null);
  const [users, setUsers] = useState<User[]>([]);
  const [workers, setWorkers] = useState<{ companyId: number; choices: AuditWorkerChoice[] } | null>(null);
  const [workersError, setWorkersError] = useState(false);
  const [loadedWorker, setLoadedWorker] = useState<{ companyId: number | undefined; employeeId: number; name: string } | null>(null);
  // The page belongs to one visit of one link. When the link changes any way
  // (a filter, Back, the menu link, a pasted link), the list starts again from
  // page 1 instead of adding the new list's page 2 onto the old one.
  const location = useLocation();
  const filtersKey = `${location.key}?${searchParams.toString()}`;
  const [paging, setPaging] = useState<{ filtersKey: string; page: number }>({ filtersKey, page: 1 });
  if (paging.filtersKey !== filtersKey) setPaging({ filtersKey, page: 1 });
  const page = paging.filtersKey === filtersKey ? paging.page : 1;
  const [totalPages, setTotalPages] = useState(1);
  // The count belongs to the filters it was counted with, never to the next ones.
  const countKey = [effectiveCompanyId, workerFilter, actionFilter, recordTypeFilter, recordIdFilter, activityView, userFilter, fromFilter, toFilter].join('|');
  const [loadedTotal, setLoadedTotal] = useState<{ countKey: string; count: number } | null>(null);
  const total = loadedTotal?.countKey === countKey ? loadedTotal.count : null;
  const [isExporting, setIsExporting] = useState(false);
  const [moreFiltersOpen, setMoreFiltersOpen] = useState<boolean | null>(null);
  const [exportError, setExportError, exportErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const latestRequestId = useRef(0);

  /** Change filters in the link; every change starts from the first page. */
  const setFilters = useCallback((changes: Record<string, string | undefined>) => {
    setSearchParams((current) => {
      const next = new URLSearchParams(current);
      Object.entries(changes).forEach(([key, value]) => {
        if (value) next.set(key, value);
        else next.delete(key);
      });
      return next;
    }, { replace: true });
  }, [setSearchParams]);

  const fetchLogs = useCallback(async () => {
    const requestId = ++latestRequestId.current;
    const append = page > 1;
    if (append) {
      setIsLoadingMore(true);
      setLoadMoreError(null);
    } else {
      setIsLoading(true);
      setError(null);
      setErrorCode(null);
      setLoadMoreError(null);
    }
    try {
      const response = await auditLogsApi.list({
        action_filter: actionFilter || undefined,
        record_type: recordTypeFilter || undefined,
        record_id: recordIdFilter,
        event_category: activityView === 'documents' ? 'document_access' : undefined,
        exclude_event_category: activityView === 'important' ? 'document_access' : undefined,
        user_id: isAdmin && userFilter ? parseInt(userFilter, 10) : undefined,
        from: fromFilter || undefined,
        to: toFilter || undefined,
        page,
        per_page: PER_PAGE,
        sort_direction: sortDirection,
        company_id: effectiveCompanyId,
        employee_id: workerFilter,
      });
      if (requestId !== latestRequestId.current) return;
      setLoadedWorker(workerFilter && response.meta.worker
        ? { companyId: effectiveCompanyId, employeeId: workerFilter, name: response.meta.worker.name }
        : null);

      setLogs((current) => {
        if (!append) return response.data;

        const seen = new Set(current.map((log) => log.id));
        return [...current, ...response.data.filter((log) => !seen.has(log.id))];
      });
      setTotalPages(response.meta.total_pages || 1);
      setLoadedTotal({ countKey, count: response.meta.total_count });
    } catch (err) {
      if (requestId !== latestRequestId.current) return;

      const message = err instanceof Error ? err.message : 'Failed to load audit logs';
      if (append) setLoadMoreError(message);
      else {
        setError(message);
        const data = err instanceof ApiError && err.data && typeof err.data === 'object' ? err.data as { code?: unknown } : null;
        setErrorCode(typeof data?.code === 'string' ? data.code : null);
      }
    } finally {
      if (requestId === latestRequestId.current) {
        setIsLoading(false);
        setIsLoadingMore(false);
      }
    }
  }, [actionFilter, effectiveCompanyId, workerFilter, recordIdFilter, activityView, isAdmin, recordTypeFilter, userFilter, fromFilter, toFilter, page, sortDirection, countKey]);

  const handleExport = async () => {
    setIsExporting(true);
    setExportError(null);
    try {
      const result = await auditLogsApi.exportCsv({
        action_filter: actionFilter || undefined,
        record_type: recordTypeFilter || undefined,
        record_id: recordIdFilter,
        event_category: activityView === 'documents' ? 'document_access' : undefined,
        exclude_event_category: activityView === 'important' ? 'document_access' : undefined,
        user_id: isAdmin && userFilter ? parseInt(userFilter, 10) : undefined,
        from: fromFilter || undefined,
        to: toFilter || undefined,
        sort_direction: sortDirection,
        company_id: effectiveCompanyId,
        employee_id: workerFilter,
      });
      const url = URL.createObjectURL(result.blob);
      const anchor = document.createElement('a');
      anchor.href = url;
      anchor.download = result.filename || 'audit-history.csv';
      document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      window.setTimeout(() => URL.revokeObjectURL(url), 1_000);
    } catch (err) {
      setExportError(err instanceof Error ? err.message : 'Failed to export audit history');
    } finally {
      setIsExporting(false);
    }
  };

  const fetchUsers = useCallback(async () => {
    if (!isAdmin) {
      setUsers([]);
      return;
    }

    try {
      const response = await usersApi.list();
      setUsers(response.data);
    } catch {
      setUsers([]);
    }
  }, [isAdmin]);

  useEffect(() => {
    void fetchLogs();
  }, [fetchLogs]);

  useEffect(() => {
    void fetchUsers();
  }, [fetchUsers]);

  // The worker filter's choices: everyone on the chosen client, people who left included.
  useEffect(() => {
    if (!effectiveCompanyId) {
      setWorkers(null);
      return undefined;
    }
    let cancelled = false;
    setWorkersError(false);
    auditLogsApi.workers(effectiveCompanyId)
      .then((response) => { if (!cancelled) setWorkers({ companyId: effectiveCompanyId, choices: response.data }); })
      .catch(() => { if (!cancelled) { setWorkers(null); setWorkersError(true); } });
    return () => { cancelled = true; };
  }, [effectiveCompanyId]);

  const workerChoices = workers && workers.companyId === effectiveCompanyId ? workers.choices : [];
  // A link may name an earlier linked record: show it as that person's choice.
  const selectedWorkerChoice = workerFilter ? workerChoices.find((choice) => choice.record_ids.includes(workerFilter)) : undefined;
  const workerName = selectedWorkerChoice?.name
    ?? (loadedWorker && loadedWorker.companyId === effectiveCompanyId && loadedWorker.employeeId === workerFilter ? loadedWorker.name : null);
  const clientChoices = useMemo(() => [...companies].sort((a, b) => a.name.localeCompare(b.name)), [companies]);
  const shownClientName = effectiveCompanyId
    ? clientChoices.find((company) => company.id === effectiveCompanyId)?.name || (effectiveCompanyId === activeCompanyId ? activeCompany?.name : null)
    : null;

  const hasActiveFilters = Boolean(
    actionFilter || recordTypeFilter || recordIdFilter || companyIdFilter || workerFilter || (isAdmin && userFilter) || fromFilter || toFilter || activityView !== 'important'
  );

  // The filters behind "More filters". One that is on keeps them open, so a
  // link never narrows the list without showing how.
  const moreFilterCount = [isAdmin && userFilter, recordTypeFilter, recordIdFilter, fromFilter, toFilter].filter(Boolean).length;
  const showMoreFilters = moreFiltersOpen ?? moreFilterCount > 0;

  const clearFilters = (): void => {
    setMoreFiltersOpen(null);
    if (searchParams.toString()) setSearchParams({}, { replace: true });
    setPaging({ filtersKey: '', page: 1 });
  };

  const groups = useMemo(() => groupAuditEntries(logs), [logs]);
  return (
    <div>
      <Header title="Activity history" organizationWide={isAdmin && !companyIdFilter} description="Track who changed what, when it happened, and what changed." />

      <div className="p-4 sm:p-6 lg:p-8">
        <Card className="mb-4 p-4">
          <div className="mb-4 flex items-start justify-between gap-3">
            <div className="min-w-0">
              <p className="text-sm text-neutral-700" role="status">
                {total === null ? 'Recorded actions' : `${total.toLocaleString()} recorded ${total === 1 ? 'action' : 'actions'}`} {effectiveCompanyId ? `for ${shownClientName || 'the selected client'}` : 'for the whole firm, every client'}
                {workerFilter && ` · ${workerName || 'one worker'}`}
              </p>
              {/* Admins start on every client, even while working on one. Say so, and offer the one. */}
              {isAdmin && !effectiveCompanyId && activeCompany && (
                <Button className="mt-2" variant="outline" onClick={() => setFilters({ company_id: String(activeCompany.id), employee_id: undefined })}>
                  Show only {activeCompany.name}
                </Button>
              )}
            </div>
            <ActionMenu menuLabel="More for activity history" items={[
              { key: 'sort', label: sortDirection === 'desc' ? 'Show oldest first' : 'Show newest first', icon: <ArrowDownUp className="h-4 w-4" aria-hidden="true" />,
                onSelect: () => setFilters({ sort: sortDirection === 'desc' ? 'asc' : undefined }) },
              { key: 'export', label: isExporting ? 'Downloading…' : 'Download as a spreadsheet (CSV)', icon: <Download className="h-4 w-4" aria-hidden="true" />,
                onSelect: () => { if (!isExporting) void handleExport(); } },
            ]} />
          </div>
          {exportError && (
            <ActionFeedback retryKey={exportErrorFeedbackAttempt} tone="error" message={exportError} />
          )}
          <div role="group" aria-label="What to show" className="mb-4 flex gap-1 overflow-x-auto rounded-xl bg-neutral-100 p-1">
            {([
              ['important', isAdmin ? 'Changes & sign-ins' : 'Changes'],
              ['documents', 'Files opened'],
              ['all', 'Everything'],
            ] as const).map(([value, label]) => (
              <button
                className={`min-h-11 flex-1 whitespace-nowrap rounded-lg px-3 text-sm font-semibold transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 sm:min-h-10 ${activityView === value ? 'bg-white text-neutral-950 shadow-sm' : 'text-neutral-600 hover:text-neutral-950'}`}
                key={value}
                type="button"
                aria-pressed={activityView === value}
                onClick={() => setFilters({ view: value === 'important' ? undefined : value })}
              >
                {label}
              </button>
            ))}
          </div>
          <div className="grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3">
            <div className="space-y-1.5 text-sm font-medium text-neutral-700">
              <label className="block" htmlFor="audit-client-filter">Client</label>
              <select
                id="audit-client-filter"
                className={controlClassName()}
                value={effectiveCompanyId ? String(effectiveCompanyId) : ''}
                onChange={(event) => setFilters({ company_id: event.target.value || undefined, employee_id: undefined })}
              >
                {isAdmin && <option value="">All clients</option>}
                {effectiveCompanyId && !clientChoices.some((company) => company.id === effectiveCompanyId) && (
                  <option value={effectiveCompanyId}>{shownClientName || 'Selected client'}</option>
                )}
                {clientChoices.map((company) => <option key={company.id} value={company.id}>{company.name}</option>)}
              </select>
            </div>
            <div className="space-y-1.5 text-sm font-medium text-neutral-700">
              <label className="block" htmlFor="audit-worker-filter">Worker</label>
              <select
                id="audit-worker-filter"
                className={controlClassName()}
                value={workerFilter ? String(selectedWorkerChoice?.id ?? workerFilter) : ''}
                disabled={!effectiveCompanyId}
                aria-describedby="audit-worker-filter-help"
                onChange={(event) => setFilters({ employee_id: event.target.value || undefined })}
              >
                <option value="">Everyone</option>
                {workerFilter && !selectedWorkerChoice && <option value={workerFilter}>{workerName || 'Selected worker'}</option>}
                {workerChoices.map((choice) => (
                  <option key={choice.id} value={choice.id}>{choice.note ? `${choice.name} (${choice.note})` : choice.name}</option>
                ))}
              </select>
              <span id="audit-worker-filter-help" className="block text-xs font-normal text-neutral-600">
                {!effectiveCompanyId ? 'Choose a client first.' : workersError ? 'The worker list didn’t load. Reload the page to try again.' : 'Includes people who left.'}
              </span>
            </div>
            <Input
              id="audit-action-filter"
              label="Search"
              placeholder="A name, or an action like “approve”"
              value={actionFilter}
              onChange={(e) => setFilters({ action: e.target.value || undefined })}
            />
          </div>
          <button
            type="button"
            className="mt-3 inline-flex min-h-11 items-center gap-2 rounded-lg px-1 text-sm font-semibold text-primary-700 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
            aria-expanded={showMoreFilters}
            aria-controls="audit-more-filters"
            onClick={() => setMoreFiltersOpen(!showMoreFilters)}
          >
            {showMoreFilters ? 'Fewer filters' : 'More filters'}{moreFilterCount > 0 ? ` (${moreFilterCount} on)` : ''}
            <ChevronDown className={`h-4 w-4 transition-transform ${showMoreFilters ? 'rotate-180' : ''}`} aria-hidden="true" />
          </button>
          <div id="audit-more-filters" hidden={!showMoreFilters} className={showMoreFilters ? 'mt-2 grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3' : undefined}>
            {isAdmin && <div className="space-y-1.5 text-sm font-medium text-neutral-700">
              <label className="block" htmlFor="audit-person-filter">Changed by</label>
              <select
                id="audit-person-filter"
                className={controlClassName()}
                value={userFilter}
                onChange={(e) => setFilters({ user_id: e.target.value || undefined })}
              >
                <option value="">Anyone</option>
                {users.map((user) => (
                  <option key={user.id} value={user.id}>
                    {user.name} ({user.email})
                  </option>
                ))}
              </select>
            </div>}
            <Input
              id="audit-record-filter"
              label="Kind of record"
              placeholder="Like “employee” or “pay period”"
              value={recordTypeFilter}
              onChange={(e) => setFilters({ record_type: e.target.value || undefined })}
            />
            <Input id="audit-record-id-filter" label="Record number" inputMode="numeric" value={recordIdFilter ?? ''}
              onChange={(event) => setFilters({ record_id: String(Number(event.target.value) || '') || undefined })} />
            <Input
              id="audit-from-filter"
              label="From"
              type="datetime-local"
              value={fromFilter}
              onChange={(e) => setFilters({ from: e.target.value || undefined })}
            />
            <Input
              id="audit-to-filter"
              label="To"
              type="datetime-local"
              value={toFilter}
              onChange={(e) => setFilters({ to: e.target.value || undefined })}
            />
          </div>
          <div className="mt-3 flex min-h-11 flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
            <p className="text-xs text-neutral-600">The page’s link keeps these filters, so you can send it to a coworker.</p>
            {hasActiveFilters && (
              <Button variant="outline" onClick={clearFilters}>
                <RotateCcw className="mr-2 h-4 w-4" aria-hidden="true" />
                Clear all filters
              </Button>
            )}
          </div>
        </Card>

        {error ? (
          <Card className="flex min-h-72 flex-col items-center justify-center border-danger-200 p-8 text-center">
            <div className="flex h-12 w-12 items-center justify-center rounded-2xl bg-danger-50 text-danger-700">
              <TriangleAlert className="h-6 w-6" aria-hidden="true" />
            </div>
            <h2 className="mt-4 text-lg font-semibold text-neutral-950">Activity history could not be loaded</h2>
            <p className="mt-2 max-w-md text-sm text-neutral-500">{error}</p>
            {errorCode === 'worker_not_found' ? (
              <Button className="mt-4" variant="outline" onClick={() => setFilters({ employee_id: undefined })}>
                <RotateCcw className="mr-2 h-4 w-4" aria-hidden="true" />
                Show everyone
              </Button>
            ) : (
              <Button className="mt-4" variant="outline" onClick={() => void fetchLogs()}>
                <RotateCcw className="mr-2 h-4 w-4" aria-hidden="true" />
                Try again
              </Button>
            )}
          </Card>
        ) : isLoading ? (
          <div className="flex items-center justify-center py-12">
            <div className="text-center">
              <div className="mx-auto h-8 w-8 animate-spin rounded-full border-b-2 border-primary-600" />
              <p className="mt-2 text-sm text-gray-500">Loading activity…</p>
            </div>
          </div>
        ) : logs.length === 0 ? (
          <Card className="flex min-h-72 flex-col items-center justify-center p-8 text-center">
            <div className="flex h-12 w-12 items-center justify-center rounded-2xl bg-primary-50 text-primary-700">
              <ClipboardList className="h-6 w-6" aria-hidden="true" />
            </div>
            <h2 className="mt-4 text-lg font-semibold text-neutral-950">
              {hasActiveFilters ? 'No activity matches these filters' : 'No activity recorded yet'}
            </h2>
            <p className="mt-2 max-w-md text-sm text-neutral-500">
              {hasActiveFilters
                ? 'Clear the current filters to return to the complete activity history.'
                : 'Recorded changes for this client will appear here as payroll work is completed.'}
            </p>
            <Button className="mt-4" variant="outline" onClick={hasActiveFilters ? clearFilters : () => void fetchLogs()}>
              <RotateCcw className="mr-2 h-4 w-4" aria-hidden="true" />
              {hasActiveFilters ? 'Clear filters' : 'Refresh history'}
            </Button>
          </Card>
        ) : (
          <Card className="overflow-hidden">
            <AuditEventList groups={groups} showClient={!effectiveCompanyId} />
            <div className="flex flex-col items-center gap-2 border-t border-neutral-200 px-4 py-4 text-center">
              {loadMoreError && <p className="text-sm text-danger-700" role="alert">{loadMoreError}</p>}
              {total !== null && <p className="text-sm text-neutral-600">Showing {Math.min(logs.length, total).toLocaleString()} of {total.toLocaleString()}</p>}
              {(page < totalPages || loadMoreError) && (
                <Button
                  variant="outline"
                  onClick={() => loadMoreError ? void fetchLogs() : setPaging({ filtersKey, page: Math.min(totalPages, page + 1) })}
                  disabled={isLoadingMore}
                >
                  <ChevronDown className="mr-2 h-4 w-4" aria-hidden="true" />
                  {isLoadingMore ? 'Loading more…' : loadMoreError ? 'Try again' : `Show ${PER_PAGE} more`}
                </Button>
              )}
            </div>
          </Card>
        )}
      </div>
    </div>
  );
}
