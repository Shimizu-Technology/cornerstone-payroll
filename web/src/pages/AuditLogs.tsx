import { useLocation, useSearchParams } from 'react-router';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useState, useEffect, useCallback, useMemo, useRef, type ReactElement } from 'react';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { controlClassName } from '@/components/ui/field-styles';
import { AuditChangeLines } from '@/components/audit/AuditChangeLines';
import { AuditEventDetails } from '@/components/audit/AuditEventDetails';
import { MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { Input } from '@/components/ui/input';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { ApiError, auditLogsApi, usersApi } from '@/services/api';
import type { AuditLogEntry, AuditWorkerChoice } from '@/services/api';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import type { User } from '@/types';
import { Button } from '@/components/ui/button';
import { ArrowDownUp, ChevronDown, ClipboardList, Download, RotateCcw, TriangleAlert } from 'lucide-react';
import {
  auditChangeSummary,
  auditOrigin,
  displayAuditGroupAction,
  groupAuditEntries,
  humanizeAuditKey as humanizeKey,
} from '@/lib/audit-display';
import { formatGuamDateTime } from '@/lib/utils';

type ActivityView = 'important' | 'documents' | 'all';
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
  const [selectedLogId, setSelectedLogId] = useState<number | null>(null);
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
        per_page: 50,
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
      if (!append) {
        setSelectedLogId((current) => response.data.find((log) => log.id === current)?.id || null);
      }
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
  const selectedGroup = useMemo(
    () => groups.find((group) => group.primary.id === selectedLogId) || null,
    [groups, selectedLogId]
  );
  const selectedLog = selectedGroup?.primary || null;

  return (
    <div>
      <Header title="Activity history" organizationWide={isAdmin && !companyIdFilter} description="Track who changed what, when it happened, and what changed." />

      <div className="p-4 sm:p-6 lg:p-8">
        <Card className="mb-4 p-4">
          <div className="mb-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
            <div className="min-w-0">
              <p className="font-semibold text-neutral-950">{isAdmin && !effectiveCompanyId ? 'Complete activity history' : 'Client activity history'}</p>
              <p className="text-sm text-neutral-500">
                {total === null ? 'Recorded actions' : `${total.toLocaleString()} recorded actions`} {effectiveCompanyId ? `for ${shownClientName || 'the selected client'}` : 'across the organization'}
                {workerFilter && ` · ${workerName || 'one worker'}`}
              </p>
              {/* Admins start on every client, even while working on one. Say so, and offer the one. */}
              {isAdmin && !effectiveCompanyId && activeCompany && (
                <Button className="mt-2" variant="outline" onClick={() => setFilters({ company_id: String(activeCompany.id), employee_id: undefined })}>
                  Show only {activeCompany.name}
                </Button>
              )}
            </div>
            <div className="flex flex-col gap-2 sm:flex-row">
              <Button
                variant="outline"
                onClick={() => setFilters({ sort: sortDirection === 'desc' ? 'asc' : undefined })}
              >
                <ArrowDownUp className="mr-2 h-4 w-4" />
                {sortDirection === 'desc' ? 'Newest first' : 'Oldest first'}
              </Button>
              <Button variant="outline" onClick={() => void handleExport()} disabled={isExporting}>
                <Download className="mr-2 h-4 w-4" />
                {isExporting ? 'Exporting...' : 'Export CSV'}
              </Button>
            </div>
          </div>
          {exportError && (
            <ActionFeedback retryKey={exportErrorFeedbackAttempt} tone="error" message={exportError} />
          )}
          <fieldset className="mb-4">
            <legend className="mb-2 text-xs font-bold uppercase tracking-[0.12em] text-neutral-500">Activity view</legend>
            <div className="grid grid-cols-1 gap-2 rounded-xl bg-neutral-100 p-1 sm:grid-cols-3">
              {([
                ['important', isAdmin ? 'Changes & sign-ins' : 'Changes'],
                ['documents', 'Document access'],
                ['all', 'All records'],
              ] as const).map(([value, label]) => (
                <button
                  className={`min-h-11 rounded-lg px-3 text-sm font-semibold transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${activityView === value ? 'bg-white text-neutral-950 shadow-sm' : 'text-neutral-600 hover:text-neutral-950'}`}
                  key={value}
                  type="button"
                  aria-pressed={activityView === value}
                  onClick={() => setFilters({ view: value === 'important' ? undefined : value })}
                >
                  {label}
                </button>
              ))}
            </div>
          </fieldset>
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
              <p className="mt-2 text-sm text-gray-500">Loading logs...</p>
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
          <div className="grid gap-6 xl:grid-cols-[minmax(0,1.15fr)_minmax(320px,0.85fr)]">
            <Card>
              <div className="space-y-4 p-4 xl:hidden">
                {groups.map((group) => (
                  <MobileRecordCard key={group.key} tone={selectedLogId === group.primary.id ? 'primary' : 'default'}>
                    <button
                      className="min-h-11 w-full text-left focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
                      type="button"
                      aria-expanded={selectedLogId === group.primary.id}
                      onClick={() => setSelectedLogId((current) => current === group.primary.id ? null : group.primary.id)}
                    >
                      <p className="break-words font-semibold text-neutral-950">{displayAuditGroupAction(group)}</p>
                      <ChangeSummary log={group.primary} />
                      <p className="mt-1 break-words text-sm text-neutral-500">
                        {group.primary.user_name || 'System'} • {formatGuamDateTime(group.primary.created_at)}
                      </p>
                      <p className="mt-1 break-words text-sm text-neutral-500">{auditOrigin(group.primary)}</p>
                      <div className="mt-4 grid grid-cols-2 gap-4">
                        <MobileField className="min-w-0 break-words" label="About" value={aboutRecord(group.primary)} />
                        <MobileField className="min-w-0 break-words" label="Client" value={group.primary.company_name || 'Organization-wide'} />
                      </div>
                      <span className="mt-4 flex items-center justify-between border-t border-neutral-100 pt-3 text-sm font-semibold text-primary-700">
                        {selectedLogId === group.primary.id ? 'Hide details' : 'View details'}
                        <ChevronDown
                          className={`h-4 w-4 transition-transform ${selectedLogId === group.primary.id ? 'rotate-180' : ''}`}
                          aria-hidden="true"
                        />
                      </span>
                    </button>
                    {selectedLogId === group.primary.id && (
                      <div className="mt-4 border-t border-primary-100 pt-4"><AuditEventDetails group={group} /></div>
                    )}
                  </MobileRecordCard>
                ))}
              </div>
              <div className="hidden xl:block">
                {/* Three columns, wrapping, so nothing is cut off beside the details panel at 1280. */}
                <Table className="table-fixed">
                <TableHeader>
                  <TableRow>
                    <TableHead className="w-44">When and who</TableHead>
                    <TableHead>What happened</TableHead>
                    <TableHead className="w-36">Client</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {groups.map((group) => (
                    <TableRow
                      key={group.key}
                      className={`${selectedLogId === group.primary.id ? 'bg-primary-50/70' : ''} cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300`}
                      aria-selected={selectedLogId === group.primary.id}
                      tabIndex={0}
                      onClick={() => setSelectedLogId(group.primary.id)}
                      onKeyDown={(event) => {
                        if (event.key === 'Enter' || event.key === ' ') {
                          event.preventDefault();
                          setSelectedLogId(group.primary.id);
                        }
                      }}
                    >
                      <TableCell className="whitespace-normal! align-top">
                        <span className="block text-sm text-neutral-900">{formatGuamDateTime(group.primary.created_at)}</span>
                        <span className="mt-1 block break-words text-sm text-neutral-600">{group.primary.user_name || 'System'}</span>
                        <span className="mt-1 block break-words text-sm text-neutral-600">{auditOrigin(group.primary)}</span>
                      </TableCell>
                      <TableCell className="whitespace-normal! break-words align-top">
                        <span className="block font-medium text-neutral-900">{displayAuditGroupAction(group)}</span>
                        <ChangeSummary log={group.primary} />
                        {!displayAuditGroupAction(group).includes(aboutRecord(group.primary)) && (
                          <span className="mt-1 block text-sm text-neutral-600">{aboutRecord(group.primary)}</span>
                        )}
                      </TableCell>
                      <TableCell className="whitespace-normal! break-words align-top text-sm">{group.primary.company_name || 'Organization-wide'}</TableCell>
                    </TableRow>
                  ))}
                </TableBody>
                </Table>
              </div>
              {(page < totalPages || loadMoreError) && (
                <div className="border-t border-neutral-200 px-4 py-4 text-center">
                  {loadMoreError && <p className="mb-3 text-sm text-danger-700" role="alert">{loadMoreError}</p>}
                  <Button
                    className="min-h-11"
                    variant="outline"
                    onClick={() => loadMoreError ? void fetchLogs() : setPaging({ filtersKey, page: Math.min(totalPages, page + 1) })}
                    disabled={isLoadingMore}
                  >
                    <ChevronDown className="mr-2 h-4 w-4" aria-hidden="true" />
                    {isLoadingMore ? 'Loading more activity…' : loadMoreError ? 'Try loading more activity again' : 'Load more activity'}
                  </Button>
                </div>
              )}
            </Card>

            <Card className="hidden xl:block">
              <CardHeader>
                <CardTitle>{selectedLog ? 'What happened' : 'Details'}</CardTitle>
              </CardHeader>
              <CardContent className="space-y-5">
                {selectedGroup && selectedLog ? (
                  <>
                    <div className="rounded-2xl border border-neutral-200 bg-neutral-50 px-4 py-4">
                      <p className="text-lg font-semibold text-neutral-900">{displayAuditGroupAction(selectedGroup)}</p>
                      <p className="mt-1 text-sm text-neutral-500">
                        {selectedLog.user_name || 'System'} • {formatGuamDateTime(selectedLog.created_at)}
                      </p>
                    </div>

                    <DetailList
                      rows={[
                        ['Person', selectedLog.user_name || 'System'],
                        ['About', aboutRecord(selectedLog)],
                        ['Client', selectedLog.company_name || 'Organization-wide'],
                        ['From', auditOrigin(selectedLog)],
                      ]}
                    />

                    <AuditEventDetails group={selectedGroup} />
                  </>
                ) : (
                  <p className="text-sm text-neutral-500">Choose an entry to see everything recorded about it.</p>
                )}
              </CardContent>
            </Card>
          </div>
        )}
      </div>
    </div>
  );
}

