import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { Link } from 'react-router';
import {
  Activity as ActivityIcon,
  AlertTriangle,
  CalendarClock,
  Check,
  CheckCircle2,
  Clock,
  Copy,
  Cpu,
  FileWarning,
  Layers,
  Radio,
  RefreshCw,
  ShieldAlert,
  Terminal,
  Users,
  WifiOff,
} from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { UsageAnalyticsChart } from '@/components/activity/UsageAnalyticsChart';
import { formatRelativeAge } from '@/lib/activity-area';
import { roleLabel } from '@/lib/role-labels';
import { cn } from '@/lib/utils';
import {
  activityApi,
  type ActivityOverviewResponse,
  type DeployVerdictStatus,
  type OpenPayRunEntry,
} from '@/services/activity';

type PresenceWindow = 5 | 15 | 60;
type RoleFilter = 'all' | 'staff' | 'client';

const AUTO_REFRESH_MS = 30_000;

function formatCheckedClock(isoTimestamp: string): string {
  const date = new Date(isoTimestamp);
  if (Number.isNaN(date.getTime())) return '--:--';
  try {
    return new Intl.DateTimeFormat('en-GB', {
      hour: '2-digit',
      minute: '2-digit',
      hour12: false,
      timeZone: 'Pacific/Guam',
    }).format(date);
  } catch {
    const hours = String(date.getHours()).padStart(2, '0');
    const minutes = String(date.getMinutes()).padStart(2, '0');
    return `${hours}:${minutes}`;
  }
}

function verdictTone(status: DeployVerdictStatus) {
  switch (status) {
    case 'safe':
      return {
        container: 'border-success-200 bg-success-50/75 dark:border-success-800 dark:bg-success-900/25',
        badge: 'bg-success-100 text-success-900 ring-1 ring-success-200 dark:bg-success-900/60 dark:text-success-100',
        icon: <CheckCircle2 className="h-5 w-5 shrink-0 text-success-700 dark:text-success-400" aria-hidden="true" />,
        titleText: 'text-success-950 dark:text-success-100',
      };
    case 'caution':
      return {
        container: 'border-warning-200 bg-warning-50/80 dark:border-warning-800 dark:bg-warning-900/25',
        badge: 'bg-warning-100 text-warning-900 ring-1 ring-warning-200 dark:bg-warning-900/60 dark:text-warning-100',
        icon: <AlertTriangle className="h-5 w-5 shrink-0 text-warning-700 dark:text-warning-400" aria-hidden="true" />,
        titleText: 'text-warning-950 dark:text-warning-100',
      };
    case 'not_safe':
      return {
        container: 'border-danger-200 bg-danger-50/80 dark:border-danger-800 dark:bg-danger-900/25',
        badge: 'bg-danger-100 text-danger-900 ring-1 ring-danger-200 dark:bg-danger-900/60 dark:text-danger-100',
        icon: <ShieldAlert className="h-5 w-5 shrink-0 text-danger-700 dark:text-danger-400" aria-hidden="true" />,
        titleText: 'text-danger-950 dark:text-danger-100',
      };
  }
}

function payRunStatusBadge(status: OpenPayRunEntry['status']) {
  switch (status) {
    case 'calculated':
      return 'bg-warning-100 text-warning-900 ring-1 ring-warning-200';
    case 'approved':
      return 'bg-primary-100 text-primary-900 ring-1 ring-primary-200';
    case 'draft':
      return 'bg-neutral-100 text-neutral-700 ring-1 ring-neutral-200';
  }
}

