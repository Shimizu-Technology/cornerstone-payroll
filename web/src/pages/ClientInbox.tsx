import { formatGuamDateTimeShort } from '@/lib/utils';
import { useCallback, useEffect, useLayoutEffect, useRef, useState, type ReactElement } from 'react';
import { useLocation, useNavigate, useSearchParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { FirmHrTaskQueuePanel } from '@/components/client-portal/FirmHrTaskQueuePanel';
import { FirmPayrollRunBoardPanel } from '@/components/client-portal/FirmPayrollRunBoardPanel';
import { InboxPayrollWork } from '@/components/client-portal/InboxPayrollWork';
import { Button } from '@/components/ui/button';
import { DemoBadge } from '@/components/ui/demo-badge';
import { Select } from '@/components/ui/select';
import { Card, CardContent } from '@/components/ui/card';
import { useCompany } from '@/contexts/CompanyContext';
import { useAuth } from '@/contexts/AuthContext';
import { clientInboxApi, formatHrTaskDueDate, HR_DUE_WINDOW_LABEL, mergeInboxRows, type HrTaskQueueItem, type InboxCounts, type InboxRow, type RunBoardRow, type WaitingOnClientItem } from '@/services/clientInbox';
import { RemittanceQueueLink } from '@/components/payroll/RemittanceQueueLink';
import { NextPayPeriodReadiness } from '@/components/payroll/NextPayPeriodReadiness';
import type { PayPeriodReadinessAlert } from '@/services/clientInbox';
import { appScroller, onAppScroll } from '@/lib/app-scroll';

const labels = {
  message: 'Message',
  document: 'Client upload',
  employee_change: 'Change request',
  employee_verification: 'To verify',
  lifecycle_activation_blocked: 'Mode switch blocked',
  payroll_submission: 'Pay period files',
  payroll_review: 'Payroll review',
  file_request: 'File request',
  hr_task: 'HR task',
};
const scrollPositions = new Map<string, number>();

const some = (count: number | undefined, one: string, many: string): string => count ? `${count} ${count === 1 ? one : many}` : '';

/** What the unread number is made of. The parts always add up to it. */
function unreadParts(counts: InboxCounts): string {
  const other = counts.unread_count - counts.unread_messages - counts.unread_documents;
  const parts = [
    some(counts.unread_messages, 'conversation', 'conversations'),
    some(counts.unread_documents, 'file', 'files'),
    some(Math.max(0, other), 'other update', 'other updates'),
  ].filter(Boolean);
  return parts.join(' · ') || 'Nothing new from your clients';
}

/** What's waiting, naming only the kinds that have something in them. */
function waitingParts(counts: InboxCounts, countsEveryKind: boolean): string {
  return [
    some(counts.waiting_payroll, 'pay period', 'pay periods'),
    some(counts.waiting_file_requests, 'requested file', 'requested files'),
    some(counts.pending_changes, 'employee change', 'employee changes'),
    countsEveryKind ? some(counts.w4_forms_waiting, 'W-4 to review', 'W-4s to review') : '',
    some(counts.pending_verifications, 'employee update to check', 'employee updates to check'),
    some(counts.hr_tasks_overdue, 'HR task overdue', 'HR tasks overdue'),
    some(counts.hr_tasks_due_this_week, `HR task ${HR_DUE_WINDOW_LABEL.toLowerCase()}`, `HR tasks ${HR_DUE_WINDOW_LABEL.toLowerCase()}`),
    some(counts.hr_tasks_waiting_on_client, 'HR task waiting on a client', 'HR tasks waiting on a client'),
  ].filter(Boolean).join(' · ');
}

export function ClientInbox(): ReactElement {
  const [params, setParams] = useSearchParams();
  const location = useLocation();
  const navigate = useNavigate();
  const { user } = useAuth();
  const { companies, switchCompany, activeOrganizationId, loading: companiesLoading } = useCompany();
  const [rows, setRows] = useState<InboxRow[]>([]);
  const [cursor, setCursor] = useState<string | null>(null);
  const [counts, setCounts] = useState<InboxCounts | null>(null);
  // The filters the counts were loaded for: a new filter never shows the last one's counts.
  const [countsFor, setCountsFor] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [restoring, setRestoring] = useState(true);
  const [refreshToken, setRefreshToken] = useState(0);
  // Phones only: the filters stay folded until asked for, so the list is near the top.
  const [filtersOpen, setFiltersOpen] = useState(() => ['client', 'kind', 'status'].some(key => params.has(key)));
  const version = useRef(0);
  const loadedPages = useRef(1);
  const invalidateRequests = useCallback(() => { ++version.current; }, []);
  const container = useRef<HTMLDivElement>(null);
  const scrollKey = `${user?.id}:${activeOrganizationId}:${location.pathname}${location.search}`;
  const filterKey = params.toString();
  const shownCounts = countsFor === filterKey ? counts : null;
  const activeClients = companies.filter(company => company.organization_id === user?.organization_id && company.active);
  const hrEnabledClients = activeClients.filter(company =>
    company.hr_checklists_enabled === true && company.payroll_environment === 'live' && !company.demo);
  const hrTasksAvailable = counts?.hr_tasks_overdue !== undefined || hrEnabledClients.length > 0;
  // C-03: shown only while an accessible client has payroll.firm_ops on.
  const firmOpsEnabledClients = activeClients.filter(company => company.firm_ops_enabled === true);
  const runBoardAvailable = firmOpsEnabledClients.length > 0;
  const lifecycleAvailable = counts?.pending_verifications !== undefined || activeClients.some(company =>
    company.client_managed_employee_lifecycle || company.staff_employee_lifecycle_available || company.has_open_employee_verifications);
  const blockedActivationVisible = lifecycleAvailable || activeClients.some(company => company.has_blocked_lifecycle_activation)
    || rows.some(row => row.kind === 'lifecycle_activation_blocked');
  const rawKind = params.get('kind') || '';
  const gatedKind = rawKind === 'employee_verification' || rawKind === 'lifecycle_activation_blocked' || rawKind === 'hr_task';
  const unavailableKind = !companiesLoading && (
    (rawKind === 'employee_verification' && !lifecycleAvailable)
    || (rawKind === 'lifecycle_activation_blocked' && !blockedActivationVisible)
    || (rawKind === 'hr_task' && !hrTasksAvailable)
  );
  const requestedClientId = params.get('client') || '';
  const hrClientId = hrEnabledClients.some(company => String(company.id) === requestedClientId) ? requestedClientId : '';
  const runClientId = firmOpsEnabledClients.some(company => String(company.id) === requestedClientId) ? requestedClientId : '';
  const rawView = params.get('view') || '';
  const unavailableView = !companiesLoading && rawView === 'runs' && !runBoardAvailable;
  const showRunBoard = rawView === 'runs' && runBoardAvailable && !companiesLoading;
  const showHrQueue = !showRunBoard && rawKind === 'hr_task' && hrTasksAvailable && !companiesLoading;
  const deferLoad = showRunBoard || showHrQueue || unavailableKind || (companiesLoading && (gatedKind || rawView === 'runs'));
  const getScroll = () => appScroller(container.current);

  const load = useCallback(async (next?: string, preserveWindow = false): Promise<void> => {
    const request = ++version.current;
    const filters = {
      company_id: Number(new URLSearchParams(filterKey).get('client')) || undefined,
      kind: new URLSearchParams(filterKey).get('kind') || undefined,
      status: new URLSearchParams(filterKey).get('status') || 'waiting',
    };
    const pageLimit = preserveWindow ? loadedPages.current : 1;
    setBusy(true);
    setError(null);
    try {
      let response = await clientInboxApi.list({ ...filters, cursor: next });
      let incoming = response.data;
      let pages = 1;
      while (!next && pages < pageLimit && response.meta.next_cursor) {
        if (version.current !== request) return;
        response = await clientInboxApi.list({ ...filters, cursor: response.meta.next_cursor });
        incoming = mergeInboxRows(incoming, response.data);
        pages += 1;
      }
      const summary = await clientInboxApi.counts({
        ...filters,
        status: 'all',
        include_waiting_on_client: !filters.kind && filters.status === 'waiting' && !incoming.length ? true : undefined,
      });
      if (version.current !== request) return;
      if (preserveWindow) {
        scrollPositions.set(scrollKey, getScroll().scrollTop);
        setRestoring(true);
      }
      setRows(current => mergeInboxRows(next ? current : [], incoming));
      loadedPages.current = next ? loadedPages.current + 1 : pages;
      setCursor(response.meta.next_cursor);
      setCounts({ ...summary.data, w4_forms_waiting_by_company: summary.w4_forms_waiting_by_company, waiting_on_client: summary.waiting_on_client });
      setCountsFor(filterKey);
    } catch (err) {
      if (version.current === request) {
        setError(err instanceof Error ? err.message : 'Could not load inbox');
        setRestoring(false);
        if (!next) { setRows([]); setCounts(null); setCursor(null); loadedPages.current = 1; }
      }
    } finally { if (version.current === request) setBusy(false); }
  }, [filterKey, scrollKey]);

  useEffect(() => {
    if (!unavailableView && !(showRunBoard && requestedClientId && !runClientId)) return;
    const next = new URLSearchParams(params);
    if (unavailableView) {
      ['view', 'stage', 'owner', 'blocker'].forEach(key => next.delete(key));
    } else {
      // A client without payroll.firm_ops (or no longer accessible) never traps the filter.
      next.delete('client');
    }
    setParams(next, { replace: true });
  }, [unavailableView, showRunBoard, requestedClientId, runClientId, params, setParams]);

  useEffect(() => {
    if (!unavailableKind && !(showHrQueue && requestedClientId && !hrClientId)) return;
    const next = new URLSearchParams(params);
    if (unavailableKind) {
      next.delete('kind');
      next.delete('owner');
      next.delete('due');
    } else {
      next.delete('client');
    }
    setParams(next, { replace: true });
  }, [unavailableKind, showHrQueue, requestedClientId, hrClientId, params, setParams]);

  useEffect(() => {
    if (deferLoad) return;
    setRows([]); setCursor(null); setRestoring(true); loadedPages.current = 1;
    void load();
    return invalidateRequests;
  }, [load, invalidateRequests, deferLoad]);

  useLayoutEffect(() => {
    if (showRunBoard || showHrQueue || busy || !restoring || !rows.length) return;
    const top = scrollPositions.get(scrollKey) || 0;
    const main = getScroll();
    if (main.scrollHeight - main.clientHeight < top && cursor) { void load(cursor); return; }
    main.scrollTo({ top, behavior: 'instant' });
    setRestoring(false);
  }, [showRunBoard, showHrQueue, rows, busy, cursor, load, restoring, scrollKey]);

  useEffect(() => {
    const save = () => { if (!restoring) scrollPositions.set(scrollKey, getScroll().scrollTop); };
    return onAppScroll(container.current, save);
  }, [scrollKey, restoring]);

  useEffect(() => {
    if (deferLoad) return;
    let pending: ReturnType<typeof setTimeout> | undefined;
    const refresh = () => {
      if (document.visibilityState === 'hidden') return;
      clearTimeout(pending);
      pending = setTimeout(() => void load(undefined, true), 100);
    };
    const timer = setInterval(refresh, 60_000);
    window.addEventListener('focus', refresh);
    window.addEventListener('portal-work-changed', refresh);
    document.addEventListener('visibilitychange', refresh);
    return () => {
      clearInterval(timer);
      clearTimeout(pending);
      window.removeEventListener('focus', refresh);
      window.removeEventListener('portal-work-changed', refresh);
      document.removeEventListener('visibilitychange', refresh);
    };
  }, [load, deferLoad]);

  const filter = (changes: Record<string, string>): void => {
    const next = new URLSearchParams(params);
    for (const [key, value] of Object.entries(changes)) {
      if (value) next.set(key, value); else next.delete(key);
    }
    if ('kind' in changes && changes.kind !== 'hr_task') {
      next.delete('owner');
      next.delete('due');
    }
    setParams(next);
  };

  const selectView = (view: 'inbox' | 'hr_task' | 'runs'): void => {
    const next = new URLSearchParams(params);
    const leavingRuns = next.get('view') === 'runs';
    ['stage', 'blocker'].forEach(key => next.delete(key));
    if (view === 'runs') {
      next.set('view', 'runs');
      next.delete('kind');
      next.delete('status');
      next.delete('owner');
      next.delete('due');
      if (!runClientId && !companiesLoading) next.delete('client');
      setParams(next);
      return;
    }
    next.delete('view');
    // The run board's owner filter means something else on HR tasks.
    if (leavingRuns) next.delete('owner');
    if (view === 'hr_task') {
      next.set('kind', 'hr_task');
      next.delete('status');
      if (!hrClientId && !companiesLoading) next.delete('client');
    } else {
      if (next.get('kind') === 'hr_task') next.delete('kind');
      next.delete('owner');
      next.delete('due');
    }
    setParams(next);
  };

  const openHrTask = (companyId: number, employeeId: number): void => {
    if (!switchCompany(companyId)) return;
    scrollPositions.set(scrollKey, getScroll().scrollTop);
    const returnTarget = new URLSearchParams({ return_to: location.pathname + location.search });
    navigate(`/companies/${companyId}/employees/${employeeId}/pay-setup?${returnTarget}`);
  };

  const openQueueTask = (task: HrTaskQueueItem): void => {
    openHrTask(task.company_id, task.employee_id);
  };

  const openRunLink = (row: RunBoardRow, path: string): void => {
    if (!switchCompany(row.company_id)) return;
    scrollPositions.set(scrollKey, getScroll().scrollTop);
    const back = location.pathname + location.search;
    const [pathname, existingQuery] = path.split('?', 2);
    const target = new URLSearchParams(existingQuery);
    target.set(pathname.includes('/pay-runs/') ? 'return_to' : 'inbox', back);
    navigate(`${pathname}?${target}`);
  };

  const openRunsWith = (filters: Record<string, string>): void => {
    const next = new URLSearchParams(params);
    ['kind', 'status', 'owner', 'due', 'stage', 'blocker'].forEach(key => next.delete(key));
    if (!runClientId) next.delete('client');
    next.set('view', 'runs');
    Object.entries(filters).forEach(([key, value]) => { if (value) next.set(key, value); });
    setParams(next);
  };

  const openW4Reviews = (companyId: number): void => {
    if (!switchCompany(companyId)) return;
    scrollPositions.set(scrollKey, getScroll().scrollTop);
    navigate(`/companies/${companyId}/employees/w4-reviews`);
  };

  const openReadiness = (alert: PayPeriodReadinessAlert, path: string): void => {
    if (!switchCompany(alert.company_id)) return;
    scrollPositions.set(scrollKey, getScroll().scrollTop);
    navigate(path);
  };

  const open = (row: InboxRow): void => {
    if (row.kind === 'hr_task' && row.employee_id) {
      openHrTask(row.company_id, row.employee_id);
      return;
    }
    if (!switchCompany(row.company_id)) return;
    scrollPositions.set(scrollKey, getScroll().scrollTop);
    const target = new URLSearchParams({ inbox: location.pathname + location.search });
    if (row.kind === 'employee_verification') {
      target.set('item_id', String(row.id));
      navigate(`/companies/${row.company_id}/verifications?${target}`);
      return;
    }
    if (row.kind === 'lifecycle_activation_blocked') {
      navigate(`/companies/${row.company_id}/operating-profile?${target}`);
      return;
    }
    if (row.kind === 'payroll_submission') {
      navigate(`/companies/${row.company_id}/payroll-submissions/${row.id}?${target}`);
      return;
    }
    if (row.kind === 'payroll_review') {
      const returnTarget = new URLSearchParams({ return_to: location.pathname + location.search });
      navigate(`/companies/${row.company_id}/pay-runs/${row.pay_period_id}/work?${returnTarget}`);
      return;
    }
    if (row.kind === 'message' || row.kind === 'file_request') {
      target.set('thread_id', String(row.kind === 'message' ? row.id : row.thread_id ?? ''));
      navigate(`/companies/${row.company_id}/client-messages?${target}`);
      return;
    }
    target.set(row.kind === 'document' ? 'document_id' : 'request_id', String(row.id));
    navigate(`/companies/${row.company_id}/${row.kind === 'employee_change' ? 'client-change-requests' : 'client-documents'}?${target}`);
  };

  const openWaitingOnClient = (item: WaitingOnClientItem): void => {
    if (!switchCompany(item.company_id)) return;
    scrollPositions.set(scrollKey, getScroll().scrollTop);
    if (item.kind === 'payroll_review') {
      const returnTarget = new URLSearchParams({ return_to: location.pathname + location.search });
      navigate(`/companies/${item.company_id}/pay-runs/${item.pay_period_id}/work?${returnTarget}#payroll-client-review`);
      return;
    }
    const target = new URLSearchParams({ inbox: location.pathname + location.search, thread_id: String(item.thread_id ?? '') });
    navigate(`/companies/${item.company_id}/client-messages?${target}`);
  };
  // Unread items the chosen Status leaves out, so the page can say where they are.
  const statusView = params.get('status') || 'waiting';
  const unreadNotWaiting = shownCounts?.unread_not_waiting ?? 0;
  const hiddenUnread = !shownCounts ? 0 : statusView === 'waiting' ? unreadNotWaiting : statusView === 'handled' ? Math.max(0, shownCounts.unread_count - unreadNotWaiting) : 0;
  const defaultWaitingView = !params.get('kind') && statusView === 'waiting';
  const waitingOnClient = defaultWaitingView ? shownCounts?.waiting_on_client ?? [] : [];

  return <div ref={container}>
    <Header contextLabel="Showing" contextValue="All your clients" title="Inbox" description="What clients sent you, and what’s waiting for your answer. Choose an item to open it." actions={<RemittanceQueueLink />} />
    <div className="space-y-5 p-4 sm:p-6 lg:p-8">
      <NextPayPeriodReadiness showCompany onNavigate={openReadiness} />
      {(hrTasksAvailable || runBoardAvailable) && (
        <div role="tablist" aria-label="Inbox views" data-scroll-row className="flex w-fit max-w-full flex-nowrap overflow-x-auto rounded-xl border border-neutral-200 bg-neutral-100 p-1">
          <button
            type="button"
            role="tab"
            aria-selected={!showHrQueue && !showRunBoard}
            onClick={() => selectView('inbox')}
            className={`min-h-11 shrink-0 whitespace-nowrap rounded-lg px-4 text-sm font-medium transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 sm:min-h-10 ${!showHrQueue && !showRunBoard ? 'bg-white text-neutral-950 shadow-xs' : 'text-neutral-600 hover:text-neutral-900'}`}
          >
            All inbox
          </button>
          {runBoardAvailable && (
            <button
              type="button"
              role="tab"
              aria-selected={showRunBoard}
              onClick={() => selectView('runs')}
              className={`min-h-11 shrink-0 whitespace-nowrap rounded-lg px-4 text-sm font-medium transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 sm:min-h-10 ${showRunBoard ? 'bg-white text-neutral-950 shadow-xs' : 'text-neutral-600 hover:text-neutral-900'}`}
            >
              Payroll runs
            </button>
          )}
          {hrTasksAvailable && (
            <button
              type="button"
              role="tab"
              aria-selected={showHrQueue}
              onClick={() => selectView('hr_task')}
              className={`min-h-11 shrink-0 whitespace-nowrap rounded-lg px-4 text-sm font-medium transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 sm:min-h-10 ${showHrQueue ? 'bg-white text-neutral-950 shadow-xs' : 'text-neutral-600 hover:text-neutral-900'}`}
            >
              HR tasks
            </button>
          )}
        </div>
      )}

      {showRunBoard ? (
        <FirmPayrollRunBoardPanel
          clients={firmOpsEnabledClients.map(company => ({ id: company.id, name: company.name, demo: company.demo === true }))}
          selectedClientId={runClientId}
          selectedStage={params.get('stage') || ''}
          selectedOwner={params.get('owner') || ''}
          selectedBlocker={params.get('blocker') || ''}
          onFilterChange={filter}
          onOpenLink={openRunLink}
        />
      ) : showHrQueue ? (
        <FirmHrTaskQueuePanel
          clients={hrEnabledClients}
          selectedClientId={hrClientId}
          selectedOwner={params.get('owner') || ''}
          selectedDue={params.get('due') || ''}
          onFilterChange={filter}
          onOpenTask={openQueueTask}
        />
      ) : (
        <>
          <InboxPayrollWork
            firmOpsClients={firmOpsEnabledClients.map(company => ({ id: company.id, name: company.name, live: company.payroll_environment === 'live', demo: company.demo === true }))}
            otherClients={activeClients.filter(company => company.firm_ops_enabled !== true && company.payroll_environment === 'live' && !company.demo).map(company => ({ id: company.id, name: company.name }))}
            selectedClientId={params.get('client') || ''}
            counts={shownCounts}
            countsStatus={shownCounts ? 'ready' : error ? 'failed' : 'loading'}
            refreshToken={refreshToken}
            onOpenRuns={openRunsWith}
            onOpenW4Reviews={openW4Reviews}
          />
          <Card>
            <CardContent className="flex flex-wrap gap-x-8 gap-y-3 py-4">
              <p>
                <strong className="tabular-nums">{shownCounts?.unread_count ?? '—'}</strong> unread
                <span className="block text-xs text-neutral-600">
                  {shownCounts ? unreadParts(shownCounts) : error ? 'Counts didn’t load' : 'Loading counts'}
                </span>
              </p>
              <p>
                <strong className="tabular-nums">{shownCounts?.waiting_count ?? '—'}</strong> Inbox {shownCounts?.waiting_count === 1 ? 'item' : 'items'} waiting on staff
                <span className="block text-xs text-neutral-600">
                  {shownCounts ? waitingParts(shownCounts, !rawKind) : ''}
                </span>
              </p>
            </CardContent>
          </Card>
          <Button variant="outline" className="w-full sm:hidden" aria-expanded={filtersOpen} aria-controls="inbox-filters" onClick={() => setFiltersOpen(open => !open)}>
            {filtersOpen ? 'Hide filters' : 'Filter by client, kind or status'}
          </Button>
          <div id="inbox-filters" className={`gap-3 sm:grid sm:grid-cols-3 ${filtersOpen ? 'grid' : 'hidden'}`}>
            <label className="text-sm font-medium">Client<Select value={params.get('client') || ''} onChange={e => filter({ client: e.target.value })}><option value="">All clients</option>{companies.filter(c => c.organization_id === user?.organization_id && c.active && !c.test_workspace_archived_at && !c.test_workspace_sealed_at && !c.test_workspace_expired && (c.payroll_environment === 'live' || c.demo || (c.test_workspace_purpose === 'sandbox' && c.migration_rehearsal_status === 'ready'))).map(c => <option key={c.id} value={c.id}>{c.name}{c.demo ? ' · Demo' : c.test_workspace ? ' · Practice copy' : ''}</option>)}</Select></label>
            <label className="text-sm font-medium">Kind<Select value={unavailableKind ? '' : rawKind} onChange={e => filter({ kind: e.target.value })}><option value="">All kinds</option><option value="message">Messages</option><option value="document">Client uploads</option><option value="employee_change">Change requests</option>{lifecycleAvailable && <option value="employee_verification">Employee updates to verify</option>}{blockedActivationVisible && <option value="lifecycle_activation_blocked">Blocked mode switches</option>}<option value="payroll_submission">Pay period files</option><option value="payroll_review">Payroll reviews</option><option value="file_request">File requests</option>{hrTasksAvailable && <option value="hr_task">HR tasks</option>}</Select></label>
            <label className="text-sm font-medium">Status<Select value={params.get('status') || 'waiting'} onChange={e => filter({ status: e.target.value })}><option value="waiting">Waiting on staff</option><option value="unread">Unread</option><option value="all">All activity</option><option value="handled">Handled</option></Select></label>
          </div>
          <div className="flex items-center justify-between gap-3"><p className="text-sm text-neutral-600">Newest first</p><Button variant="outline" disabled={busy} onClick={() => { setRefreshToken(token => token + 1); void load(undefined, true); }}>Refresh</Button></div>
          {error && <div role="alert" className="rounded-lg border border-danger-200 p-4"><p>{error}</p><Button variant="outline" onClick={() => void load(cursor || undefined)}>Retry</Button></div>}
          {!busy && !error && hiddenUnread > 0 && <div role="status" className="flex flex-col gap-3 rounded-lg border border-primary-200 bg-primary-50 p-4 text-sm text-neutral-900 sm:flex-row sm:items-center sm:justify-between">
            <p>{hiddenUnread === 1 ? '1 unread item is' : `${hiddenUnread} unread items are`} {statusView === 'waiting' ? 'already handled, so “Waiting on staff” doesn’t list' : 'still waiting on staff, so “Handled” doesn’t list'} {hiddenUnread === 1 ? 'it' : 'them'}.</p>
            <Button variant="outline" className="shrink-0 bg-white" onClick={() => filter({ status: 'unread' })}>Show unread</Button>
          </div>}
          {!busy && !error && !rows.length && <div className="rounded-lg border border-neutral-200 bg-white p-6 text-neutral-600">
            <p>{!params.get('client') && !params.get('kind') && (!params.has('status') || params.get('status') === 'waiting') ? 'You’re caught up. No messages, files or requests are waiting on staff.' : defaultWaitingView ? 'No Inbox items for this client are waiting on staff.' : 'Nothing matches these filters. Choose All clients, All kinds or All activity to see more.'}</p>
            {waitingOnClient.length > 0 && <div className="mt-4">
              <h2 className="text-sm font-semibold text-neutral-950">Waiting on a client</h2>
              <ul className="mt-2 divide-y divide-neutral-200">{waitingOnClient.map(item => <li key={item.id}>
                <button type="button" onClick={() => openWaitingOnClient(item)} className="flex min-h-11 w-full flex-col gap-1 py-2 text-left hover:bg-primary-50 focus-visible:outline-2 focus-visible:outline-offset-2 sm:flex-row sm:items-center sm:justify-between">
                  <span className="min-w-0"><span className="flex flex-wrap items-center gap-1.5 break-words text-xs font-semibold text-primary-800">{item.demo ? <><span>{item.company_name}</span><DemoBadge /></> : `${item.company_name}${item.practice_copy ? ' · Practice copy' : ''}`}</span><span className="block break-words font-medium text-neutral-950">{item.title}</span><span className="block text-sm text-neutral-600">{item.detail}</span></span>
                  <time className="shrink-0 text-xs text-neutral-600" dateTime={item.since}>Since {formatGuamDateTimeShort(item.since)}</time>
                </button>
              </li>)}</ul>
            </div>}
          </div>}
          <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200 bg-white">{rows.map(row => <li key={row.key}><button type="button" onClick={() => open(row)} className="flex w-full flex-col gap-2 p-4 text-left hover:bg-primary-50 focus-visible:outline-2 focus-visible:outline-offset-2 sm:flex-row sm:items-center sm:justify-between"><span className="min-w-0"><span className="flex flex-wrap items-center gap-1.5 break-words text-xs font-semibold text-primary-800">{row.demo ? <><span>{row.company_name}</span><DemoBadge /><span>{' · '}{labels[row.kind]}</span></> : `${row.company_name}${row.practice_copy ? ' · Practice copy' : ''} · ${labels[row.kind]}`}</span><span className="mt-1 block break-words font-semibold text-neutral-950">{row.title}</span><span className="mt-1 block text-sm text-neutral-600">{row.sender_name ? `From ${row.sender_name} · ` : ''}{row.unread ? 'Unread · ' : ''}{row.state_label || (row.waiting ? 'Waiting on staff' : 'Handled')}{row.handled_at ? ` · ${formatGuamDateTimeShort(row.handled_at)}` : ''}{row.kind === 'hr_task' && row.due_on ? ` · ${formatHrTaskDueDate(row.due_on, row.due_date_label)}` : ''}{row.kind === 'hr_task' && row.due_basis && row.task_key !== 'i9_section_2' ? ` · ${row.due_basis}` : ''}</span></span><span className="flex shrink-0 items-center justify-between gap-4"><time className="text-xs text-neutral-600" dateTime={row.activity_at}>{formatGuamDateTimeShort(row.activity_at)}</time><span aria-hidden="true" className="text-sm font-semibold text-primary-800 underline underline-offset-4">Open</span></span></button></li>)}</ul>
          {busy && <p role="status">Loading your inbox…</p>}
          {cursor && <Button variant="outline" className="w-full sm:w-auto" disabled={busy} onClick={() => void load(cursor)}>Load more</Button>}
        </>
      )}
    </div>
  </div>;
}