const ROW_CHANGE_LIMIT = 4;

function aboutRecord(log: AuditLogEntry): string {
  return log.display_subject || log.subject_name || humanizeKey(log.record_type || 'General');
}

function ChangeSummary({ log }: { log: AuditLogEntry }): ReactElement | null {
  const summary = auditChangeSummary(log);
  // A pay change and a payroll calculation have their own shorter wording.
  const hasOwnWording = log.action === 'employee#compensation_changed' || (log.detail_lines?.length ?? 0) > 0;
  const said = (log.changes?.groups.length ?? 0) + (log.changes?.notes.length ?? 0);
  if (said > 0 && !(summary && hasOwnWording)) return <AuditChangeLines log={log} limit={ROW_CHANGE_LIMIT} />;
  return summary ? <span className="mt-1 block break-words text-sm text-neutral-800">{summary}</span> : null;
}

function DetailList({ rows }: { rows: Array<[string, string]> }) {
  return (
    <div className="space-y-3">
      {rows.map(([label, value]) => (
        <div key={label} className="flex items-start justify-between gap-4 rounded-xl border border-neutral-200 px-4 py-3">
          <p className="text-sm font-medium text-neutral-500">{label}</p>
          <p className="text-right text-sm text-neutral-900">{value}</p>
        </div>
      ))}
    </div>
  );
}