export function Activity() {
  const [data, setData] = useState<ActivityOverviewResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [refreshFailed, setRefreshFailed] = useState(false);
  const [verdictDeadline, setVerdictDeadline] = useState<number | null>(null);
  const [windowMinutes, setWindowMinutes] = useState<PresenceWindow>(15);
  const [roleFilter, setRoleFilter] = useState<RoleFilter>('all');
  const [autoRefresh, setAutoRefresh] = useState(true);
  const [copiedEndpoint, setCopiedEndpoint] = useState(false);

  const requestSeqRef = useRef(0);
  const inFlightRef = useRef<{ seq: number; source: 'initial' | 'auto' | 'manual'; controller: AbortController } | null>(null);
  const mountedRef = useRef(true);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      inFlightRef.current?.controller.abort();
      inFlightRef.current = null;
    };
  }, []);

  const load = useCallback(async (source: 'initial' | 'auto' | 'manual' = 'manual') => {
    // Coalesce overlapping background refreshes (timer / visibilitychange) and duplicate manual clicks.
    if (source === 'auto' && inFlightRef.current !== null) {
      return;
    }
    if (source === 'manual' && inFlightRef.current?.source === 'manual') {
      return;
    }

    // A manual refresh (or initial load) supersedes any hanging background request.
    if (inFlightRef.current !== null) {
      inFlightRef.current.controller.abort();
    }

    const seq = ++requestSeqRef.current;
    const controller = new AbortController();
    inFlightRef.current = { seq, source, controller };

    const isRefresh = source !== 'initial';
    if (source === 'manual') {
      setRefreshing(true);
    } else if (source === 'initial') {
      setLoading(true);
    }

    try {
      const response = await activityApi.overview({ signal: controller.signal });
      if (!mountedRef.current || seq !== requestSeqRef.current || controller.signal.aborted) {
        return;
      }
      setData(response);
      const checkedAt = response.deploy_readiness?.checked_at;
      // A verdict lasts at most one refresh interval, even with client clock skew.
      setVerdictDeadline(checkedAt ? Math.min(Date.parse(checkedAt), Date.now()) + AUTO_REFRESH_MS : null);
      setError(null);
      setRefreshFailed(false);
    } catch (loadError: unknown) {
      if (!mountedRef.current || seq !== requestSeqRef.current || controller.signal.aborted) {
        return;
      }
      setError(loadError instanceof Error ? loadError.message : 'Could not load activity right now.');
      if (isRefresh) {
        setRefreshFailed(true);
      }
    } finally {
      if (inFlightRef.current?.seq === seq) {
        inFlightRef.current = null;
      }
      if (mountedRef.current && seq === requestSeqRef.current) {
        setLoading(false);
        setRefreshing(false);
      }
    }
  }, []);

  useEffect(() => {
    void load('initial');
  }, [load]);

  // Visibility-aware 30s auto-refresh so the tab stays live when open and quiet when hidden.
  useEffect(() => {
    if (!autoRefresh) return;

    const tick = () => {
      if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
      void load('auto');
    };

    const intervalId = window.setInterval(tick, AUTO_REFRESH_MS);
    const onVisible = () => {
      if (document.visibilityState === 'visible') {
        void load('auto');
      }
    };
    document.addEventListener('visibilitychange', onVisible);

    return () => {
      window.clearInterval(intervalId);
      document.removeEventListener('visibilitychange', onVisible);
    };
  }, [autoRefresh, load]);

  const subscribeToVerdictExpiry = useCallback((notify: () => void) => {
    if (verdictDeadline === null || !Number.isFinite(verdictDeadline)) return () => {};

    let timeoutId: number;
    const checkDeadline = () => {
      window.clearTimeout(timeoutId);
      notify();
      scheduleExpiry();
    };
    const scheduleExpiry = () => {
      const remaining = verdictDeadline - Date.now();
      if (remaining > 0) timeoutId = window.setTimeout(checkDeadline, remaining);
    };

    scheduleExpiry();
    document.addEventListener('visibilitychange', checkDeadline);
    return () => {
      window.clearTimeout(timeoutId);
      document.removeEventListener('visibilitychange', checkDeadline);
    };
  }, [verdictDeadline]);
  const verdictExpired = useSyncExternalStore(
    subscribeToVerdictExpiry,
    () => verdictDeadline === null || !Number.isFinite(verdictDeadline) || Date.now() >= verdictDeadline,
    () => true,
  );

  const filteredOnlineUsers = useMemo(() => {
    if (!data) return [];
    const maxSeconds = windowMinutes * 60;
    return data.online_now.users.filter((user) => {
      if (user.seconds_ago > maxSeconds) return false;
      if (roleFilter !== 'all' && user.role_group !== roleFilter) return false;
      return true;
    });
  }, [data, windowMinutes, roleFilter]);

  const deployEndpointUrl = activityApi.deployReadinessEndpointUrl();

  const handleCopyEndpoint = async () => {
    try {
      await navigator.clipboard.writeText(deployEndpointUrl);
      setCopiedEndpoint(true);
      window.setTimeout(() => setCopiedEndpoint(false), 2000);
    } catch {
      // Clipboard API may be unavailable in insecure contexts.
    }
  };

  const readiness = data?.deploy_readiness ?? null;
  const tone = readiness ? verdictTone(readiness.status) : null;
  const jobs = data?.work_in_progress.background_jobs ?? null;
  const wipCounts = data?.work_in_progress.counts;
  const payRunActivity = readiness?.pay_run_activity ?? null;
  const extraDormantPayRuns = useMemo(() => {
    const dormant = data?.work_in_progress.dormant_pay_runs ?? [];
    if (dormant.length === 0) return [];
    const shownIds = new Set((data?.work_in_progress.pay_runs ?? []).map((run) => run.id));
    return dormant.filter((run) => !shownIds.has(run.id));
  }, [data]);
  const totalJobsInFlight = jobs?.available ? jobs.running_count + jobs.queued_count + jobs.blocked_count : 0;
  const isPlatformScope = data?.meta.scope === 'platform' && readiness !== null;
  const lastCheckedClock = data ? formatCheckedClock(readiness?.checked_at ?? data.meta.generated_at) : null;
  const staleVerdict = Boolean(readiness && (refreshFailed || verdictExpired));

  return (
    <div className="min-h-screen bg-neutral-50 dark:bg-neutral-950">
      <Header
        title="Live activity"
        description={
          data && !isPlatformScope
            ? "Who's online right now, work in progress across clients, and 30-day usage."
            : "Who's online right now, work in progress across clients, and whether it's quiet enough to deploy."
        }
        organizationWide
        contextLabel="Scope"
        contextValue={data?.meta.organization_name || 'Organization'}
        actions={
          <div className="flex w-full flex-wrap items-center gap-2 sm:w-auto">
            <button
              type="button"
              onClick={() => setAutoRefresh((prev) => !prev)}
              aria-pressed={autoRefresh}
              className={cn(
                'inline-flex min-h-10 items-center gap-2 rounded-xl border px-3.5 text-sm font-semibold transition-colors',
                autoRefresh
                  ? 'border-primary-200 bg-primary-50 text-primary-800 hover:bg-primary-100'
                  : 'border-neutral-200 bg-white text-neutral-700 hover:bg-neutral-100'
              )}
            >
              <Radio className={cn('h-4 w-4', autoRefresh && 'text-primary-600')} aria-hidden="true" />
              {autoRefresh ? 'Auto-refresh on' : 'Auto-refresh off'}
            </button>
            <button
              type="button"
              onClick={() => void load('manual')}
              disabled={refreshing}
              className="inline-flex min-h-10 items-center justify-center gap-2 rounded-xl bg-primary-700 px-4 text-sm font-semibold text-white shadow-xs transition-colors hover:bg-primary-800 disabled:opacity-60"
            >
              <RefreshCw className={cn('h-4 w-4', refreshing && 'animate-spin')} aria-hidden="true" />
              {refreshing ? 'Refreshing…' : 'Refresh'}
            </button>
          </div>
        }
      />

      <div className="mx-auto max-w-[1400px] space-y-6 px-4 py-6 sm:px-6 lg:px-8">
        {error && !staleVerdict && (
          <div role="alert" className="rounded-2xl border border-danger-200 bg-danger-50 p-4 text-sm text-danger-900 dark:border-danger-800 dark:bg-danger-900/25 dark:text-danger-100">
            <p className="font-semibold">
              {refreshFailed && lastCheckedClock
                ? `Couldn't refresh, last checked ${lastCheckedClock}`
                : 'Could not load live activity'}
            </p>
            <p className="mt-1">{error}</p>
          </div>
        )}

        {loading && !data && (
          <div role="status" className="space-y-4">
            <div className="h-32 animate-pulse rounded-2xl border border-neutral-200 bg-white" />
            <div className="grid grid-cols-2 gap-4 lg:grid-cols-4">
              {[0, 1, 2, 3].map((i) => (
                <div key={i} className="h-24 animate-pulse rounded-2xl border border-neutral-200 bg-white" />
              ))}
            </div>
          </div>
        )}

        {data && (
          <>
            {/* 1. Safe to deploy? Hero Panel (super_admin only) */}
            {readiness && tone && (
              staleVerdict ? (
                <section
                  aria-labelledby="deploy-verdict-heading"
                  aria-live="assertive"
                  role="status"
                  className="rounded-2xl border border-neutral-300 bg-neutral-100/90 p-5 shadow-xs dark:border-neutral-700 dark:bg-neutral-800/80"
                >
                  <div className="flex flex-col gap-4 sm:flex-row sm:items-center sm:justify-between">
                    <div className="min-w-0 flex-1">
                      <div className="flex flex-wrap items-center gap-2.5">
                        <WifiOff className="h-5 w-5 shrink-0 text-neutral-600 dark:text-neutral-300" aria-hidden="true" />
                        <h2 id="deploy-verdict-heading" className="font-display text-lg font-extrabold tracking-tight text-neutral-900 dark:text-neutral-100">
                          Safe to deploy? — Unavailable
                        </h2>
                        <span className="inline-flex items-center rounded-full bg-neutral-200 px-2.5 py-0.5 text-xs font-bold text-neutral-800 ring-1 ring-neutral-300 dark:bg-neutral-700 dark:text-neutral-100 dark:ring-neutral-600">
                          Stale
                        </span>
                      </div>
                      <p className="mt-2 text-sm font-medium leading-6 text-neutral-800 dark:text-neutral-200">
                        {refreshFailed ? "Couldn't refresh" : 'Verdict expired'}, last checked {lastCheckedClock}. Do not rely on the previous verdict until a live check succeeds.
                      </p>
                      {error && (
                        <p className="mt-1 text-xs text-neutral-600 dark:text-neutral-400">{error}</p>
                      )}
                    </div>
                    <button
                      type="button"
                      onClick={() => void load('manual')}
                      disabled={refreshing}
                      className="inline-flex min-h-10 shrink-0 items-center justify-center gap-2 rounded-xl border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 shadow-xs transition-colors hover:bg-neutral-50 disabled:opacity-60 dark:border-neutral-600 dark:bg-neutral-900 dark:text-neutral-100"
                    >
                      <RefreshCw className={cn('h-4 w-4', refreshing && 'animate-spin')} aria-hidden="true" />
                      {refreshing ? 'Retrying…' : 'Retry check'}
                    </button>
                  </div>
                </section>
              ) : (
                <section
                  aria-labelledby="deploy-verdict-heading"
                  aria-live="polite"
                  className={cn('rounded-2xl border p-5 shadow-xs', tone.container)}
                >
                  <div className="flex flex-col gap-4 lg:flex-row lg:items-start lg:justify-between">
                    <div className="min-w-0 flex-1">
                      <div className="flex flex-wrap items-center gap-2.5">
                        {tone.icon}
                        <h2 id="deploy-verdict-heading" className={cn('font-display text-lg font-extrabold tracking-tight', tone.titleText)}>
                          Safe to deploy? — {readiness.headline}
                        </h2>
                        <span className={cn('inline-flex items-center rounded-full px-2.5 py-0.5 text-xs font-bold', tone.badge)}>
                          {readiness.safe_to_deploy ? 'Safe window' : readiness.status === 'caution' ? 'Advisory' : 'Hold deploy'}
                        </span>
                      </div>

                      <p className="mt-2 text-sm font-medium leading-6 text-neutral-900 dark:text-neutral-100">
                        {readiness.summary}
                      </p>

                      {/* Structured reason lists */}
                      {readiness.blocking_reasons.length > 0 && (
                        <ul className="mt-3 space-y-1 text-sm text-danger-900 dark:text-danger-200">
                          {readiness.blocking_reasons.map((reason) => (
                            <li key={reason} className="flex items-start gap-2">
                              <span className="mt-2 h-1.5 w-1.5 shrink-0 rounded-full bg-danger-600" aria-hidden="true" />
                              <span>{reason}</span>
                            </li>
                          ))}
                        </ul>
                      )}

                      {readiness.advisory_reasons.length > 0 && (
                        <ul className="mt-2.5 space-y-1 text-sm text-warning-900 dark:text-warning-200">
                          {readiness.advisory_reasons.map((reason) => (
                            <li key={reason} className="flex items-start gap-2">
                              <span className="mt-2 h-1.5 w-1.5 shrink-0 rounded-full bg-warning-600" aria-hidden="true" />
                              <span>{reason}</span>
                            </li>
                          ))}
                        </ul>
                      )}

                      {readiness.blocking_reasons.length === 0 && readiness.advisory_reasons.length === 0 && readiness.quiet_signals.length > 0 && (
                        <div className="mt-3 flex flex-wrap gap-2">
                          {readiness.quiet_signals.map((signal) => (
                            <span
                              key={signal}
                              className="inline-flex items-center gap-1.5 rounded-full bg-white/80 px-2.5 py-1 text-xs font-medium text-success-900 ring-1 ring-success-200 dark:bg-neutral-900/70 dark:text-success-200"
                            >
                              <Check className="h-3.5 w-3.5 text-success-600" aria-hidden="true" />
                              {signal}
                            </span>
                          ))}
                        </div>
                      )}

                      {payRunActivity && payRunActivity.dormant_count > 0 && (readiness.blocking_reasons.length > 0 || readiness.advisory_reasons.length > 0) && (
                        <p className="mt-2.5 text-xs text-neutral-700 dark:text-neutral-300">
                          Ignored as dormant: {payRunActivity.dormant_count} open{' '}
                          {payRunActivity.dormant_count === 1 ? 'run' : 'runs'}
                          {payRunActivity.dormant_company_count > 0
                            ? ` across ${payRunActivity.dormant_company_count} ${payRunActivity.dormant_company_count === 1 ? 'company' : 'companies'}`
                            : ''}
                          {payRunActivity.newest_dormant_activity_at
                            ? ` (newest touched ${formatRelativeAge(payRunActivity.newest_dormant_activity_at)})`
                            : ''}.
                        </p>
                      )}
                    </div>

                    {/* Right rail: Guam clock + AIRE quiet-hours awareness */}
                    <div className="flex shrink-0 flex-col gap-2.5 lg:w-[23rem]">
                      <div className="rounded-xl border border-neutral-200/80 bg-white/85 p-3 text-xs text-neutral-700 dark:border-neutral-700 dark:bg-neutral-900/80 dark:text-neutral-200">
                        <div className="flex items-center justify-between gap-2">
                          <span className="inline-flex items-center gap-1.5 font-semibold text-neutral-900 dark:text-white">
                            <Clock className="h-3.5 w-3.5 text-primary-600" aria-hidden="true" />
                            Guam time
                          </span>
                          <span className="font-bold tabular-nums text-neutral-950 dark:text-white">{readiness.guam_time}</span>
                        </div>
                        <p className="mt-1.5 leading-5 text-neutral-600 dark:text-neutral-300">{readiness.aire.note}</p>
                        {readiness.aire.connected && (
                          <p className="mt-1 text-[11px] text-neutral-500 dark:text-neutral-400">
                            {readiness.aire.active_source_count} active AIRE {readiness.aire.active_source_count === 1 ? 'connection' : 'connections'}
                            {readiness.aire.last_synced_at ? ` · last synced ${formatRelativeAge(readiness.aire.last_synced_at)}` : ''}
                          </p>
                        )}
                      </div>

                      {/* Script polling endpoint */}
                      <div className="flex items-center justify-between gap-2 rounded-xl border border-neutral-200/80 bg-white/85 px-3 py-2 text-xs dark:border-neutral-700 dark:bg-neutral-900/80">
                        <div className="min-w-0 flex items-center gap-1.5">
                          <Terminal className="h-3.5 w-3.5 shrink-0 text-neutral-500" aria-hidden="true" />
                          <span className="truncate font-mono text-[11px] text-neutral-700 dark:text-neutral-300" title={deployEndpointUrl}>
                            GET /admin/activity/deploy_readiness
                          </span>
                        </div>
                        <button
                          type="button"
                          onClick={() => void handleCopyEndpoint()}
                          className="inline-flex min-h-8 shrink-0 items-center gap-1 rounded-lg border border-neutral-200 bg-neutral-50 px-2 py-1 text-[11px] font-semibold text-neutral-700 hover:bg-neutral-100 dark:border-neutral-700 dark:bg-neutral-800 dark:text-neutral-200"
                        >
                          {copiedEndpoint ? <Check className="h-3 w-3 text-success-600" aria-hidden="true" /> : <Copy className="h-3 w-3" aria-hidden="true" />}
                          {copiedEndpoint ? 'Copied' : 'Copy URL'}
                        </button>
                      </div>
                    </div>
                  </div>
                </section>
              )
            )}

            {/* Quick KPI strip */}
            <div className="grid grid-cols-2 gap-3 sm:gap-4 lg:grid-cols-4">
              <div className="rounded-2xl border border-neutral-200 bg-white p-4 shadow-xs dark:border-neutral-800 dark:bg-neutral-900">
                <div className="flex items-center gap-2 text-xs font-semibold text-neutral-600 dark:text-neutral-400">
                  <Users className="h-4 w-4 text-primary-600" aria-hidden="true" />
                  Active now (15m)
                </div>
                <p className="mt-2 font-display text-2xl font-extrabold tabular-nums text-neutral-950 dark:text-white">
                  {data.online_now.counts.last_15m}
                </p>
                <p className="mt-1 text-xs text-neutral-600 dark:text-neutral-400">
                  {data.online_now.counts.staff_15m} staff · {data.online_now.counts.client_15m} {data.online_now.counts.client_15m === 1 ? 'client' : 'clients'}
                </p>
              </div>

              <div className="rounded-2xl border border-neutral-200 bg-white p-4 shadow-xs dark:border-neutral-800 dark:bg-neutral-900">
                <div className="flex items-center gap-2 text-xs font-semibold text-neutral-600 dark:text-neutral-400">
                  <CalendarClock className="h-4 w-4 text-warning-600" aria-hidden="true" />
                  Open pay runs
                </div>
                <p className="mt-2 font-display text-2xl font-extrabold tabular-nums text-neutral-950 dark:text-white">
                  {wipCounts?.open_pay_runs ?? data.work_in_progress.pay_runs.length}
                </p>
                <p className="mt-1 text-xs text-neutral-600 dark:text-neutral-400">
                  {wipCounts?.in_flight_pay_runs ?? 0} mid-flight (not committed)
                </p>
              </div>

              {jobs !== null ? (
                <div className="rounded-2xl border border-neutral-200 bg-white p-4 shadow-xs dark:border-neutral-800 dark:bg-neutral-900">
                  <div className="flex items-center gap-2 text-xs font-semibold text-neutral-600 dark:text-neutral-400">
                    <Cpu className="h-4 w-4 text-primary-600" aria-hidden="true" />
                    Background jobs
                  </div>
                  <p className="mt-2 font-display text-2xl font-extrabold tabular-nums text-neutral-950 dark:text-white">
                    {jobs.available ? totalJobsInFlight : 'Unavailable'}
                  </p>
                  <p className="mt-1 text-xs text-neutral-600 dark:text-neutral-400">
                    {jobs.available ? (
                      <>
                        {jobs.running_count} running · {jobs.queued_count} queued
                        {jobs.blocked_count > 0 ? ` · ${jobs.blocked_count} waiting on lock` : ''}
                        {jobs.worker_online === false ? ' · worker offline' : ''}
                      </>
                    ) : (
                      'Queue could not be checked'
                    )}
                  </p>
                </div>
              ) : (
                <div className="rounded-2xl border border-neutral-200 bg-white p-4 shadow-xs dark:border-neutral-800 dark:bg-neutral-900">
                  <div className="flex items-center gap-2 text-xs font-semibold text-neutral-600 dark:text-neutral-400">
                    <Layers className="h-4 w-4 text-primary-600" aria-hidden="true" />
                    Mid-flight tasks
                  </div>
                  <p className="mt-2 font-display text-2xl font-extrabold tabular-nums text-neutral-950 dark:text-white">
                    {wipCounts?.mid_flight_tasks ?? data.work_in_progress.mid_flight_tasks.length}
                  </p>
                  <p className="mt-1 text-xs text-neutral-600 dark:text-neutral-400">
                    Check prints, OCR &amp; syncs
                  </p>
                </div>
              )}

              <div className="rounded-2xl border border-neutral-200 bg-white p-4 shadow-xs dark:border-neutral-800 dark:bg-neutral-900">
                <div className="flex items-center gap-2 text-xs font-semibold text-neutral-600 dark:text-neutral-400">
                  <FileWarning className="h-4 w-4 text-accent-600" aria-hidden="true" />
                  Awaiting review
                </div>
                <p className="mt-2 font-display text-2xl font-extrabold tabular-nums text-neutral-950 dark:text-white">
                  {wipCounts?.pending_reviews ?? data.work_in_progress.pending_reviews.length}
                </p>
                <p className="mt-1 text-xs text-neutral-600 dark:text-neutral-400">
                  Submissions, imports &amp; OCR cards
                </p>
              </div>
            </div>

            {/* 2. Who's online now */}
            <section
              aria-labelledby="online-now-heading"
              className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-xs dark:border-neutral-800 dark:bg-neutral-900"
            >
              <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                <div>
                  <h2 id="online-now-heading" className="font-display text-base font-bold text-neutral-950 dark:text-white">
                    Who&apos;s online now
                  </h2>
                  <p className="mt-0.5 text-sm text-neutral-600 dark:text-neutral-400">
                    Active staff and client users with their current workspace and area.
                  </p>
                </div>

                <div className="flex flex-wrap items-center gap-2">
                  {/* Window selector: 5 / 15 / 60 min */}
                  <div className="inline-flex rounded-xl border border-neutral-200 bg-neutral-50 p-1 dark:border-neutral-700 dark:bg-neutral-800" role="group" aria-label="Activity time window">
                    {([5, 15, 60] as PresenceWindow[]).map((mins) => {
                      const count =
                        mins === 5
                          ? data.online_now.counts.last_5m
                          : mins === 15
                            ? data.online_now.counts.last_15m
                            : data.online_now.counts.last_60m;
                      return (
                        <button
                          key={mins}
                          type="button"
                          onClick={() => setWindowMinutes(mins)}
                          aria-pressed={windowMinutes === mins}
                          className={cn(
                            'inline-flex min-h-9 items-center gap-1.5 rounded-lg px-3 text-xs font-semibold transition-colors',
                            windowMinutes === mins
                              ? 'bg-white text-neutral-950 shadow-xs dark:bg-neutral-900 dark:text-white'
                              : 'text-neutral-600 hover:text-neutral-900 dark:text-neutral-300'
                          )}
                        >
                          <span>{mins}m</span>
                          <span className="rounded-full bg-neutral-100 px-1.5 py-0.5 text-[11px] tabular-nums text-neutral-700 dark:bg-neutral-700 dark:text-neutral-200">
                            {count}
                          </span>
                        </button>
                      );
                    })}
                  </div>

                  {/* Role filter */}
                  <div className="inline-flex rounded-xl border border-neutral-200 bg-neutral-50 p-1 dark:border-neutral-700 dark:bg-neutral-800" role="group" aria-label="Filter by user type">
                    {([
                      { id: 'all', label: 'All' },
                      { id: 'staff', label: 'Staff' },
                      { id: 'client', label: 'Clients' },
                    ] as Array<{ id: RoleFilter; label: string }>).map((option) => (
                      <button
                        key={option.id}
                        type="button"
                        onClick={() => setRoleFilter(option.id)}
                        aria-pressed={roleFilter === option.id}
                        className={cn(
                          'min-h-9 rounded-lg px-3 text-xs font-semibold transition-colors',
                          roleFilter === option.id
                            ? 'bg-white text-neutral-950 shadow-xs dark:bg-neutral-900 dark:text-white'
                            : 'text-neutral-600 hover:text-neutral-900 dark:text-neutral-300'
                        )}
                      >
                        {option.label}
                      </button>
                    ))}
                  </div>
                </div>
              </div>

              {filteredOnlineUsers.length === 0 ? (
                <div className="mt-5 rounded-xl border border-dashed border-neutral-200 bg-neutral-50/60 px-4 py-8 text-center text-sm text-neutral-600 dark:border-neutral-700 dark:bg-neutral-800/40 dark:text-neutral-400">
                  No {roleFilter === 'all' ? 'people' : roleFilter === 'staff' ? 'staff members' : 'client users'} active in the last {windowMinutes} minutes.
                </div>
              ) : (
                <>
                  {/* Desktop table */}
                  <div className="mt-4 hidden overflow-x-auto md:block">
                    <table className="min-w-full divide-y divide-neutral-200 text-sm dark:divide-neutral-800">
                      <thead className="bg-neutral-50/80 text-xs font-semibold text-neutral-600 dark:bg-neutral-800/60 dark:text-neutral-300">
                        <tr>
                          <th scope="col" className="px-3 py-2.5 text-left">Person</th>
                          <th scope="col" className="px-3 py-2.5 text-left">Role</th>
                          <th scope="col" className="px-3 py-2.5 text-left">Client</th>
                          <th scope="col" className="px-3 py-2.5 text-left">Working in</th>
                          <th scope="col" className="px-3 py-2.5 text-right">Last active</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100 dark:divide-neutral-800">
                        {filteredOnlineUsers.map((person) => (
                          <tr key={person.id} className="hover:bg-neutral-50/70 dark:hover:bg-neutral-800/40">
                            <td className="px-3 py-3 font-medium text-neutral-950 dark:text-white">
                              <div className="flex items-center gap-2">
                                <span
                                  className={cn(
                                    'h-2 w-2 shrink-0 rounded-full',
                                    person.seconds_ago <= 300 ? 'bg-success-500' : 'bg-neutral-300'
                                  )}
                                  aria-hidden="true"
                                />
                                <span>{person.name}</span>
                                {person.is_current_user && (
                                  <span className="rounded-full bg-primary-50 px-2 py-0.5 text-[11px] font-semibold text-primary-700">
                                    You
                                  </span>
                                )}
                              </div>
                            </td>
                            <td className="px-3 py-3">
                              <span
                                className={cn(
                                  'inline-flex rounded-full px-2.5 py-0.5 text-xs font-semibold',
                                  person.role_group === 'client'
                                    ? 'bg-teal-50 text-teal-800 ring-1 ring-teal-200'
                                    : 'bg-primary-50 text-primary-800 ring-1 ring-primary-200'
                                )}
                              >
                                {roleLabel(person.role)}
                              </span>
                            </td>
                            <td className="px-3 py-3 text-neutral-700 dark:text-neutral-300">
                              {person.company_name || <span className="text-neutral-400">Organization-wide</span>}
                            </td>
                            <td className="px-3 py-3 font-medium text-neutral-800 dark:text-neutral-200">
                              {person.area_label}
                            </td>
                            <td className="px-3 py-3 text-right text-xs text-neutral-600 tabular-nums dark:text-neutral-400" title={person.last_active_at}>
                              {formatRelativeAge(person.last_active_at)}
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>

                  {/* Mobile stacked cards */}
                  <ul className="mt-4 space-y-2.5 md:hidden">
                    {filteredOnlineUsers.map((person) => (
                      <li
                        key={person.id}
                        className="rounded-xl border border-neutral-200 bg-neutral-50/60 p-3.5 dark:border-neutral-800 dark:bg-neutral-800/40"
                      >
                        <div className="flex items-start justify-between gap-2">
                          <div className="min-w-0">
                            <div className="flex flex-wrap items-center gap-1.5">
                              <span
                                className={cn(
                                  'h-2 w-2 shrink-0 rounded-full',
                                  person.seconds_ago <= 300 ? 'bg-success-500' : 'bg-neutral-300'
                                )}
                                aria-hidden="true"
                              />
                              <span className="truncate font-semibold text-neutral-950 dark:text-white">{person.name}</span>
                              {person.is_current_user && (
                                <span className="rounded-full bg-primary-50 px-2 py-0.5 text-[11px] font-semibold text-primary-700">
                                  You
                                </span>
                              )}
                            </div>
                            <p className="mt-1 text-xs text-neutral-600 dark:text-neutral-400">
                              {roleLabel(person.role)}
                              {person.company_name ? ` · ${person.company_name}` : ''}
                            </p>
                          </div>
                          <span className="shrink-0 text-xs font-medium text-neutral-600 tabular-nums dark:text-neutral-400">
                            {formatRelativeAge(person.last_active_at)}
                          </span>
                        </div>
                        <p className="mt-2 text-sm font-medium text-neutral-800 dark:text-neutral-200">
                          {person.area_label}
                        </p>
                      </li>
                    ))}
                  </ul>
                </>
              )}
            </section>

            {/* 3. What's in progress */}
            <div className="grid grid-cols-1 gap-5 lg:grid-cols-2">
              {/* Uncommitted pay runs */}
              <section
                aria-labelledby="open-pay-runs-heading"
                className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-xs dark:border-neutral-800 dark:bg-neutral-900"
              >
                <div className="flex items-center justify-between gap-2">
                  <div>
                    <h2 id="open-pay-runs-heading" className="font-display text-base font-bold text-neutral-950 dark:text-white">
                      Uncommitted pay runs
                    </h2>
                    <p className="mt-0.5 text-sm text-neutral-600 dark:text-neutral-400">
                      Live draft, calculated, and approved runs not yet committed.
                    </p>
                  </div>
                  <span className="rounded-full bg-neutral-100 px-2.5 py-0.5 text-xs font-bold tabular-nums text-neutral-800 dark:bg-neutral-800 dark:text-neutral-200">
                    {wipCounts?.open_pay_runs ?? data.work_in_progress.pay_runs.length}
                  </span>
                </div>

                {data.work_in_progress.pay_runs.length === 0 ? (
                  <p className="mt-5 rounded-xl border border-dashed border-neutral-200 bg-neutral-50/60 px-4 py-6 text-center text-sm text-neutral-600 dark:border-neutral-700 dark:bg-neutral-800/40 dark:text-neutral-400">
                    No open live pay runs right now.
                  </p>
                ) : (
                  <ul className="mt-4 divide-y divide-neutral-100 dark:divide-neutral-800">
                    {data.work_in_progress.pay_runs.map((run) => (
                      <li key={run.id} className="flex flex-col gap-2 py-3 first:pt-0 last:pb-0 sm:flex-row sm:items-center sm:justify-between">
                        <div className="min-w-0">
                          <div className="flex flex-wrap items-center gap-2">
                            <Link
                              to={`/companies/${run.company_id}/pay-runs/${run.id}`}
                              className="truncate font-semibold text-primary-700 hover:underline dark:text-primary-400"
                            >
                              {run.company_name}
                            </Link>
                            <span className={cn('inline-flex rounded-full px-2 py-0.5 text-xs font-semibold capitalize', payRunStatusBadge(run.status))}>
                              {run.status}
                            </span>
                            {run.blocks_deploy ? (
                              <span className="rounded-full bg-danger-50 px-2 py-0.5 text-[11px] font-semibold text-danger-800">
                                In progress
                              </span>
                            ) : (
                              <span className="rounded-full bg-neutral-100 px-2 py-0.5 text-[11px] font-medium text-neutral-600 dark:bg-neutral-800 dark:text-neutral-300">
                                Dormant
                              </span>
                            )}
                          </div>
                          <p className="mt-0.5 text-sm text-neutral-700 dark:text-neutral-300">
                            {run.period_label}
                          </p>
                          <p className="mt-0.5 text-xs text-neutral-500 dark:text-neutral-400">
                            {run.last_touched_at ? `Updated ${formatRelativeAge(run.last_touched_at)}` : 'Created'}
                            {run.last_touched_by ? ` by ${run.last_touched_by}` : ''}
                          </p>
                        </div>
                        <Link
                          to={`/companies/${run.company_id}/pay-runs/${run.id}`}
                          className="inline-flex min-h-9 shrink-0 items-center justify-center rounded-xl border border-neutral-200 bg-white px-3 text-xs font-semibold text-neutral-700 hover:bg-neutral-50 dark:border-neutral-700 dark:bg-neutral-800 dark:text-neutral-200"
                        >
                          Open run
                        </Link>
                      </li>
                    ))}
                  </ul>
                )}

                {extraDormantPayRuns.length > 0 && (
                  <div className="mt-5 border-t border-neutral-200 pt-4 dark:border-neutral-800">
                    <div className="flex items-center justify-between gap-2">
                      <h3 className="text-xs font-semibold uppercase tracking-wide text-neutral-500 dark:text-neutral-400">
                        Dormant open runs (ignored for deploy)
                      </h3>
                      <span className="text-xs font-medium tabular-nums text-neutral-500 dark:text-neutral-400">
                        {wipCounts?.dormant_pay_runs ?? extraDormantPayRuns.length}
                      </span>
                    </div>
                    <ul className="mt-2.5 divide-y divide-neutral-100 dark:divide-neutral-800">
                      {extraDormantPayRuns.map((run) => (
                        <li key={run.id} className="flex items-center justify-between gap-2 py-2 first:pt-0 last:pb-0">
                          <div className="min-w-0">
                            <div className="flex flex-wrap items-center gap-1.5">
                              <Link
                                to={`/companies/${run.company_id}/pay-runs/${run.id}`}
                                className="truncate text-sm font-semibold text-primary-700 hover:underline dark:text-primary-400"
                              >
                                {run.company_name}
                              </Link>
                              <span className={cn('inline-flex rounded-full px-2 py-0.5 text-[11px] font-semibold capitalize', payRunStatusBadge(run.status))}>
                                {run.status}
                              </span>
                            </div>
                            <p className="text-xs text-neutral-500 dark:text-neutral-400">
                              {run.period_label}
                              {run.last_touched_at ? ` · Updated ${formatRelativeAge(run.last_touched_at)}` : ''}
                            </p>
                          </div>
                          <Link
                            to={`/companies/${run.company_id}/pay-runs/${run.id}`}
                            className="inline-flex min-h-8 shrink-0 items-center justify-center rounded-lg border border-neutral-200 bg-white px-2.5 text-xs font-semibold text-neutral-700 hover:bg-neutral-50 dark:border-neutral-700 dark:bg-neutral-800 dark:text-neutral-200"
                          >
                            Open run
                          </Link>
                        </li>
                      ))}
                    </ul>
                  </div>
                )}
              </section>

              {/* Pending reviews & Background jobs / Mid-flight tasks */}
              <div className="space-y-5">
                <section
                  aria-labelledby="jobs-heading"
                  className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-xs dark:border-neutral-800 dark:bg-neutral-900"
                >
                  <div className="flex items-center justify-between gap-2">
                    <div>
                      <h2 id="jobs-heading" className="font-display text-base font-bold text-neutral-950 dark:text-white">
                        {jobs !== null ? 'Background jobs & mid-flight tasks' : 'Mid-flight tasks'}
                      </h2>
                      <p className="mt-0.5 text-sm text-neutral-600 dark:text-neutral-400">
                        {jobs !== null
                          ? 'Work a deploy could interrupt right now.'
                          : 'Check prints, OCR, and syncs running in your organization.'}
                      </p>
                    </div>
                    {jobs !== null && (
                      jobs.available ? (
                        <span
                          className={cn(
                            'inline-flex items-center gap-1.5 rounded-full px-2.5 py-0.5 text-xs font-semibold',
                            jobs.worker_online
                              ? 'bg-success-50 text-success-800 ring-1 ring-success-200'
                              : 'bg-warning-50 text-warning-900 ring-1 ring-warning-200'
                          )}
                        >
                          <ActivityIcon className="h-3.5 w-3.5" aria-hidden="true" />
                          {jobs.worker_online ? 'Worker online' : 'No worker heartbeat'}
                        </span>
                      ) : (
                        <span className="inline-flex items-center gap-1.5 rounded-full bg-danger-50 px-2.5 py-0.5 text-xs font-semibold text-danger-800 ring-1 ring-danger-200">
                          Queue unavailable
                        </span>
                      )
                    )}
                  </div>

                  {jobs !== null && jobs.available && (
                    <div className="mt-3 flex flex-wrap gap-2 text-xs tabular-nums">
                      <span className="rounded-lg bg-neutral-100 px-2.5 py-1 font-semibold text-neutral-800 dark:bg-neutral-800 dark:text-neutral-200">
                        {jobs.running_count} running
                      </span>
                      <span className="rounded-lg bg-neutral-100 px-2.5 py-1 font-semibold text-neutral-800 dark:bg-neutral-800 dark:text-neutral-200">
                        {jobs.queued_count} queued
                      </span>
                      {jobs.blocked_count > 0 && (
                        <span className="rounded-lg bg-warning-100 px-2.5 py-1 font-semibold text-warning-900">
                          {jobs.blocked_count} waiting on lock
                        </span>
                      )}
                      {jobs.failed_24h_count > 0 && (
                        <span className="rounded-lg bg-danger-100 px-2.5 py-1 font-semibold text-danger-900">
                          {jobs.failed_24h_count} failed (24h)
                        </span>
                      )}
                    </div>
                  )}

                  {jobs !== null && !jobs.available && (
                    <p className="mt-3 rounded-xl border border-danger-200 bg-danger-50/70 px-3.5 py-2.5 text-xs font-medium text-danger-900 dark:border-danger-800 dark:bg-danger-900/25 dark:text-danger-100">
                      Background job queue could not be checked right now.
                    </p>
                  )}

                  {data.work_in_progress.mid_flight_tasks.length === 0 && (jobs?.jobs.length ?? 0) === 0 ? (
                    <p className="mt-4 rounded-xl border border-dashed border-neutral-200 bg-neutral-50/60 px-4 py-5 text-center text-sm text-neutral-600 dark:border-neutral-700 dark:bg-neutral-800/40 dark:text-neutral-400">
                      {jobs === null
                        ? 'No check prints, OCR jobs, or syncs running right now.'
                        : !jobs.available
                          ? 'No organization tasks running; queue status is unavailable.'
                          : totalJobsInFlight === 0
                            ? 'No background jobs or check prints running right now.'
                            : `${totalJobsInFlight} queue ${totalJobsInFlight === 1 ? 'job' : 'jobs'} active across the platform.`}
                    </p>
                  ) : (
                    <ul className="mt-4 divide-y divide-neutral-100 text-sm dark:divide-neutral-800">
                      {data.work_in_progress.mid_flight_tasks.map((task) => (
                        <li key={task.id} className="flex items-start justify-between gap-3 py-2.5 first:pt-0 last:pb-0">
                          <div className="min-w-0">
                            <p className="font-semibold text-neutral-900 dark:text-white">
                              {task.kind_label} · {task.company_name}
                            </p>
                            <p className="text-xs text-neutral-600 dark:text-neutral-400">
                              {task.label}
                              {task.by_name ? ` · ${task.by_name}` : ''}
                            </p>
                          </div>
                          <span className="shrink-0 rounded-full bg-warning-100 px-2 py-0.5 text-xs font-semibold capitalize text-warning-900">
                            {task.status}
                          </span>
                        </li>
                      ))}
                      {(jobs?.jobs ?? []).map((job) => (
                        <li key={`${job.state}-${job.id}`} className="flex items-start justify-between gap-3 py-2.5 first:pt-0 last:pb-0">
                          <div className="min-w-0">
                            <p className="truncate font-mono text-xs font-semibold text-neutral-900 dark:text-white">
                              {job.class_name}
                            </p>
                            <p className="text-xs text-neutral-500 dark:text-neutral-400">
                              Queue: {job.queue_name}
                              {job.at ? ` · ${formatRelativeAge(job.at)}` : ''}
                            </p>
                          </div>
                          <span
                            className={cn(
                              'shrink-0 rounded-full px-2 py-0.5 text-xs font-semibold capitalize',
                              job.state === 'running'
                                ? 'bg-warning-100 text-warning-900'
                                : 'bg-neutral-100 text-neutral-700'
                            )}
                          >
                            {job.state}
                          </span>
                        </li>
                      ))}
                    </ul>
                  )}
                </section>

                {/* Imports & submissions awaiting review */}
                <section
                  aria-labelledby="pending-reviews-heading"
                  className="rounded-2xl border border-neutral-200 bg-white p-5 shadow-xs dark:border-neutral-800 dark:bg-neutral-900"
                >
                  <div className="flex items-center justify-between gap-2">
                    <div>
                      <h2 id="pending-reviews-heading" className="font-display text-base font-bold text-neutral-950 dark:text-white">
                        Imports &amp; submissions awaiting review
                      </h2>
                      <p className="mt-0.5 text-sm text-neutral-600 dark:text-neutral-400">
                        Client files, unapplied imports, and scanned timecards waiting for staff.
                      </p>
                    </div>
                    <span className="rounded-full bg-neutral-100 px-2.5 py-0.5 text-xs font-bold tabular-nums text-neutral-800 dark:bg-neutral-800 dark:text-neutral-200">
                      {wipCounts?.pending_reviews ?? data.work_in_progress.pending_reviews.length}
                    </span>
                  </div>

                  {data.work_in_progress.pending_reviews.length === 0 ? (
                    <p className="mt-4 rounded-xl border border-dashed border-neutral-200 bg-neutral-50/60 px-4 py-5 text-center text-sm text-neutral-600 dark:border-neutral-700 dark:bg-neutral-800/40 dark:text-neutral-400">
                      Nothing awaiting review right now.
                    </p>
                  ) : (
                    <ul className="mt-4 divide-y divide-neutral-100 text-sm dark:divide-neutral-800">
                      {data.work_in_progress.pending_reviews.map((item) => (
                        <li key={item.id} className="flex items-start justify-between gap-3 py-2.5 first:pt-0 last:pb-0">
                          <div className="min-w-0">
                            <div className="flex flex-wrap items-center gap-1.5">
                              <Link to={item.href} className="font-semibold text-primary-700 hover:underline dark:text-primary-400">
                                {item.company_name}
                              </Link>
                              <span className="text-xs text-neutral-500">· {item.kind_label}</span>
                            </div>
                            <p className="mt-0.5 text-xs text-neutral-700 dark:text-neutral-300">{item.label}</p>
                            <p className="mt-0.5 text-xs text-neutral-500 dark:text-neutral-400">
                              {item.updated_at ? formatRelativeAge(item.updated_at) : ''}
                              {item.by_name ? ` · ${item.by_name}` : ''}
                            </p>
                          </div>
                          <span className="shrink-0 rounded-full bg-accent-50 px-2.5 py-0.5 text-xs font-semibold text-accent-900 ring-1 ring-accent-200">
                            {item.status_label}
                          </span>
                        </li>
                      ))}
                    </ul>
                  )}
                </section>
              </div>
            </div>

            {/* 4. Usage over the last 30 days */}
            <UsageAnalyticsChart analytics={data.analytics} />
          </>
        )}
      </div>
    </div>
  );
}
